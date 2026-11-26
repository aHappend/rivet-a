"""Matched single-core CPU baseline using OpenSSL's native EVP implementation."""

import ctypes as C
import ctypes.util
import hashlib
import json
import math
import os
from pathlib import Path
import statistics
import sys
import time

sys.dont_write_bytecode = True
from aes_reference import aes128

WORKLOAD = Path(__file__).with_name("matched_workload.json")
WARMUP = 32
SAMPLES = 31
JOBS_PER_SAMPLE = 128


def load_workload(raw):
    document = json.loads(raw)
    if document["schema"] != "rivet-a1-matched-aes128/v1" or document["block_bytes"] != 16:
        raise ValueError("unexpected matched workload schema")
    seen = set()
    for job in document["jobs"]:
        job_id = job["id"]
        if (job_id in seen or job["direction"] not in ("encrypt", "decrypt")
                or job["key_mode"] not in ("cached", "rekey")):
            raise ValueError(f"{job_id}: invalid or duplicate job")
        seen.add(job_id)
        count = job["block_count"]
        if type(count) is not int or count < 1:
            raise ValueError(f"{job_id}: invalid block count")
        length = 16 * count
        key = bytes.fromhex(job["key_hex"])
        if ("input_hex" in job) == ("input_seed" in job):
            raise ValueError(f"{job_id}: supply exactly one input representation")
        payload = (bytes.fromhex(job["input_hex"]) if "input_hex" in job else
                   hashlib.shake_256(job["input_seed"].encode("utf-8")).digest(length))
        if len(payload) != length:
            raise ValueError(f"{job_id}: block count does not match input bytes")
        expected = aes128(key, payload, job["direction"] == "decrypt")
        if "known_output_hex" in job and expected != bytes.fromhex(job["known_output_hex"]):
            raise ValueError(f"{job_id}: reference disagrees with known answer")
        yield job, key, payload, expected
    if not seen:
        raise ValueError("matched workload has no jobs")


class EVP:
    def __init__(self):
        name = ctypes.util.find_library("crypto")
        if not name:
            raise RuntimeError("native OpenSSL libcrypto not found")
        self.library = C.CDLL(name)
        ptr, integer, intptr = C.c_void_p, C.c_int, C.POINTER(C.c_int)
        self.new = self.bind("EVP_CIPHER_CTX_new", ptr)
        self.free = self.bind("EVP_CIPHER_CTX_free", None, ptr)
        self.cipher = self.bind("EVP_aes_128_ecb", ptr)()
        self.init = self.bind("EVP_CipherInit_ex", integer, ptr, ptr, ptr, ptr, ptr, integer)
        self.padding = self.bind("EVP_CIPHER_CTX_set_padding", integer, ptr, integer)
        self.update = self.bind("EVP_CipherUpdate", integer, ptr, ptr, intptr, ptr, integer)
        self.final = self.bind("EVP_CipherFinal_ex", integer, ptr, ptr, intptr)
        self.version = self.bind("OpenSSL_version", C.c_char_p, integer)(0).decode()
        if not self.cipher:
            raise RuntimeError("OpenSSL does not provide EVP AES-128-ECB")

    def bind(self, name, result, *arguments):
        fn = getattr(self.library, name)
        fn.restype, fn.argtypes = result, arguments
        return fn

    def identity(self):
        class DlInfo(C.Structure):
            _fields_ = [("filename", C.c_char_p), ("base", C.c_void_p),
                        ("symbol", C.c_char_p), ("address", C.c_void_p)]

        locate = C.CDLL(None).dladdr
        locate.argtypes = [C.c_void_p, C.POINTER(DlInfo)]
        locate.restype = C.c_int
        info = DlInfo()
        if not locate(C.cast(self.update, C.c_void_p), C.byref(info)) or not info.filename:
            raise RuntimeError("could not identify the loaded libcrypto")
        path = Path(os.fsdecode(info.filename)).resolve(strict=True)
        return {"version": self.version, "path": str(path),
                "sha256": hashlib.sha256(path.read_bytes()).hexdigest()}


def benchmark(evp, job, key, payload, expected):
    context = evp.new()
    if not context:
        raise RuntimeError("EVP_CIPHER_CTX_new failed")
    key_buffer = C.create_string_buffer(key)
    source = C.create_string_buffer(payload)
    output = C.create_string_buffer(len(payload) + 16)
    length = C.c_int()
    length_ptr = C.byref(length)
    tail = C.byref(output, len(payload))
    rekey = job["key_mode"] == "rekey"

    def initialize():
        if (evp.init(context, evp.cipher, None, key_buffer, None, int(job["direction"] == "encrypt")) != 1
                or evp.padding(context, 0) != 1):
            raise RuntimeError("EVP AES-128-ECB key/direction setup failed")

    def finish():
        if evp.final(context, tail, length_ptr) != 1 or length.value != 0:
            raise RuntimeError("EVP finalization failed or emitted unexpected padding")

    def run_job():
        if rekey:
            initialize()
        if evp.update(context, output, length_ptr, source, len(payload)) != 1 or length.value != len(payload):
            raise RuntimeError("EVP update failed or did not emit all complete blocks")
        if rekey:
            finish()

    def compare():
        actual = output.raw[:len(payload)]
        if actual != expected:
            index = next(i for i, (a, b) in enumerate(zip(actual, expected, strict=True)) if a != b)
            raise ValueError(f"{job['id']}: byte {index}: expected {expected[index]:02x}, got {actual[index]:02x}")

    try:
        if not rekey:
            initialize()
        run_job()
        compare()
        for _ in range(WARMUP):
            run_job()
        per_job_ns = []
        for _ in range(SAMPLES):
            start = time.perf_counter_ns()
            for _ in range(JOBS_PER_SAMPLE):
                run_job()
            per_job_ns.append((time.perf_counter_ns() - start) / JOBS_PER_SAMPLE)
            compare()
        if not rekey:
            finish()
        return {"id": job["id"], "direction": job["direction"], "key_mode": job["key_mode"],
                "blocks": job["block_count"], "compared_bytes": len(expected),
                "input_sha256": hashlib.sha256(payload).hexdigest(),
                "output_sha256": hashlib.sha256(expected).hexdigest(),
                "ns_per_job": {"min": min(per_job_ns), "median": statistics.median(per_job_ns),
                               "p95": sorted(per_job_ns)[math.ceil(.95 * SAMPLES) - 1],
                               "samples": per_job_ns}}
    finally:
        evp.free(context)


def cpu_model(cpu):
    for entry in Path("/proc/cpuinfo").read_text().split("\n\n"):
        fields = dict(tuple(part.strip() for part in line.split(":", 1))
                      for line in entry.splitlines() if ":" in line)
        if fields.get("processor") == str(cpu) and fields.get("model name"):
            return fields["model name"]
    raise RuntimeError(f"CPU model missing for logical CPU {cpu}")


def main():
    evidence = {"schema": "rivet-a1-matched-cpu/v1", "status": "failed", "jobs": []}
    try:
        granted = sorted(os.sched_getaffinity(0))
        cpu = granted[0]
        os.sched_setaffinity(0, {cpu})
        evp = EVP()
        raw = WORKLOAD.read_bytes()
        evidence.update(workload_sha256=hashlib.sha256(raw).hexdigest(),
                        cpu={"model": cpu_model(cpu), "granted_affinity": granted,
                             "measured_affinity": sorted(os.sched_getaffinity(0))},
                        libcrypto=evp.identity(), warmup_jobs=WARMUP, jobs_per_sample=JOBS_PER_SAMPLE,
                        boundary={"cached": "EVP update with preinstalled key and no padding",
                                  "rekey": "EVP key/direction setup, update and no-padding finalization",
                                  "both": "Includes Python/ctypes call and status overhead; excludes allocation, reference, and comparison"})
        for job in load_workload(raw):
            evidence["jobs"].append(benchmark(evp, *job))
        evidence["status"] = "passed"
    except (OSError, ValueError, RuntimeError, KeyError) as error:
        evidence["first_failure"] = str(error)
        print(error, file=sys.stderr)
    output = Path("evidence/matched_cpu.json")
    output.parent.mkdir(exist_ok=True)
    output.write_text(json.dumps(evidence, indent=2) + "\n")
    return int(evidence["status"] != "passed")


if __name__ == "__main__":
    sys.exit(main())
