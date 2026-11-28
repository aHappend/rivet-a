#!/usr/bin/env python3
"""Adapters for the five admitted RIVET-A2 checks; never opens board hardware."""

import argparse
import concurrent.futures
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import struct
import subprocess
import sys
import tempfile
import time

TESTS = Path(__file__).resolve().parent
sys.dont_write_bytecode = True
sys.path.insert(0, str(TESTS))
import rivet_reference as ref
from rivet_reference import require


ROOT = TESTS.parent
BOARD_REF = "platform-inputs/netsys17/host-board-reference.json"
PLATFORM = "tests/platform_config.json"
MANIFEST = "fpga/board_hil.json"
SHELL = "fpga/longspeak"
OWNED_WORKLOAD = {"business_script": "tests/business-test.ps1", "companion": "tests/Workload.cs"}
PARENTS = ("rivet_a1_v3_0", "bellows_l1_v3_0")
GUARDS = ("", "overlap", "unaligned", "range", "capacity", "no_key")
CHANGES = ("", "tag", "ciphertext", "header", "aad")
STATUS_TAGS = {3: "A2_AUTH", 4: "A2_LZ4", 5: "A2_CRC"}


# Both admission closures bind this driver, with separate top-level interface tests.
ROLE_DRIVER = r"""
    bit clk, ddr_clk, rst = 1, ddr_rst = 1;
    always #5 clk = !clk;
    always #3.5 ddr_clk = !ddr_clk;
    bit reg_read, reg_write;
    bit [17:0] reg_addr;
    bit [63:0] reg_wdata;
    wire [63:0] reg_rdata;
    wire reg_rvalid;

    wire amm_read, amm_write;
    wire [25:0] amm_address;
    wire [6:0] amm_burstcount;
    wire [511:0] amm_writedata;
    wire [63:0] amm_byteenable;
    localparam int MEM_LINES = 16384;
    logic [511:0] memory [0:MEM_LINES-1];
    int tick, remaining, read_line, read_delay, write_index;
    int native_reads, native_writes, bursts, stalls, blocked_ready_returns;
    int saved_address, saved_count;
    bit return_hold, waiting;
    logic [610:0] saved_request;
    wire [610:0] request = {amm_read,amm_write,amm_address,amm_burstcount,amm_writedata,amm_byteenable};
    wire amm_ready = !ddr_rst && tick % 11 < 7;
    wire amm_readdatavalid = !ddr_rst && !return_hold && remaining != 0 && read_delay == 0 && tick % 5 != 3;
    wire [511:0] amm_readdata = memory[read_line];

    always @(posedge ddr_clk) begin
        if (ddr_rst) begin
            tick <= 0;
            remaining <= 0;
            write_index <= 0;
            waiting <= 0;
        end else begin
            tick <= tick + 1;
            if (waiting && request !== saved_request)
                $fatal(1, "[DDR_STALL] changed or dropped stalled request");
            waiting <= (amm_read || amm_write) && !amm_ready;
            if ((amm_read || amm_write) && !amm_ready) begin
                saved_request <= request;
                stalls <= stalls + 1;
            end
            if (read_delay != 0) read_delay <= read_delay - 1;
            if (amm_read && amm_ready) begin
                if (remaining || amm_write || amm_burstcount == 0 || amm_burstcount > 16 ||
                    int'(amm_address) + int'(amm_burstcount) > MEM_LINES || amm_byteenable != '1)
                    $fatal(1, "[DDR_READ] invalid or unreserved read burst");
                read_line <= int'(amm_address);
                remaining <= int'(amm_burstcount);
                read_delay <= 9;
                native_reads <= native_reads + int'(amm_burstcount);
                if (amm_burstcount > 1) bursts <= bursts + 1;
            end
            if (amm_readdatavalid) begin
                remaining <= remaining - 1;
                read_line <= read_line + 1;
                if (!amm_ready) blocked_ready_returns <= blocked_ready_returns + 1;
            end
            if (amm_write && amm_ready) begin
                if (int'(amm_address) + int'(amm_burstcount) > MEM_LINES ||
                    amm_burstcount == 0 || amm_burstcount > 16 || amm_byteenable == 0 ||
                    (write_index != 0 && (int'(amm_address) != saved_address ||
                                          int'(amm_burstcount) != saved_count)))
                    $fatal(1, "[DDR_WRITE] invalid burst or address changed mid-burst");
                if (write_index == 0) begin
                    saved_address <= int'(amm_address);
                    saved_count <= int'(amm_burstcount);
                    if (amm_burstcount > 1) bursts <= bursts + 1;
                end
                for (int b = 0; b < 64; b++)
                    if (amm_byteenable[b])
                        memory[int'(amm_address)+write_index][8*b +: 8] <= amm_writedata[8*b +: 8];
                write_index <= write_index + 1 == int'(amm_burstcount) ? 0 : write_index + 1;
                native_writes <= native_writes + 1;
            end
        end
    end

    task automatic putreg(int addr, logic [63:0] value);
        @(negedge clk);
        reg_addr = 18'(addr);
        reg_wdata = value;
        reg_write = 1;
        @(negedge clk);
        reg_write = 0;
    endtask

    task automatic getreg(int addr, output logic [63:0] value);
        @(negedge clk);
        reg_addr = 18'(addr);
        reg_read = 1;
        @(negedge clk);
        if (!reg_rvalid) $fatal(1, "[CSR_READ] missing one-cycle response for index %0d", addr);
        value = reg_rdata;
        reg_read = 0;
        @(negedge clk);
        if (reg_rvalid) $fatal(1, "[CSR_READ] unexpected second-cycle response");
    endtask

    task automatic idle_ready(bit dma);
        logic [63:0] value, mask;
        mask = dma ? 'h1b : 'hb;
        for (int t = 0; t < 10000; t++) begin
            getreg(1, value);
            if ((value & mask) == (mask & 'h18)) return;
        end
        $fatal(1, "[CSR_ONLINE] idle/online wait expired status=%h", value);
    endtask

    task automatic retire();
        logic [63:0] value;
        putreg(2, 4);
        getreg(1, value);
        if ((value & 3) != 0) $fatal(1, "[RETIRE] status=%h", value);
    endtask

    task automatic check_result(string id, string tag, int exp_status, int n, int crc,
                                int writes, int reads, bit timed);
        logic [63:0] st, hold_st, size, checksum, r, w, cycles, reject;
        for (int t = 0; t < 4000000; t++) begin
            getreg(1, st);
            if ((st & 3) == 2) break;
        end
        if ((st & 3) != 2) $fatal(1, "[JOB_TIMEOUT] case=%s status=%h", id, st);
        getreg(17, size);
        getreg(18, checksum);
        getreg(19, cycles);
        getreg(20, r);
        getreg(21, w);
        getreg(1, hold_st);
        getreg(22, reject);
        if ((st & 'hffe3) !== 64'(exp_status) || size !== {32'b0,32'(n)} ||
            checksum !== {32'b0,32'(crc)} || w !== 64'(writes) || r !== 64'(reads))
            $fatal(1, "[%s] case=%s status=%h expected=%h len=%0d/%0d crc=%h/%h write=%0d/%0d read=%0d/%0d",
                   tag, id, st, exp_status, size, n, checksum, crc, w, writes, r, reads);
        if (hold_st !== st || reject != 0 || (timed && cycles == 0))
            $fatal(1, "[RESULT_PROTOCOL] case=%s status=%h held=%h cycles=%0d csr_rejection=%0d",
                   id, st, hold_st, cycles, reject);
        if (timed) $display("RIVET_JOB %s %04h %0d %08h %0d %0d %0d",
                            id, st[15:0] & 16'hffe3, n, checksum[31:0], cycles, r, w);
    endtask

    byte unsigned fixture [0:`RIVET_FIXTURE_BYTES-1];
    function automatic logic [63:0] word_at(int pos, int count);
        word_at = '0;
        for (int j = 0; j < count; j++) word_at[j*8 +: 8] = fixture[pos+j];
    endfunction

    initial begin : replay
        int fd, rows, op, src, dst, n, capacity, an, st, size, crc, w, r, offset, data_len;
        int native_w0, native_r0;
        string line, id, tag;
        logic [63:0] value, want;
        repeat (12) @(negedge clk);
        rst = 0;
        ddr_rst = 0;
        idle_ready(0);
        getreg(0, value);
        if (value !== 64'h52495645545f4132) $fatal(1, "[CSR_MAGIC] observed=%h", value);
        fd = $fopen("jobs.txt", "r");
        if (!fd || $fscanf(fd, "%d\n", rows) != 1 || rows < 1)
            $fatal(1, "[INPUT] missing replay job list");
        $readmemh("fixture.mem", fixture);
        for (int i = 0; i < rows; i++) begin
            if (!$fgets(line, fd) || $sscanf(line, "%s %s %h %h %h %h %h %h %h %h %h %h %h %h %h",
                id, tag, op, src, dst, n, capacity, an, st, size, crc, w, r, offset, data_len) != 15)
                $fatal(1, "[INPUT] malformed replay row %0d", i);
            if (op == 1) begin
                putreg(4, word_at(offset, 8));
                putreg(5, word_at(offset+8, 8));
                putreg(6, word_at(offset+16, 8));
                putreg(7, word_at(offset+24, 4));
            end
            if (op == 2 || op == 3 || op == 7) putreg(8, {32'b0,32'(src)});
            if (op == 2 || op == 3 || op == 6) begin
                putreg(9, {32'b0,32'(dst)});
                putreg(11, 64'(capacity));
            end
            if (op == 2 || op == 3) begin
                putreg(12, 'hc0000);
                putreg(13, 64'(an));
            end
            if (op == 2 || op == 3 || op == 6 || op == 7) putreg(10, 64'(n));
            if (op == 6) begin
                for (int p = 0; p < n; p += 8) begin
                    putreg(15, 64'(p / 8));
                    putreg(16, word_at(offset+p, n-p > 8 ? 8 : n-p));
                end
            end
            native_w0 = native_writes;
            native_r0 = native_reads;
            putreg(2, 64'(op));
            check_result(id, tag, st, size, crc, w, r, op != 1 && op != 5);
            if (native_writes - native_w0 != w || native_reads - native_r0 != r)
                $fatal(1, "[%s] case=%s native DDR read=%0d/%0d write=%0d/%0d", tag, id,
                        native_reads-native_r0, r, native_writes-native_w0, w);
            if (op == 7) begin
                for (int p = 0; p < data_len; p += 8) begin
                    putreg(15, 64'(p / 8));
                    getreg(16, value);
                    want = word_at(offset+p, data_len-p > 8 ? 8 : data_len-p);
                    if (value !== want)
                        $fatal(1, "[%s] case=%s readback byte=%0d actual=%016h expected=%016h",
                               tag, id, p, value, want);
                end
            end
            retire();
        end
        if ($fgets(line, fd) != 0) $fatal(1, "[INPUT] unexpected extra replay row");
        $fclose(fd);
`ifndef RIVET_NEGATIVE
        if (!bursts || !stalls || !blocked_ready_returns)
            $fatal(1, "[DDR_COVERAGE] bursts=%0d stalls=%0d independent_returns=%0d",
                    bursts, stalls, blocked_ready_returns);
        extra_checks();
`endif
        $display("RIVET_PASS rows=%0d bursts=%0d stalls=%0d independent_returns=%0d",
                 rows, bursts, stalls, blocked_ready_returns);
        $finish;
    end
"""


def json_bytes(value):
    return (json.dumps(value, sort_keys=True, separators=(",", ":")) + "\n").encode()


def digest(path):
    with path.open("rb") as file:
        return hashlib.file_digest(file, "sha256").hexdigest()


def load_json(path):
    return json.loads(path.read_bytes())


def pin(path):
    return {"path": path, "sha256": digest(ROOT / path)}


def bound(entry):
    require(set(entry) == {"path", "sha256"}, "invalid file binding shape")
    file = ROOT / entry["path"]
    require(file.is_relative_to(ROOT) and file.resolve() == file and file.is_file()
            and digest(file) == entry["sha256"], f"file binding mismatch: {entry['path']}")
    return file


def _parent_fingerprints():
    parents = {}
    for parent in PARENTS:
        path = ROOT.parent / parent / MANIFEST
        vectors = load_json(path)["experiment_plan"]["vectors"]
        parents[parent] = {"board_hil_sha256": digest(path),
                           "ids": sorted(row["id"] for row in vectors),
                           "inputs": sorted(row["input"]["sha256"] for row in vectors)}
    return parents


def stage_board_sources():
    """Author the board fixture publication; does not touch the runtime GCM publication."""
    host = load_json(ROOT / BOARD_REF)
    paths = "tests/run-0001/board_vectors/"
    (ROOT / paths).mkdir(exist_ok=True)
    vectors = ref.fixtures()
    ref.coverage(vectors)
    cases = {}
    for name, inputs in vectors.items():
        out = b"".join(ref.evaluate(step) for step in inputs["steps"])
        cases[name] = {"inputs": inputs, "output_hex": out.hex()}
        (ROOT / (paths + name + ".json")).write_bytes(json_bytes({"inputs": inputs}))
        (ROOT / (paths + name + ".bin")).write_bytes(out)
    oracle = paths + "board_oracle.json"
    (ROOT / oracle).write_bytes(json_bytes({
        "schema": "vulcan-black-box-vectors/v1", "cases": cases,
        "parent_fingerprints": _parent_fingerprints(),
    }))
    (ROOT / PLATFORM).write_bytes(json_bytes(host["platform_config_template"]))
    collector = host["board_hil_json_contract"]["required_top_level_fields"]["native_collector"]
    collector["configuration"] = pin(PLATFORM)
    collector["api_sources"] = [pin(BOARD_REF)]
    collector["workload_sources"] = {name: pin(path) for name, path in OWNED_WORKLOAD.items()}
    config = {
        "expected_magic_hex": ref.MAGIC, "runs": 3, "native_collector": collector,
        "experiment_plan": {
            "protocol": "reviewed-native-v1", "workload_protocol": "softreg-readback/v1",
            "vectors": [{"id": name, "input": pin(paths + name + ".json"),
                         "expected": pin(paths + name + ".bin"), "oracle_source": pin(oracle),
                         "comparison": {"format": "bytes"}} for name in vectors],
        },
    }
    (ROOT / MANIFEST).write_text(json.dumps(config, indent=2) + "\n", encoding="ascii")


def manifest_vectors(path):
    doc = load_json(path)
    plan = doc["experiment_plan"]
    require(doc["expected_magic_hex"] == ref.MAGIC and doc["runs"] == 3
            and plan["protocol"] == "reviewed-native-v1" and plan["workload_protocol"] == "softreg-readback/v1",
            "board campaign protocol does not match admission")
    wanted = ref.fixtures()
    require([row["id"] for row in plan["vectors"]] == list(wanted), "board vector set or order changed")
    vectors = {}
    expected = {}
    oracles = {}
    for row in plan["vectors"]:
        name = row["id"]
        require(row["comparison"] == {"format": "bytes"}, f"{name}: not a byte comparison")
        input_doc = load_json(bound(row["input"]))
        expected[name] = bound(row["expected"]).read_bytes()
        oracle_path = row["oracle_source"]["path"]
        if oracle_path not in oracles:
            oracles[oracle_path] = load_json(bound(row["oracle_source"]))
        else:
            bound(row["oracle_source"])
        oracle = oracles[oracle_path]
        require(oracle["schema"] == "vulcan-black-box-vectors/v1", "bad board oracle schema")
        oracle_row = oracle["cases"][name]
        require(input_doc == {"inputs": oracle_row["inputs"]} == {"inputs": wanted[name]},
                f"{name}: staged object does not match frozen board oracle")
        require(bytes.fromhex(oracle_row["output_hex"]) == expected[name] ==
                b"".join(ref.evaluate(s) for s in input_doc["inputs"]["steps"]),
                f"{name}: expected bytes differ from independent record model")
        vectors[name] = input_doc["inputs"]
    require(len(oracles) == 1, "board vectors are not tied to one immutable board oracle")
    return doc, vectors, expected, next(iter(oracles.values()))


def board_preflight(path):
    manifest, vectors, expected, oracle = manifest_vectors(path)
    c = manifest["native_collector"]
    host = load_json(ROOT / BOARD_REF)
    require(set(manifest) == {"expected_magic_hex", "runs", "native_collector", "experiment_plan"},
            "unexpected top-level board settings")
    require(c["argv"] == ["python3", "tests/collector.py", "--config", PLATFORM]
            and c["managed_board_owner"] is True and c["timeout_s"] == 4800
            and c["dma_ownership"] == host["board_hil_json_contract"]["required_top_level_fields"]
                                             ["native_collector"]["dma_ownership"],
            "native collector invocation differs from NETSYS17 contract")
    require(c["api_sources"] == [pin(BOARD_REF)] and c["configuration"]["path"] == PLATFORM
            and c["workload_sources"] == {k: pin(v) for k, v in OWNED_WORKLOAD.items()}
            and set(c) == set(host["board_hil_json_contract"]["required_top_level_fields"]["native_collector"]),
            "NETSYS17 workload source closure changed")
    require((ROOT / "tests/collector.py").read_text() == host["collector_entrypoint"]["exact_python_source"],
            "collector must be the exact runtime-owned entrypoint adapter")
    config = load_json(bound(c["configuration"]))
    require(config == host["platform_config_template"], "NETSYS17 config deviates from host template")
    for path_key, hash_key in (("prior_campaign", "prior_campaign_sha256"),
                               ("prior_campaign_result", "prior_campaign_result_sha256")):
        bound({"path": config[path_key], "sha256": config[hash_key]})
    bound({"path": config["prior_image"], "sha256": host["prior_image_sha256"]})
    rows = manifest["experiment_plan"]["vectors"]
    native_ids = {row["id"] for row in rows}
    native_pins = {row["input"]["sha256"] for row in rows}
    require(len(native_pins) == len(rows), "board input content is not distinct")
    parents = oracle["parent_fingerprints"]
    require(set(parents) == set(PARENTS), "missing generation comparison")
    novelty = {}
    for name, original in parents.items():
        require(re.fullmatch(r"[a-f0-9]{64}", original["board_hil_sha256"])
                and original["ids"] and original["inputs"], f"unbound parent summary {name}")
        ids = len(native_ids - set(original["ids"]))
        inputs = len(native_pins - set(original["inputs"]))
        require(min(ids, inputs) >= (len(rows) + 1) // 2, f"vectors not novel against {name}")
        novelty[name] = {"parent_sha256": original["board_hil_sha256"], "novel_ids": ids, "novel_inputs": inputs}
    high_load = [name for name, inputs in vectors.items()
                 if any(max(map(len, ref.step_bytes(s)[2:])) >= 1024 or s["destination_bytes"] >= 1024
                        for s in inputs["steps"])]
    require(len(high_load) >= 2, "fewer than two actual multi-KB payload vectors")
    return {"vectors": list(vectors), "runs": manifest["runs"], "steps": sum(len(v["steps"]) for v in vectors.values()),
            "expected_bytes_per_run": sum(map(len, expected.values())), "stress_vectors": high_load,
            "capabilities": ref.COVERAGE, "coverage_witness": ref.coverage(vectors), "novelty": novelty,
            "qualification": "offline binding only; Windows compile and physical admission are runtime-owned"}


def timeout_left(default):
    deadlines = [default]
    if "VULCAN_PATROL_CHECK_TIMEOUT_S" in os.environ:
        deadlines.append(float(os.environ["VULCAN_PATROL_CHECK_TIMEOUT_S"]))
    if "VULCAN_EXECUTION_DEADLINE" in os.environ:
        deadlines.append(float(os.environ["VULCAN_EXECUTION_DEADLINE"]) - time.time())
    available = min(deadlines)
    require(available > 1, "managed execution deadline exhausted")
    return min(86400, available - min(10, available * 0.02))


def affinity():
    return sorted(os.sched_getaffinity(0))


def native_cpu(path):
    _, vectors, expected, _ = manifest_vectors(path)
    packed = bytearray()
    for vector in vectors.values():
        for step in vector["steps"]:
            key, iv, aad, plain, record = ref.step_bytes(step)
            packed += struct.pack("<7I", int(step["mode"] == "import"), GUARDS.index(step["guard"]),
                                  CHANGES.index(step["change"]), len(aad), len(plain), len(record),
                                  step["destination_bytes"])
            packed += key + iv + aad + plain + record
    cpus = affinity()
    selected = cpus[0]
    expected_bytes = b"".join(expected.values())
    with tempfile.TemporaryDirectory(dir="/tmp", prefix="rivet-cpu-") as dirname:
        root = Path(dirname)
        (root / "input.bin").write_bytes(packed)
        (root / "expected.bin").write_bytes(expected_bytes)
        compile_cmd = ["cc", "-std=c11", "-O3", "-Wall", "-Wextra", "-Werror",
                       str(ROOT / "tests/matched_cpu.c"), "-o", "matched_cpu",
                       "-l:libcrypto.so.3", "-l:liblz4.so.1"]
        subprocess.run(compile_cmd, cwd=root, check=True, timeout=timeout_left(900))
        compiler = subprocess.check_output(["cc", "--version"], text=True).splitlines()[0]
        begin = time.monotonic()
        result = subprocess.run(["taskset", "-c", str(selected), "./matched_cpu", "input.bin", "expected.bin"],
                                cwd=root, text=True, capture_output=True, timeout=timeout_left(900))
        require(result.returncode == 0, f"native CPU comparison failed: {result.stderr.strip()}")
        measurement = json.loads(result.stdout)
    for name in ("seal", "unseal"):
        sample = measurement[name]
        require(sample["ns"] > 0 and sample["jobs"] > 0, f"missing {name} CPU timing")
        sample["mean_latency_ns"] = sample["ns"] / sample["jobs"]
        sample["bytes_per_second"] = sample["bytes"] * 1e9 / sample["ns"]
    require(measurement["bytes_compared"] == len(expected_bytes)
            and measurement["steps"] == sum(len(v["steps"]) for v in vectors.values()), "native CPU did not compare all bytes")
    return {"compiler": compiler, "compiler_argv": compile_cmd, "cpu_affinity": [selected],
            "available_affinity": cpus, "process_wall_s": time.monotonic() - begin, **measurement,
            "vectors": list(vectors), "expected_sha256": hashlib.sha256(expected_bytes).hexdigest(),
            "scope": "Native CPU wall-clock comparison; HDL simulation wall-time is not FPGA throughput."}


def make_replay(directory, vectors):
    data = bytearray()
    jobs = []

    def job(id, tag, op, *, src=0, dst=0, n=0, cap=0, aad=0, code=0,
            size=0, crc=0, reads=0, writes=0, payload=b""):
        fields = (op, src, dst, n, cap, aad, ref.status(code), size, crc, writes, reads, len(data), len(payload))
        jobs.append(f"{id} {tag} " + " ".join(f"{value:x}" for value in fields))
        data.extend(payload)

    for name, inputs in vectors.items():
        for i, step in enumerate(inputs["steps"]):
            id = f"{name}.{i}"
            key, iv, aad, plain, record = ref.step_bytes(step)
            cap = step["destination_bytes"]
            guard = step["guard"]
            expected = ref.evaluate(step)
            pos = 0

            def put(addr, payload, label):
                if payload:
                    job(f"{id}.{label}", "DDR_PUT", 6, dst=addr, n=len(payload), cap=len(payload),
                        size=len(payload), writes=ref.beats(len(payload)), payload=payload)

            def get(addr, payload, label, tag):
                job(f"{id}.{label}", tag, 7, src=addr, n=len(payload), size=len(payload),
                    reads=ref.beats(len(payload)), payload=payload)

            if guard == "no_key":
                job(id + ".zeroize", "CSR_KEY", 5, code=8)
            else:
                job(id + ".load", "CSR_KEY", 1, payload=key + iv)
            put(ref.DEST, bytes([ref.SENTINEL]) * (cap + 1), "seed_dest")
            if guard:
                src = {"overlap": ref.DEST, "unaligned": ref.SRC + 1, "range": 0x80000000}.get(guard, ref.SRC)
                status, _, _, _ = ref.RESULT.unpack_from(expected)
                job(id + ".guard", "DESCRIPTOR", 2, src=src, dst=ref.DEST, n=len(plain),
                    cap=79 if guard == "capacity" else len(plain) + 80, code=status >> 8)
            else:
                put(ref.AAD, aad, "aad")
                if step["mode"] == "seal":
                    put(ref.SRC, plain, "plain")
                    _, amount, crc, w = ref.RESULT.unpack_from(expected)
                    pos = ref.RESULT.size + amount
                    record = expected[ref.RESULT.size:pos]
                    job(id + ".seal", "A2_SEAL", 2, src=ref.SRC, dst=ref.SEALED, n=len(plain),
                        cap=len(plain) + 80, aad=len(aad), size=amount, crc=crc,
                        writes=w, reads=ref.beats(len(plain)) + ref.beats(len(aad)))
                    get(ref.SEALED, record, "read_record", "A2_RECORD")

                record, aad = ref.altered(step["change"], record, aad)
                if step["change"] == "aad":
                    put(ref.AAD, aad, "altered_aad")
                if step["mode"] == "import" or step["change"] not in ("", "aad"):
                    put(ref.SEALED, record, "import")
                status, length, crc, w = ref.RESULT.unpack_from(expected, pos)
                code = status >> 8
                job(id + ".unseal", STATUS_TAGS.get(code, "A2_UNSEAL"), 3, src=ref.SEALED,
                    dst=ref.DEST, n=len(record), cap=cap, aad=len(aad), code=code, size=length,
                    crc=crc, writes=w, reads=ref.beats(len(record)) + ref.beats(len(aad)))
            payload = expected[pos + ref.RESULT.size:]
            require(len(payload) == cap + 1, f"{id}: inconsistent expected output packing")
            get(ref.DEST, payload, "destination", "A2_TAIL")
    (directory / "jobs.txt").write_text(f"{len(jobs)}\n" + "\n".join(jobs) + "\n", encoding="ascii")
    (directory / "fixture.mem").write_text("".join(f"{b:02x}\n" for b in data), encoding="ascii")
    return len(data), len(jobs)


def gcm_fixtures(directory, path):
    from cryptography.exceptions import InvalidTag
    from cryptography.hazmat.primitives.ciphers.aead import AESGCM

    doc = load_json(path)
    frozen = doc["cases"]
    require(doc["schema"] == "vulcan-black-box-vectors/v1"
            and set(frozen) == {"empty_gcm", "nist_single_block", "nonempty_aad_as_gmac",
                                "invalid_tag_rejects_output"}, "incorrect frozen GCM cases")
    fields = ("open", "key", "iv", "aad_len", "aad", "data_len", "data", "received_tag")
    outputs = ("data", "data_length", "tag", "auth_fault")

    def expected(i):
        require(set(i) == set(fields) and all(type(v) is int and v >= 0 for v in i.values())
                and i["open"] in (0, 1) and i["data_len"] <= 16 and i["aad_len"] <= 16, "invalid GCM oracle input")
        aes, iv = AESGCM(i["key"].to_bytes(16, "big")), i["iv"].to_bytes(12, "big")
        aad = i["aad"].to_bytes(16, "big")[:i["aad_len"]]
        data = i["data"].to_bytes(16, "big")[:i["data_len"]]
        tag = b""
        fault = 0
        if i["open"]:
            try:
                data = aes.decrypt(iv, data + i["received_tag"].to_bytes(16, "big"), aad)
            except InvalidTag:
                data, fault = b"", 1
        else:
            combined = aes.encrypt(iv, data, aad)
            data, tag = combined[:-16], combined[-16:]
        return {"data": int.from_bytes(data.ljust(16, b"\0"), "big"), "data_length": len(data),
                "tag": int.from_bytes(tag, "big"), "auth_fault": fault}

    def pack(block):
        return int.from_bytes(block.ljust(16, b"\0"), "big")

    cases = dict(frozen)
    for n in range(1, 16):
        i = {"open": 0, "key": pack(ref.entropy(f"unit/gcm-key/{n}", 16)), "iv": n,
             "aad_len": 16 - n, "aad": pack(ref.entropy(f"unit/gcm-aad/{n}", 16 - n)),
             "data_len": n, "data": pack(ref.entropy(f"unit/gcm-data/{n}", n)), "received_tag": 0}
        out = expected(i)
        cases[f"partial_seal_{n}"] = {"inputs": i, "expected": out}
        j = {**i, "open": 1, "data": out["data"], "received_tag": out["tag"]}
        cases[f"partial_open_{n}"] = {"inputs": j, "expected": expected(j)}
    lines = []
    for name, row in cases.items():
        i, e = row["inputs"], row["expected"]
        require(e == expected(i), f"independent AES-GCM differs from frozen oracle at {name}")
        lines.append(name + " " + " ".join(f"{value:x}" for value in
                                           [*(i[key] for key in fields), *(e[key] for key in outputs)]))
    (directory / "gcm.txt").write_text(f"{len(lines)}\n" + "\n".join(lines) + "\n", encoding="ascii")
    return {name: row["expected"] for name, row in cases.items()}


def crc_fixtures(directory):
    expected = {}
    lines = ["64"]
    for tail in range(1, 65):
        source = ref.entropy(f"crc-contiguous/{tail}", 5 * 64)
        c = ref.crc32c(source[:4 * 64 + tail])
        expected[tail] = c
        lines += [f"5 {tail} {c:08x}",
                  *(source[i:i + 64][::-1].hex() for i in range(0, len(source), 64))]
    (directory / "crc.txt").write_text("\n".join(lines) + "\n", encoding="ascii")
    return expected


MUTATIONS = {
    "A2_AUTH": ("rtl/rivet_a2_gcm.sv", "auth_fault <= opening && (|(s ^ tag_mask ^ expected));",
                "auth_fault <= 1'b0;", "forged_tag", 0),
    "A2_CRC": ("rtl/vulcan_role.sv", "checked_crc) != header_crc) finish(CRC);",
               "checked_crc) != header_crc && 1'b0) finish(CRC);", "authenticated_bad_crc", 0),
    "A2_LZ4": ("rtl/vulcan_role.sv", "if (codec_fault) finish(LZ4);",
               "if (codec_fault && 1'b0) finish(LZ4);", "authenticated_malformed_lz4", 0),
    "A2_TAIL": ("rtl/rivet_a2_ddr.sv", "amm_read ? 64'hffffffffffffffff : native_tx[575:512];",
                "64'hffffffffffffffff;", "gcm_tails_1_to_15", 0),
}


class SimulationFailure(ValueError):
    def __init__(self, message, witness):
        super().__init__(message)
        self.witness = witness


def simulate(kind, vectors, *, golden=None, mutant=None, deadline=1200, jobs=8):
    shell = kind == "softshell"
    top = f"{kind}_tb"
    manifest = load_json(ROOT / "rtl/longspeak_sources.json")
    sources = ([f"{SHELL}/Types/ShellTypes.sv"] if shell else []) + [
        name for name in manifest["sources"] if name.endswith(".sv")]
    if shell:
        sources.extend((f"{SHELL}/longspeak_dma_cdc.sv", f"{SHELL}/SoftShell.sv"))
    sources.append(f"tests/{top}.sv")

    with tempfile.TemporaryDirectory(dir="/tmp", prefix=f"rivet-{kind}-") as dirname:
        stage = Path(dirname)
        for path in sources:
            (stage / path).parent.mkdir(exist_ok=True, parents=True)
            shutil.copyfile(ROOT / path, stage / path)
        (stage / "tests/role_driver.svh").write_text(ROLE_DRIVER, encoding="ascii")
        byte_count, row_count = make_replay(stage, vectors)
        sources += ["tests/role_driver.svh", "jobs.txt", "fixture.mem"]
        defines = [f"RIVET_FIXTURE_BYTES={byte_count}"]
        if shell:
            defines.append("USE_ECC_DDR")
        if golden:
            parsed_gcm = gcm_fixtures(stage, golden)
            parsed_crc = crc_fixtures(stage)
            sources += ["gcm.txt", "crc.txt"]
        patches = None
        if mutant:
            path, old, new, _, _ = MUTATIONS[mutant]
            src = stage / path
            raw = src.read_text()
            require(raw.count(old) == 1, f"{mutant}: private negative edit not uniquely applicable")
            patches = {"file": path, "before": digest(src), "removed": old, "added": new}
            src.write_text(raw.replace(old, new), encoding="ascii")
            patches["after"] = digest(src)
            defines.append("RIVET_NEGATIVE")

        argv = [sys.executable, "-m", "vulcan_agent.vulcan_kit.simulation", "--project", str(stage),
                "--top", top, "--target", "bedrock-longspeak-arria10",
                "--timeout-s", str(timeout_left(deadline)), "--jobs", str(jobs)]
        if shell:
            argv += ["--vendor-lib", "altera_mf.v"]
        argv += [x for define in defines for x in ("--define", define)]
        argv += [x for source in sources for x in ("--input", source)]
        child = subprocess.run(argv, capture_output=True, text=True)
        if not child.stdout.strip():
            raise SimulationFailure("simulation runner did not produce a receipt",
                                    {"argv": argv, "exit_code": child.returncode, "stderr": child.stderr})
        report = json.loads(child.stdout)
        b = report["phases"]["build"]
        r = report["phases"].get("run")
        stdout = Path(r["stdout"]).read_text(errors="replace") if r else ""
        stderr = Path(r["stderr"]).read_text(errors="replace") if r else ""
        witness = {"tool": report["tool"], "argv": argv, "input_sha256": report["input_sha256"],
                   "target_profile": report["target_profile"], "build": b["result"],
                   "simulation": r["result"] if r else None, "patch": patches}
        if mutant:
            # A targeted counterfactual passes only on the exact asserted fault, never by failing to build.
            assertions = re.findall(r"^.*Assertion failed.*$", stdout + "\n" + stderr, re.MULTILINE)
            passed = (b["result"]["status"] == "passed" and report["inputs_current"] and r
                      and r["result"]["process_scope_settled"] is True
                      and type(r["result"]["exit_code"]) is int and r["result"]["exit_code"] != 0
                      and r["result"]["detail"] == "nonzero_exit" and len(assertions) == 1
                      and f"[{mutant}]" in assertions[0] and "RIVET_PASS" not in stdout)
            if not passed:
                raise SimulationFailure(f"{mutant}: not rejected by the intended compiled assertion",
                                        {**witness, "stdout_tail": stdout[-5000:], "stderr_tail": stderr[-10000:],
                                         "compiler_tail": Path(b["stderr"]).read_text(errors="replace")[-12000:]})
            return {**witness, "assertion": assertions[0]}
        if child.returncode != 0 or report["status"] != "passed" or f"RIVET_PASS rows={row_count} " not in stdout:
            raise SimulationFailure(f"{kind}: simulation did not satisfy the scoreboard",
                                    {**witness, "stdout_tail": stdout[-8000:], "stderr_tail": stderr[-8000:],
                                     "compiler_tail": Path(b["stderr"]).read_text(errors="replace")[-12000:]})

        events = []
        for line in stdout.splitlines():
            if line.startswith("RIVET_JOB "):
                _, id, status, size, crc, cycles, reads, writes = line.split()
                events.append({"job": id, "status": int(status, 16), "length": int(size), "crc32c": int(crc, 16),
                               "cycles": int(cycles), "read_beats": int(reads), "write_beats": int(writes)})
        if shell:
            require("RIVET_PROTOCOL " in stdout, "missing native SoftShell completion witness")
        if golden:
            detected = {}
            for name, data, length, tag, fault in re.findall(
                    r"^RIVET_GCM (\S+) (\w+) (\d+) (\w+) (\d+)$", stdout, re.MULTILINE):
                detected[name] = {"data": int(data, 16), "data_length": int(length),
                                  "tag": int(tag, 16), "auth_fault": int(fault)}
            crc = {int(tail): int(value, 16) for tail, value in
                   re.findall(r"^RIVET_CRC (\d+) 5 (\w+)$", stdout, re.MULTILINE)}
            require(detected == parsed_gcm and crc == parsed_crc, "missing or mismatched GCM/CRC RTL observations")
            witness["gcm"] = detected
            witness["oracle_sha256"] = digest(golden)
            witness["crc_unstalled"] = {"beats_per_clock": 1, "contiguous_beats_per_record": 5, "tail_crc32c": crc}
        for j in events:
            if j["job"].endswith((".seal", ".unseal")) and j["cycles"]:
                j["result_bytes_per_second_at_100mhz"] = j["length"] * 100_000_000 / j["cycles"]
        return {**witness, "jobs": events, "vectors": list(vectors),
                "coverage": [line for line in stdout.splitlines() if line.startswith(("RIVET_PASS ", "RIVET_PROTOCOL "))]}


def canary(vectors):
    selection = {"gmac_aad_series": (2,), "gcm_tails_1_to_15": (0, 14), "compressible_multiburst": (1,),
                 "entropy_raw_guard": (1,), "overlap_distances": (1,), "authenticated_malformed_lz4": (0,),
                 "forged_tag": (0,), "authenticated_bad_crc": (0, 1), "rfc_crc_tails_1_to_63": (0, 67),
                 "range_guard_recovery": (0, 4, 5)}
    return {name: {"steps": [vectors[name]["steps"][i] for i in indices]} for name, indices in selection.items()}


def negative_controls(vectors):
    workers = min(len(MUTATIONS), max(1, len(affinity()) // 2))
    per_build = max(1, min(8, len(affinity()) // workers))
    with concurrent.futures.ThreadPoolExecutor(max_workers=workers) as pool:
        futures = {}
        for tag, (_, _, _, name, index) in MUTATIONS.items():
            scenario = {name: {"steps": [vectors[name]["steps"][index]]}}
            futures[tag] = pool.submit(simulate, "softshell", scenario, mutant=tag, deadline=2400, jobs=per_build)
        return {"controls": {tag: run.result() for tag, run in futures.items()}}


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    commands = parser.add_subparsers(dest="command", required=True)
    for name in ("behavior", "softshell", "negative-controls", "matched-cpu", "board-preflight"):
        child = commands.add_parser(name, allow_abbrev=False)
        child.add_argument("--golden" if name == "behavior" else "--manifest", type=Path, required=True)
        child.add_argument("--report", type=Path, required=True)
    args = parser.parse_args(argv)
    started = time.monotonic()
    report = {"schema": "rivet-a2-verification/v1", "check": args.command,
              "engineering_acceptance": False, "physical_execution": False}
    try:
        if args.command == "behavior":
            result = simulate("behavior", ref.fixtures(), golden=args.golden, jobs=min(8, len(affinity())))
        elif args.command == "matched-cpu":
            result = native_cpu(args.manifest)
        elif args.command == "board-preflight":
            result = board_preflight(args.manifest)
        else:
            _, vectors, _, _ = manifest_vectors(args.manifest)
            if args.command == "softshell":
                result = simulate("softshell", canary(vectors), jobs=min(8, len(affinity())))
            else:
                result = negative_controls(vectors)
        report.update(status="passed", observations=result)
    except (OSError, ValueError, subprocess.SubprocessError) as error:
        report.update(status="failed", error=str(error))
        if isinstance(error, SimulationFailure):
            report["first_failing_witness"] = error.witness
        print(str(error), file=sys.stderr)
    report["wall_s"] = time.monotonic() - started
    args.report.parent.mkdir(parents=True, exist_ok=True)
    with args.report.open("x", encoding="utf-8") as output:
        json.dump(report, output, indent=2)
        output.write("\n")
    return 0 if report["status"] == "passed" else 1


if __name__ == "__main__":
    raise SystemExit(main())
