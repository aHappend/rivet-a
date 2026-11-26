"""Managed L1 AES, SoftReg, and LongsPeak transport verification."""

import argparse
from concurrent.futures import ThreadPoolExecutor, as_completed
from dataclasses import dataclass
import hashlib
import json
import math
import os
from pathlib import Path
import re
import resource
import shutil
import subprocess
import sys
import tempfile
import time

sys.dont_write_bytecode = True
from aes_reference import aes128

MANIFEST = Path("rtl/longspeak_sources.json")
SHELL = "fpga/longspeak"
TOP = "tb_rivet_a1"
HEADROOM = 2.0
FROZEN_CASES = {"zero_encrypt", "zero_decrypt", "fips_encrypt", "fips_decrypt"}


@dataclass(frozen=True)
class Vector:
    name: str
    key: int
    block: int
    direction: int
    tag: int
    expected: int

    def row(self):
        return (f"{self.name} {self.key:032x} {self.block:032x} "
                f"{self.direction:x} {self.tag:02x} {self.expected:032x}\n")

    def negative_witness(self):
        metadata = f"/{self.direction:x}/{self.tag:02x}"
        return (f"SCOREBOARD_MISMATCH {self.name} expected={self.expected:032x}{metadata} "
                f"observed={self.expected ^ 1:032x}{metadata}")


@dataclass(frozen=True)
class Case:
    suite: str
    path: str
    labels: tuple[str, ...]
    blocks: int
    cycle_limit: int


def sha256(raw):
    return hashlib.sha256(raw).hexdigest()


def uint(record, name, bits):
    value = record[name]
    if type(value) is not int or not 0 <= value < 1 << bits:
        raise ValueError(f"{name} must be an unsigned {bits}-bit integer")
    return value


def reference(key, block, direction):
    raw = aes128(key.to_bytes(16, "big"), block.to_bytes(16, "big"), direction == 1)
    return int.from_bytes(raw, "big")


def load_frozen(raw):
    document = json.loads(raw)
    if document["schema"] != "vulcan-black-box-vectors/v1":
        raise ValueError("unexpected frozen vector schema")
    cases = document["cases"]
    if not FROZEN_CASES <= cases.keys():
        raise ValueError(f"frozen oracle missing {sorted(FROZEN_CASES - cases.keys())}")
    vectors = []
    for name, row in cases.items():
        if not re.fullmatch(r"[a-zA-Z0-9_]+", name):
            raise ValueError(f"invalid frozen case ID {name!r}")
        values, expected = row["inputs"], row["expected"]
        key, block = uint(values, "key_in", 128), uint(values, "in_block", 128)
        direction, tag = uint(values, "in_enc_dec", 1), uint(values, "in_tag_id", 8)
        result = uint(expected, "out_block", 128)
        independent = reference(key, block, direction)
        frozen = (result, uint(expected, "out_enc_dec", 1), uint(expected, "out_tag_id", 8))
        if frozen != (independent, direction, tag):
            raise ValueError(f"{name}: frozen block/direction/tag {frozen!r} "
                             f"disagrees with reference {(independent, direction, tag)!r}")
        vectors.append(Vector(name, key, block, direction, tag, result))
    return vectors


def derived_vector(name, key, block, direction, tag):
    return Vector(name, key, block, direction, tag, reference(key, block, direction))


def case_file(scratch, suite, text, labels, blocks, cycle_limit):
    path = f"vectors/{suite}.txt"
    (scratch / path).write_text(text, encoding="ascii")
    return Case(suite, path, tuple(labels), blocks, cycle_limit)


def transport_case(scratch, suite, blocks, direction):
    key = hashlib.sha256(f"Rivet L1/{suite}/key".encode()).digest()[:16]
    lines = (blocks + 3) // 4
    payload = hashlib.shake_256(f"Rivet L1/{suite}/payload".encode()).digest(lines * 64)
    readback = payload
    if suite == "bulk_full":
        # A distinct DDR response catches bypassing the actual DDR read data.
        readback = bytes([payload[0] ^ 1]) + payload[1:]
    expected = aes128(key, readback[:blocks * 16], direction == 1).ljust(lines * 64, b"\0")
    rows = [f"{key.hex()} {direction:x} {blocks}\n"]
    for offset in range(0, len(payload), 64):
        # Native streams put the first file byte at the least significant bits.
        words = (int.from_bytes(data[offset:offset + 64], "little") for data in (payload, readback, expected))
        rows.append(" ".join(f"{word:0128x}" for word in words) + "\n")
    labels = [f"{suite}/line{i}" for i in range(lines)] if suite != "rejects" else []
    return case_file(scratch, suite, "".join(rows), labels, blocks if labels else 0,
                     1100 + 500 * lines)


def prepare_cases(scratch, frozen):
    (scratch / "vectors").mkdir()
    extra = [
        derived_vector("arbitrary_decrypt_high_bit", 0, 1 << 127, 1, 165),
        derived_vector("arbitrary_decrypt_all_ones_key", (1 << 128) - 1, 0, 1, 255),
    ]
    seeded = []
    for pair in range(16):
        seed = hashlib.shake_256(f"Rivet L1/seeded/{pair}".encode()).digest(49)
        key = int.from_bytes(seed[:16], "big")
        for direction in (0, 1):
            offset = 16 + 16 * direction
            block = int.from_bytes(seed[offset:offset + 16], "big")
            seeded.append(derived_vector(f"seeded_{pair:02}_{direction}", key, block, direction,
                                        (0, 1, 254, 255, seed[-1])[pair % 5]))

    def core_file(suite, vectors):
        return case_file(scratch, suite, f"{len(vectors)}\n" + "".join(v.row() for v in vectors),
                         (v.name for v in vectors), len(vectors), 120 + 40 * len(vectors))

    return [
        transport_case(scratch, "pilot", 7, 0),
        core_file("core_frozen", frozen + extra),
        core_file("core_seeded", seeded),
        core_file("core_reset", frozen[:1]),
        core_file("csr", frozen[:1]),
        transport_case(scratch, "bulk_single", 1, 1),
        transport_case(scratch, "bulk_full", 4, 1),
        transport_case(scratch, "rejects", 5, 0),
        transport_case(scratch, "abort", 1, 0),
        core_file("negative", frozen[:1]),
    ]


def work_deadline():
    provided = []
    if "VULCAN_PATROL_CHECK_TIMEOUT_S" in os.environ:
        provided.append(float(os.environ["VULCAN_PATROL_CHECK_TIMEOUT_S"]))
    if "VULCAN_EXECUTION_DEADLINE" in os.environ:
        provided.append(float(os.environ["VULCAN_EXECUTION_DEADLINE"]) - time.time())
    if any(not math.isfinite(bound) or bound <= 0 for bound in provided):
        raise ValueError("invalid or expired Runtime execution budget")
    elapsed_budget = min(provided, default=1800.0)  # Admitted behavior timeout outside Runtime.
    return time.monotonic() + elapsed_budget / HEADROOM


def time_left(deadline):
    limit = deadline - time.monotonic()
    if limit <= 0:
        raise RuntimeError("dynamic verification budget exhausted")
    return limit


def simulation_inputs(root):
    manifest_raw = (root / MANIFEST).read_bytes()
    manifest = json.loads(manifest_raw)
    if (manifest["schema"] != "vulcan-longspeak-sources/v1"
            or not all(re.fullmatch(r"rtl/[^/]+\.(sv|sdc)", name) for name in manifest["sources"])):
        raise ValueError("unexpected LongsPeak source manifest")
    return [f"{SHELL}/Types/ShellTypes.sv",
            *(name for name in manifest["sources"] if name.endswith(".sv")),
            f"{SHELL}/longspeak_dma_cdc.sv", f"{SHELL}/SoftShell.sv", "tests/rivet_a1_tb.sv"], sha256(manifest_raw)


def capture(argv, cwd, deadline):
    return subprocess.run(argv, cwd=cwd, text=True, errors="replace", capture_output=True,
                          timeout=time_left(deadline), check=False)


def tool_failure(log):
    lines = log.splitlines()
    for line in lines:
        if line.startswith(("%Error", "Error:", "FAIL ")) or ": error:" in line:
            return line
    return "\n".join(lines[-12:])


def compile_pilot(root, scratch, case, deadline, evidence):
    inputs, manifest_hash = simulation_inputs(root)
    for name in inputs:
        destination = scratch / name
        destination.parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(root / name, destination)
    # -j also controls Verilation; 5.020 intermittently failed in its parallel compiler pool.
    jobs = 1
    argv = [sys.executable, "-B", "-m", "vulcan_agent.vulcan_kit.simulation", "--project", str(scratch),
            "--top", TOP, "--target", "bedrock-longspeak-arria10", "--vendor-lib", "altera_mf.v",
            "--define", "USE_ECC_DDR", "--jobs", str(jobs)]
    for name in (*inputs, case.path):
        argv.extend(("--input", name))
    for arg in case_args(case, case.path):
        argv.extend(("--plusarg", arg))
    available = time_left(deadline)
    if available < 1:
        raise RuntimeError("remaining verification budget is too short for the simulation driver")
    # Driver's own process scope gets the same budget; the surrounding Runtime check owns retirement.
    argv.extend(("--timeout-s", str(min(86400.0, available))))
    command = capture(argv, root, deadline)
    if not command.stdout.strip():
        raise RuntimeError(f"simulation driver exited {command.returncode}: {tool_failure(command.stderr)}")
    receipt = json.loads(command.stdout)
    evidence["compile"] = {
        "target": receipt["target_profile"], "verilator": receipt["tool"], "jobs": jobs,
        "manifest_sha256": manifest_hash, "inputs_sha256": receipt["input_sha256"],
        "inputs_current": receipt["inputs_current"],
        "phases": {name: {"argv": phase["argv"], "status": phase["result"]["status"],
                          "duration_s": phase["result"]["duration_s"],
                          "settled": phase["result"]["process_scope_settled"]}
                   for name, phase in receipt["phases"].items()},
    }
    if command.returncode != 0 or receipt["status"] != "passed":
        phase = receipt["phases"].get("run") or receipt["phases"]["build"]
        logs = [Path(phase[stream]).read_text(errors="replace") for stream in ("stderr", "stdout")]
        witness = tool_failure("\n".join(logs))
        raise RuntimeError(f"simulation driver exited {command.returncode}: {witness}")
    version = capture([receipt["tool"]["path"], "--version"], root, deadline)
    if version.returncode != 0:
        raise RuntimeError(f"cannot identify Verilator version: {version.stderr.strip()}")
    evidence["compile"]["verilator"]["version"] = version.stdout.strip()
    evidence["compile"]["binary_sha256"] = sha256((Path(receipt["workspace"]) / "obj/sim").read_bytes())
    pilot = receipt["phases"]["run"]
    return (Path(receipt["workspace"]) / "obj/sim",
            parse_case(case, pilot["result"]["exit_code"], Path(pilot["stdout"]).read_text(),
                       Path(pilot["stderr"]).read_text(), pilot["result"]["duration_s"]))


def case_args(case, path):
    return [f"+case={case.suite}", f"+vectors={path}", f"+cycle_limit={case.cycle_limit}"]


def parse_case(case, code, stdout, stderr, duration):
    result = {"id": case.suite, "status": "failed", "duration_s": duration, "exit_code": code}
    lines = stdout.splitlines()
    prefix = f"FAIL {case.suite} role_cycle="
    failure = next((line for line in lines if line.startswith(prefix)), None)
    if code != 0:
        result["first_failure"] = failure or tool_failure(stderr or stdout) or f"simulator exit {code}"
        return result
    if failure:
        cycle, witness = failure[len(prefix):].split(" ", 1)
        if sum(line.startswith(prefix) for line in lines) != 1 or any(line.startswith("PASS ") for line in lines):
            witness = f"conflicting simulator markers; first failure: {witness}"
        result.update(role_cycles=int(cycle), first_failure=witness)
        return result
    passed = []
    comparisons = []
    for line in lines:
        if match := re.fullmatch(rf"PASS {case.suite} role_cycles=(\d+) compared=(\d+)", line):
            passed.append(tuple(map(int, match.groups())))
        if match := re.fullmatch(r"COMPARED (\S+) (core|csr|bulk) role_cycle=(\d+)", line):
            label, kind, cycle = match.groups()
            comparisons.append({"id": label, "boundary": kind, "role_cycle": int(cycle)})
        if line.startswith("TRANSPORT "):
            result["transport"] = {key: int(value) for key, value in
                                   (field.split("=", 1) for field in line.split()[1:])}
    result["comparisons"] = comparisons
    if (len(passed) != 1 or passed[0][1] != case.blocks
            or tuple(row["id"] for row in comparisons) != case.labels):
        result["first_failure"] = f"incomplete case witness: PASS={passed}, compared={comparisons!r}"
        return result
    result.update(status="passed", role_cycles=passed[0][0], compared_blocks=case.blocks)
    return result


def run_case(scratch, binary, case, deadline):
    started = time.monotonic()
    try:
        run = capture([str(binary), *case_args(case, scratch / case.path)], scratch, deadline)
    except (OSError, RuntimeError, subprocess.TimeoutExpired) as error:
        return {"id": case.suite, "status": "failed", "first_failure": str(error),
                "duration_s": time.monotonic() - started}
    return parse_case(case, run.returncode, run.stdout, run.stderr, time.monotonic() - started)


def run_remaining(cases, scratch, binary, pilot, granted, deadline, evidence, negative_witness):
    workers = min(len(cases), len(granted))
    # Scale the pilot conservatively to simulated watchdog bounds, not a simulator-rate pass gate.
    estimate = lambda case: pilot["duration_s"] * max(1.0, case.cycle_limit / pilot["role_cycles"])
    scheduled = sorted(cases, key=estimate, reverse=True)
    evidence["schedule"] = {"workers": workers, "granted_affinity": granted, "headroom": HEADROOM,
                            "pilot_scaled_wave_estimate_s": sum(map(estimate, scheduled[::workers])),
                            "available_execution_s": time_left(deadline)}
    with ThreadPoolExecutor(max_workers=workers) as pool:
        futures = {pool.submit(run_case, scratch, binary, case, deadline): case for case in scheduled}
        for future in as_completed(futures):
            result = future.result()
            if futures[future].suite == "negative":
                if (result.get("exit_code") == 0 and result["status"] == "failed"
                        and result.get("first_failure") == negative_witness):
                    result["status"] = "expected_scoreboard_rejection"
                else:
                    result.update(status="failed", first_failure="negative control was not cleanly rejected: "
                                  + result.get("first_failure", "unexpected PASS"))
            evidence["cases"].append(result)
            if result["status"] == "failed" and evidence["first_failure"] is None:
                evidence["first_failure"] = {"id": result["id"], "witness": result["first_failure"]}


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    parser.add_argument("--golden", type=Path, required=True)
    args = parser.parse_args(argv)
    root = Path.cwd()
    evidence = {"schema": "rivet-a1-behavior/v1", "status": "failed", "cases": [], "first_failure": None}
    try:
        deadline = work_deadline()
        raw = args.golden.read_bytes()
        evidence["oracle"] = {"path": str(args.golden), "sha256": sha256(raw)}
        frozen = load_frozen(raw)
        evidence["oracle"]["cross_checked_cases"] = [vector.name for vector in frozen]
        _, hard = resource.getrlimit(resource.RLIMIT_CORE)
        resource.setrlimit(resource.RLIMIT_CORE, (0, hard))
        granted = sorted(os.sched_getaffinity(0))
        with tempfile.TemporaryDirectory(prefix="rivet-l1-", dir="/tmp") as work:
            scratch = Path(work)
            pilot_case, *cases = prepare_cases(scratch, frozen)
            evidence["test_vectors_sha256"] = {
                case.suite: sha256((scratch / case.path).read_bytes()) for case in (pilot_case, *cases)}
            binary, pilot = compile_pilot(root, scratch, pilot_case, deadline, evidence)
            evidence["cases"].append(pilot)
            if pilot["status"] != "passed":
                evidence["first_failure"] = {"id": pilot["id"], "witness": pilot["first_failure"]}
            else:
                run_remaining(cases, scratch, binary, pilot, granted, deadline, evidence,
                              frozen[0].negative_witness())
        if sha256(args.golden.read_bytes()) != evidence["oracle"]["sha256"]:
            raise ValueError("frozen oracle changed during verification")
        if evidence["first_failure"] is None:
            evidence["status"] = "passed"
    except (OSError, ValueError, RuntimeError, KeyError, subprocess.TimeoutExpired) as error:
        if evidence["first_failure"] is None:
            evidence["first_failure"] = {"id": "harness", "witness": str(error)}
    output = root / "evidence/behavior.json"
    output.parent.mkdir(exist_ok=True)
    output.write_text(json.dumps(evidence, indent=2) + "\n")
    if evidence["first_failure"] is not None:
        print(json.dumps(evidence["first_failure"]), file=sys.stderr)
    return int(evidence["status"] != "passed")


if __name__ == "__main__":
    sys.exit(main())
