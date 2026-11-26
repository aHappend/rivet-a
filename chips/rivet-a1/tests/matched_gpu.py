"""Managed V100 baseline for the same ten AES-128-ECB jobs as the CPU and FPGA."""

import hashlib
import json
import math
import os
from pathlib import Path
import statistics
import subprocess
import sys
import tempfile
import time

sys.dont_write_bytecode = True
from matched_cpu import JOBS_PER_SAMPLE, SAMPLES, WARMUP, WORKLOAD, load_workload

ROOT = Path(__file__).resolve().parents[1]
SOURCE = Path(__file__).with_suffix(".cu")
NVCC = Path("/usr/local/cuda-12.8/bin/nvcc")
GPU_UUID = "GPU-72785cc7-7de4-f849-e712-a03528e46823"
WORKLOAD_SHA256 = "7194885e52fa405c93090dd7b61a1e14ac5be7c3be25e71e74126a50cc9f3579"
METRICS = ("key_setup", "h2d", "device_compute", "d2h", "host_to_result")


def digest(path):
    with path.open("rb") as source:
        return hashlib.file_digest(source, "sha256").hexdigest()


def execution_deadline():
    start = time.monotonic()
    limits = [600.0]
    for name in ("VULCAN_PATROL_CHECK_TIMEOUT_S", "VULCAN_EXECUTION_DEADLINE"):
        if name in os.environ:
            limit = float(os.environ[name])
            if name == "VULCAN_EXECUTION_DEADLINE":
                limit -= time.time()
            if not math.isfinite(limit) or limit <= 0:
                raise ValueError(f"{name}: no valid execution budget remains")
            limits.append(limit)
    return start + min(limits)


def remaining(deadline):
    seconds = deadline - time.monotonic()
    if seconds <= 0:
        raise RuntimeError("matched_gpu execution deadline expired")
    return seconds


def distribution(values, payload_bytes=None):
    median = statistics.median(values)
    ordered = sorted(values)
    stats = {"sample_count": len(values), "min": ordered[0], "median": median,
             "p95": ordered[math.ceil(0.95 * len(values)) - 1], "samples": values}
    if payload_bytes is not None:
        stats["payload_bytes_per_s_at_median"] = payload_bytes * 1e9 / median
    return stats


def job_input(jobs):
    lines = [str(len(jobs))]
    for job, key, payload, expected in jobs:
        lines.append(" ".join((job["id"], str(int(job["direction"] == "decrypt")),
                               str(int(job["key_mode"] == "rekey")), str(len(payload)),
                               key.hex(), payload.hex(), expected.hex())))
    return "\n".join(lines) + "\n"


def positive(value):
    return type(value) in (int, float) and math.isfinite(value) and value > 0


def summarize_job(row, job, key, payload, expected):
    job_id = job["id"]
    if row.get("id") != job_id:
        raise ValueError(f"{job_id}: missing or out-of-order result (got {row.get('id')!r})")
    repeats = row.get("jobs_per_sample")
    if type(repeats) is not int or not 1 <= repeats <= JOBS_PER_SAMPLE:
        raise ValueError(f"{job_id}: invalid repetitions per sample")
    pilot = row.get("pilot_seconds")
    compared = 2 * (WARMUP + SAMPLES * repeats + (JOBS_PER_SAMPLE if repeats < JOBS_PER_SAMPLE else 0))
    if (row.get("warmups_per_boundary") != WARMUP or row.get("compared_invocations") != compared
            or not positive(pilot)):
        raise ValueError(f"{job_id}: missing pilot, warmup or compared-invocation evidence")

    raw_output = row.get("output_hex")
    if not isinstance(raw_output, str):
        raise ValueError(f"{job_id}: missing device output")
    try:
        actual = bytes.fromhex(raw_output)
    except ValueError as error:
        raise ValueError(f"{job_id}: invalid device output encoding") from error
    for index, (want, got) in enumerate(zip(expected, actual)):
        if want != got:
            raise ValueError(f"{job_id}: byte {index}: expected {want:02x}, got {got:02x}")
    if len(actual) != len(expected):
        index = min(len(actual), len(expected))
        raise ValueError(f"{job_id}: byte {index}: expected {len(expected)} output bytes, got {len(actual)}")

    rekey = job["key_mode"] == "rekey"
    cached_ns = row.get("cached_setup_ns")
    rows = row.get("samples_ns")
    if (not isinstance(rows, list) or len(rows) != SAMPLES or
            any(not isinstance(sample, list) or len(sample) != len(METRICS) for sample in rows)):
        raise ValueError(f"{job_id}: missing timing samples")
    timings = {}
    for metric, series in zip(METRICS, zip(*rows, strict=True), strict=True):
        if metric == "key_setup" and not rekey:
            if any(value != 0 for value in series) or not positive(cached_ns):
                raise ValueError(f"{job_id}: missing separate cached key/direction setup measurement")
            continue
        if not all(map(positive, series)):
            raise ValueError(f"{job_id}: missing or invalid {metric} timing samples")
        timings[metric] = distribution(list(series), None if metric == "key_setup" else len(payload))
    if rekey and cached_ns != 0:
        raise ValueError(f"{job_id}: unexpected cached key/direction setup for rekey")
    if not rekey:
        timings["cached_key_setup"] = distribution([cached_ns])
    return {"id": job_id, "direction": job["direction"], "key_mode": job["key_mode"],
            "key_hex": key.hex(), "blocks": job["block_count"],
            "known_answer": "known_output_hex" in job, "compared_bytes": len(actual),
            "compared_invocations": compared, "total_compared_bytes": compared * len(actual),
            "input_sha256": hashlib.sha256(payload).hexdigest(),
            "output_sha256": hashlib.sha256(actual).hexdigest(), "warmups_per_boundary": WARMUP,
            "jobs_per_sample": repeats, "pilot_seconds": pilot, "ns_per_job": timings}


def record(line, context):
    try:
        row = json.loads(line)
    except json.JSONDecodeError as error:
        raise ValueError(f"{context}: malformed CUDA payload record: {error}") from error
    if not isinstance(row, dict):
        raise ValueError(f"{context}: expected CUDA payload object")
    return row


def collect(result, jobs, evidence):
    lines = iter(result.stdout.splitlines())

    def read(context):
        line = next(lines, None)
        if line is None:
            if result.returncode:
                raise RuntimeError(result.stderr.strip() or f"CUDA payload exited {result.returncode}")
            raise RuntimeError(f"{context}: missing CUDA payload record")
        return record(line, context)

    device = read("device identity")
    evidence["device"] = device
    lease_match = device.get("uuid") == evidence["cuda_visible_devices"] == GPU_UUID
    evidence["lease_to_device_match"] = lease_match
    model = device.get("model")
    if not (lease_match and isinstance(model, str) and "V100" in model
            and device.get("compute_capability") == [7, 0]):
        raise RuntimeError(f"expected CUDA-visible V100 {GPU_UUID}, got {model!r} {device.get('uuid')!r}")
    for name in ("cuda_runtime_version", "cuda_driver_version"):
        if type(device.get(name)) is not int or device[name] <= 0:
            raise RuntimeError(f"missing CUDA device identity field {name}")
    for job, key, payload, expected in jobs:
        evidence["jobs"].append(summarize_job(read(job["id"]), job, key, payload, expected))
    if next(lines, None) is not None:
        raise RuntimeError("unexpected additional CUDA job evidence")
    if result.returncode:
        raise RuntimeError(result.stderr.strip() or f"CUDA payload exited {result.returncode}")


def main():
    evidence = {"schema": "rivet-a1-matched-gpu/v1", "status": "failed", "jobs": [],
                "expected_gpu_uuid": GPU_UUID, "cuda_visible_devices": os.environ.get("CUDA_VISIBLE_DEVICES"),
                "lease_to_device_match": False}
    try:
        deadline = execution_deadline()
        if evidence["cuda_visible_devices"] != GPU_UUID:
            raise RuntimeError(f"matched_gpu requires Runtime's CUDA_VISIBLE_DEVICES binding to {GPU_UUID}")
        raw = WORKLOAD.read_bytes()
        workload_sha256 = hashlib.sha256(raw).hexdigest()
        if workload_sha256 != WORKLOAD_SHA256:
            raise ValueError(f"matched workload hash mismatch: {workload_sha256}")
        jobs = list(load_workload(raw))
        if len(jobs) != 10 or sum("known_output_hex" in job for job, *_ in jobs) != 4:
            raise ValueError("expected ten matched jobs including four published known-answer jobs")
        version = subprocess.run([str(NVCC), "--version"], check=True, capture_output=True,
                                 text=True, timeout=remaining(deadline)).stdout.strip()
        if "release 12.8," not in version:
            raise RuntimeError(f"unexpected nvcc version at {NVCC}: {version!r}")
        evidence.update(workload_sha256=workload_sha256, workload="tests/matched_workload.json",
                        reference={"path": "tests/aes_reference.py",
                                   "sha256": digest(SOURCE.with_name("aes_reference.py"))},
                        compiler={"path": str(NVCC), "version": version, "sha256": digest(NVCC),
                                  "target": "sm_70"},
                        defaults={"warmups_per_boundary": WARMUP, "samples": SAMPLES,
                                  "jobs_per_sample": JOBS_PER_SAMPLE, "pilot_headroom_factor": 2.0},
                        boundary={
                            "key_setup": "CUDA events around device key expansion and direction install",
                            "cached_key_setup": "One setup before warmup; excluded from cached jobs",
                            "h2d": "CUDA events around asynchronous pinned-host payload upload",
                            "device_compute": "CUDA events around AES-128-ECB kernel with device-resident buffers",
                            "d2h": "CUDA events around asynchronous payload download to pinned host",
                            "host_to_result": "Steady-clock elapsed, enqueue through stream synchronization, "
                                              "including setup only for rekey; separate non-event pass",
                            "units": "ns per job; each sample is a mean over synchronized invocations; "
                                     "throughput counts one job payload in bytes",
                            "excluded": "Compilation, allocation, warmup, reference and output comparison",
                        })
        with tempfile.TemporaryDirectory(prefix="rivet-matched-gpu-", dir="/tmp") as scratch:
            binary = Path(scratch) / "matched_gpu"
            command = [str(NVCC), "-std=c++17", "-O3", "-arch=sm_70", str(SOURCE), "-o", str(binary)]
            evidence["compiler"]["argv"] = command
            subprocess.run(command, check=True, capture_output=True, text=True, timeout=remaining(deadline))
            evidence["binary_sha256"] = digest(binary)
            budget = remaining(deadline)
            result = subprocess.run([str(binary), GPU_UUID, str(budget)], input=job_input(jobs),
                                    capture_output=True, text=True, timeout=budget)
            collect(result, jobs, evidence)
        evidence["status"] = "passed"
    except (OSError, ValueError, RuntimeError, KeyError, subprocess.SubprocessError) as error:
        detail = error.stderr.strip() if isinstance(error, subprocess.CalledProcessError) and error.stderr else ""
        evidence["first_failure"] = f"{error}: {detail}" if detail else str(error)
        print(evidence["first_failure"], file=sys.stderr)
    output = ROOT / "evidence/matched_gpu.json"
    output.parent.mkdir(exist_ok=True)
    output.write_text(json.dumps(evidence, indent=2, allow_nan=False) + "\n")
    if evidence["status"] == "passed":
        print(f"Matched GPU: verified {len(evidence['jobs'])} AES-128 jobs on {GPU_UUID}")
    return int(evidence["status"] != "passed")


if __name__ == "__main__":
    sys.exit(main())
