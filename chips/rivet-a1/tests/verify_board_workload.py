"""Validate the NETSYS17 workload and oracle bindings without device access."""

import hashlib
import json
from pathlib import Path
import sys

sys.dont_write_bytecode = True
from matched_cpu import load_workload


ROOT = Path(__file__).resolve().parents[1]
BOARD = "fpga/board_hil.json"
PLATFORM = "tests/platform_config.json"
API = "platform-inputs/netsys17/host-board-reference.json"
WORKLOAD = "tests/matched_workload.json"
WORKLOAD_SHA256 = "7194885e52fa405c93090dd7b61a1e14ac5be7c3be25e71e74126a50cc9f3579"
ORACLE = "tests/aes_reference.py"
COLLECTOR = "tests/collector.py"
SCRIPT = "tests/business-test.ps1"
COMPANION = "tests/Workload.cs"
VECTORS = "tests/board_vectors"
MAGIC = "0x52495645545f4131"
GOLDEN_TAGS = {"zero_encrypt": 0, "zero_decrypt": 165, "fips_encrypt": 255, "fips_decrypt": 255}


def require(condition, message):
    if not condition:
        raise ValueError(message)


def canonical(value):
    return json.dumps(value, sort_keys=True, separators=(",", ":"))


def board_input(job, key, payload):
    return {"inputs": {"direction": job["direction"], "key_mode": job["key_mode"],
                       "block_count": job["block_count"], "key_hex": key.hex(),
                       "input_hex": payload.hex(), "first_tag": GOLDEN_TAGS.get(job["id"], 252)}}


def validate(root, evidence):
    digests = evidence["input_sha256"]

    def read(rel):
        path = (root / rel).resolve(strict=True)
        require(path.is_relative_to(root) and path.is_file(), f"{rel}: not a project file")
        raw = path.read_bytes()
        digests[rel] = hashlib.sha256(raw).hexdigest()
        return raw

    def binding(rel):
        if rel not in digests:
            read(rel)
        return {"path": rel, "sha256": digests[rel]}

    board = json.loads(read(BOARD))
    require(set(board) == {"expected_magic_hex", "runs", "native_collector", "experiment_plan"},
            "board_hil.json must not include registry or out-of-contract fields")
    require(board["expected_magic_hex"] == MAGIC and type(board["runs"]) is int and board["runs"] == 3,
            "board_hil.json must bind Rivet-A1 App2 identity and three independent runs")

    reference = json.loads(read(API))
    require(reference["schema"] == "netsys17-softreg-board-hil-reference/v2", "wrong NETSYS17 API schema")
    template = reference["platform_config_template"]
    config = json.loads(read(PLATFORM))
    require(canonical(config) == canonical(template), "platform_config.json differs from the NETSYS17 template")
    collector = reference["collector_entrypoint"]
    require(collector["path"] == COLLECTOR and read(COLLECTOR) == collector["exact_python_source"].encode("utf-8"),
            "collector.py differs from the platform-owned entrypoint")
    native_template = reference["board_hil_json_contract"]["required_top_level_fields"]["native_collector"]
    expected_native = {
        "argv": ["python3", COLLECTOR, "--config", PLATFORM],
        "managed_board_owner": True,
        "timeout_s": config["collector_timeout_seconds"],
        "configuration": binding(PLATFORM),
        "dma_ownership": native_template["dma_ownership"],
        "api_sources": [binding(API)],
        "workload_sources": {"business_script": binding(SCRIPT), "companion": binding(COMPANION)},
    }
    require(canonical(board["native_collector"]) == canonical(expected_native),
            "native collector configuration, source hashes, or SoftReg-only ownership differ")

    for path, digest in (
        (config["prior_campaign"], config["prior_campaign_sha256"]),
        (config["prior_campaign_result"], config["prior_campaign_result_sha256"]),
        (config["prior_image"], reference["prior_image_sha256"]),
    ):
        require(binding(path)["sha256"] == digest, f"{path}: prior qualification SHA-256 mismatch")

    plan = board["experiment_plan"]
    require(set(plan) == {"protocol", "workload_protocol", "vectors"} and
            plan["protocol"] == "reviewed-native-v1" and plan["workload_protocol"] == "softreg-readback/v1",
            "incorrect managed SoftReg experiment protocol")
    workload_bytes = read(WORKLOAD)
    require(digests[WORKLOAD] == WORKLOAD_SHA256, "matched workload differs from the admitted contract")
    read("tests/matched_cpu.py")
    oracle = binding(ORACLE)
    jobs = list(load_workload(workload_bytes))
    ids = [job["id"] for job, *_ in jobs]
    vectors = plan["vectors"]
    require(type(vectors) is list and [row["id"] for row in vectors] == ids,
            "board vector IDs must match the ten unique matched jobs in order")
    require({path.name for path in (root / VECTORS).glob("*.json")} == {f"{job_id}.json" for job_id in ids},
            "unexpected or missing board vector JSON files")

    input_hashes = set()
    for row, (job, key, payload, expected) in zip(vectors, jobs, strict=True):
        job_id = job["id"]
        input_path = f"{VECTORS}/{job_id}.json"
        expected_path = f"{VECTORS}/{job_id}.bin"
        require(canonical(json.loads(read(input_path))) == canonical(board_input(job, key, payload)),
                f"{job_id}: input differs from the matched job or tag schedule")
        actual = read(expected_path)
        require(row == {"id": job_id, "input": binding(input_path), "expected": binding(expected_path),
                        "oracle_source": oracle, "comparison": {"format": "bytes"}},
                f"{job_id}: invalid file bindings or byte comparison")
        require(digests[input_path] not in input_hashes, f"{job_id}: duplicate vector input")
        input_hashes.add(digests[input_path])
        require(len(actual) == len(expected), f"{job_id}: expected file must be {len(expected)} raw AES bytes")
        if actual != expected:
            index = next(i for i, (a, b) in enumerate(zip(actual, expected, strict=True)) if a != b)
            raise ValueError(f"{job_id}: expected file byte {index}: reference {expected[index]:02x}, got {actual[index]:02x}")
        evidence["vectors"].append({"id": job_id, "direction": job["direction"], "key_mode": job["key_mode"],
                                    "blocks": job["block_count"], "compared_bytes": len(expected),
                                    "input_sha256": digests[input_path], "expected_sha256": digests[expected_path]})
    evidence.update(expected_magic_hex=MAGIC, planned_physical_runs=board["runs"])


def main():
    evidence = {"schema": "rivet-a1-board-workload-preflight/v1", "status": "failed",
                "scope": "Offline workload and oracle binding check; no board_hil or App1 restoration evidence.",
                "hardware_access": False, "input_sha256": {}, "vectors": []}
    try:
        validate(ROOT, evidence)
        evidence["status"] = "passed"
    except (OSError, ValueError, KeyError, TypeError) as error:
        evidence["first_failure"] = str(error)
        print(error, file=sys.stderr)
    output = ROOT / "evidence/board_workload_preflight.json"
    output.parent.mkdir(exist_ok=True)
    output.write_text(json.dumps(evidence, indent=2) + "\n", encoding="utf-8")
    return int(evidence["status"] != "passed")


if __name__ == "__main__":
    sys.exit(main())
