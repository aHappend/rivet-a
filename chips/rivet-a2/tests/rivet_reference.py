"""Independent RIVET-A2 byte-format oracle and board fixture definitions."""

import ctypes
import hashlib
import struct
from functools import lru_cache

from cryptography.exceptions import InvalidTag
from cryptography.hazmat.primitives.ciphers.aead import AESGCM


MAGIC = "0x52495645545f4132"
SRC, SEALED, DEST, AAD = 0x10000, 0x40000, 0x80000, 0xC0000
STATUS_MASK = 0xFFE3
MAX_PLAIN = 131072
FAULT_BITS = {3: 0x20, 4: 0x80, 5: 0x40}
HEADER = struct.Struct("<4sBBHIIII12s28s")
RESULT = struct.Struct("<IIII")
SENTINEL = 0xA7


def require(condition, message):
    if not condition:
        raise ValueError(message)


def _crc_table():
    for i in range(256):
        for _ in range(8):
            i = (i >> 1) ^ (0x82F63B78 if i & 1 else 0)
        yield i


CRC_TABLE = tuple(_crc_table())


def crc32c(data):
    state = 0xFFFFFFFF
    for b in data:
        state = (state >> 8) ^ CRC_TABLE[(state ^ b) & 255]
    return state ^ 0xFFFFFFFF


def slot(prefix):
    return (int.from_bytes(prefix, "little") * 0x9E3779B1 & 0xFFFFFFFF) >> 20


def length_suffix(n):
    return b"" if n < 15 else b"\xff" * ((n - 15) // 255) + bytes([(n - 15) % 255])


def sequence(literals, distance=0, matched=0):
    m = matched - 4 if distance else 0
    return (bytes([min(len(literals), 15) * 16 + min(m, 15)])
            + length_suffix(len(literals)) + literals
            + (struct.pack("<H", distance) + length_suffix(m) if distance else b""))


def compress(data, stats=None):
    recent = {}
    cursor = anchor = 0
    encoded = bytearray()
    while cursor <= len(data) - 12:
        prefix = data[cursor:cursor + 4]
        bucket = slot(prefix)
        previous = recent.get(bucket)
        recent[bucket] = cursor
        if previous is not None and data[previous:previous + 4] != prefix and stats is not None:
            stats["collisions"] = stats.get("collisions", 0) + 1
        if previous is None or cursor - previous > 65535 or data[previous:previous + 4] != prefix:
            cursor += 1
            continue
        match = 4
        while cursor + match < len(data) - 5 and data[cursor + match] == data[previous + match]:
            match += 1
        encoded += sequence(data[anchor:cursor], cursor - previous, match)
        cursor += match
        anchor = cursor
    return bytes(encoded) + sequence(data[anchor:])


def decompress(coded, size, stats=None):
    pos = 0
    out = bytearray()

    def take_length(base):
        nonlocal pos
        if base == 15:
            while True:
                require(pos < len(coded), "truncated LZ4 length")
                extra = coded[pos]
                pos += 1
                base += extra
                if extra != 255:
                    break
        return base

    had_match = False
    while pos < len(coded):
        token = coded[pos]
        pos += 1
        n = take_length(token >> 4)
        require(pos + n <= len(coded) and len(out) + n <= size, "LZ4 literals overrun")
        out += coded[pos:pos + n]
        pos += n
        if pos == len(coded):
            require(len(out) == size and (not had_match or n >= 5), "LZ4 final length")
            return bytes(out)
        require(pos + 2 <= len(coded), "truncated LZ4 offset")
        distance = int.from_bytes(coded[pos:pos + 2], "little")
        pos += 2
        n = 4 + take_length(token & 15)
        require(0 < distance <= len(out) and len(out) + n <= size, "LZ4 match overrun or bad offset")
        if stats is not None:
            stats.setdefault("match_offsets", set()).add(distance)
            stats["overlap"] = stats.get("overlap", False) or n > distance
            stats["wrapped_match"] = stats.get("wrapped_match", False) or len(out) >= 65536
        out += (out[-distance:] * ((n + distance - 1) // distance))[:n]
        had_match = True
    raise ValueError("missing final LZ4 literal sequence")


@lru_cache(maxsize=1)
def lz4_library():
    lib = ctypes.CDLL("liblz4.so.1")
    lib.LZ4_decompress_safe.argtypes = [ctypes.c_char_p, ctypes.c_void_p, ctypes.c_int, ctypes.c_int]
    lib.LZ4_decompress_safe.restype = ctypes.c_int
    lib.LZ4_versionString.restype = ctypes.c_char_p
    return lib


def interoperable(coded, plain):
    dest = ctypes.create_string_buffer(max(1, len(plain)))
    size = lz4_library().LZ4_decompress_safe(coded, dest, len(coded), len(plain))
    require(size == len(plain) and dest.raw[:size] == plain, "independent liblz4 decoder disagrees")


def frame(key, nonce, aad, coded, plain_length, crc, raw=False):
    header = HEADER.pack(b"RVA2", 1, int(raw), 64, plain_length, len(coded), len(aad), crc,
                         nonce, bytes(28))
    return header + AESGCM(key).encrypt(nonce, coded, header + aad)


def seal(key, nonce, aad, plain, *, crosscheck=True):
    candidate = compress(plain)
    if crosscheck:
        interoperable(candidate, plain)
    raw = len(candidate) >= len(plain)
    return frame(key, nonce, aad, plain if raw else candidate, len(plain), crc32c(plain), raw)


def unseal(key, aad, record, capacity, *, crosscheck=True):
    if len(record) < 80:
        return 1, b"", 0
    magic, version, raw, hlen, n, k, a, crc, iv, reserved = HEADER.unpack_from(record)
    if (magic != b"RVA2" or version != 1 or raw > 1 or hlen != 64 or reserved != bytes(28)
            or a != len(aad) or k + 80 != len(record) or n > min(capacity, MAX_PLAIN)
            or (k != n if raw else k > n + n // 255 + 16)):
        return 1, b"", 0
    try:
        coded = AESGCM(key).decrypt(iv, record[64:], record[:64] + aad)
    except InvalidTag:
        return 3, b"", 0
    try:
        plain = coded if raw else decompress(coded, n)
    except ValueError:
        return 4, b"", 0
    if crosscheck and not raw:
        interoperable(coded, plain)
    if crc32c(plain) != crc:
        return 5, b"", 0
    return 0, plain, crc


def status(code):
    return (code << 8) | FAULT_BITS.get(code, 0) | 2


def beats(n):
    return (n + 63) // 64


def result(code, size=0, crc=0):
    return RESULT.pack(status(code), size, crc, beats(size))


def step_bytes(step):
    return tuple(bytes.fromhex(step[field]) for field in
                 ("key_hex", "nonce_hex", "aad_hex", "payload_hex", "record_hex"))


def altered(target, record, aad):
    if target == "aad":
        return record, bytes([aad[0] ^ 1]) + aad[1:]
    if target:
        pos = {"tag": len(record) - 1, "ciphertext": 64, "header": 20}[target]
        record = record[:pos] + bytes([record[pos] ^ 1]) + record[pos + 1:]
    return record, aad


def evaluate(step, *, crosscheck=True):
    key, iv, aad, plain, record = step_bytes(step)
    cap = step["destination_bytes"]
    prefix = b""
    if step["guard"]:
        return result(2 if step["guard"] == "no_key" else 1) + bytes([SENTINEL]) * (cap + 1)
    if step["mode"] == "seal":
        record = seal(key, iv, aad, plain, crosscheck=crosscheck)
        prefix = result(0, len(record), crc32c(plain)) + record
    record, aad = altered(step["change"], record, aad)
    code, opened, crc = unseal(key, aad, record, cap, crosscheck=crosscheck)
    return prefix + result(code, len(opened), crc) + opened + bytes([SENTINEL]) * (cap + 1 - len(opened))


def entropy(label, n):
    return hashlib.shake_256(("RVA2 fixture/" + label).encode("ascii")).digest(n)


def fixtures():
    vectors = {}

    def vector(name, *rows):
        steps = []
        for i, row in enumerate(rows):
            token = f"{name}/{i}"
            key = entropy("key/" + name, 16)
            iv = entropy("nonce/" + token, 12)
            plain = row.get("plain", b"")
            aad = row.get("aad", b"")
            coded = row.get("coded")
            record = b""
            if coded is not None or row.get("raw_import"):
                raw = coded is None
                record = frame(key, iv, aad, plain if raw else coded, len(plain),
                               row.get("crc", crc32c(plain)), raw)
            steps.append({
                "mode": "import" if record else "seal",
                "key_hex": key.hex(), "nonce_hex": iv.hex(), "aad_hex": aad.hex(),
                "payload_hex": "" if record else plain.hex(), "record_hex": record.hex(),
                "destination_bytes": len(plain), "change": row.get("change", ""),
                "guard": row.get("guard", ""),
            })
        vectors[name] = {"steps": steps}

    vector("gmac_aad_series", *({"aad": entropy(f"gmac/{n}", n)} for n in (1, 16, 63, 1024)))
    vector("gcm_tails_1_to_15", *({"plain": entropy(f"tail-data/{n}", 32 + n),
                                  "aad": entropy(f"tail-aad/{n}", 16 + n)} for n in range(1, 16)))
    vector("compressible_multiburst",
           {"plain": (bytes(range(83)) * 100)[:8191], "aad": entropy("multiburst-aad", 61)},
           {"plain": b"\x00" * 2049})
    vector("entropy_raw_guard", {"plain": entropy("raw/8193", 8193)},
           {"plain": entropy("raw/1031", 1031), "aad": b"raw reuse"})

    # Find unrelated four-byte words sharing a hash slot, then replay each prefix.
    words = []
    for x in range(1 << 20):
        word = x.to_bytes(4, "little")
        if slot(word) == slot(bytes(4)):
            words.append(word)
            if len(words) == 12:
                break
    require(len(words) == 12, "fixture lacks collision words")
    collision = b"".join(w + entropy(f"collision/{i}", 19) + w for i, w in enumerate(words))
    vector("lz4_hash_collisions", {"plain": collision + collision[11:] * 8 + b"final"})

    prefix = b"x" + b"y" * 65535
    crossing = sequence(b"xy", 1, 65534) + sequence(b"", 65535, 65531) + sequence(b"FINAL")
    vector("history_wrap_128k", {"plain": (bytes(range(251)) * 523)[:MAX_PLAIN]},
           {"plain": prefix + b"y" * 65531 + b"FINAL", "coded": crossing})
    lookback_prefix = b"AXYZ" + b"q" * (65535 - 4)
    lookback = sequence(b"AXYZq", 1, 65530) + sequence(b"", 65535, 24) + sequence(b"final!")
    vector("max_distance_65535", {"plain": lookback_prefix + lookback_prefix[:24] + b"final!",
                                 "coded": lookback, "aad": b"max offset"})
    literals = entropy("literal-import", 1033)
    vector("literal_only_import", {"plain": literals, "coded": sequence(literals)},
           {"plain": b"", "coded": sequence(b"")})
    vector("overlap_distances", *({"plain": (bytes(range(d)) * 1025)[:d + 1024] + b"TAIL!",
                                   "coded": sequence(bytes(range(d)), d, 1024) + sequence(b"TAIL!")}
                                  for d in (1, 2, 3, 7, 17)))
    vector("authenticated_malformed_lz4",
           {"plain": bytes(32), "coded": b"\x00\x00\x00\x50final"},
           {"plain": bytes(32), "coded": b"\xf0\xff"},
           {"plain": bytes(32), "coded": b"\x1fX\x01\x00\x40\x50final"},
           {"plain": bytes(32), "coded": b"\x50final"},
           {"plain": bytes(32), "coded": b"\x10X\x02\x00\x50final"})
    vector("forged_tag", {"plain": b"AAAA" * 257, "change": "tag"},
           {"aad": b"empty is authenticated", "change": "tag"})
    vector("tampered_header_aad_ciphertext", *({"plain": entropy("tamper/" + c, 129),
                                               "aad": b"domain", "change": c}
                                              for c in ("header", "aad", "ciphertext")))
    original = entropy("crc-original", 4097)
    changed = bytes([original[0] ^ 1]) + original[1:]
    vector("authenticated_bad_crc", {"plain": changed, "raw_import": True, "crc": crc32c(original)},
           {"plain": b"x" * 500, "coded": compress(b"x" * 500), "crc": 0},
           {"plain": original, "raw_import": True})

    rfc = (bytes(32), b"\xff" * 32, bytes(range(32)), bytes(reversed(range(32))))
    require(tuple(map(crc32c, rfc)) == (0x8A9136AA, 0x62A8AB43, 0x46DD794E, 0x113FDB5C)
            and crc32c(b"123456789") == 0xE3069283, "CRC-32C independent known answers differ")
    vector("rfc_crc_tails_1_to_63", *({"plain": p} for p in (*rfc, b"123456789")),
           *({"plain": entropy(f"ddr-tail/{n}", 128 + n)} for n in range(1, 64)))
    vector("jumbo_mixed_reuse", {"plain": entropy("jumbo", 16381), "aad": entropy("AAD/jumbo", 1023)},
           {"plain": b"abaca" * 2461}, {"plain": b"x"}, {"aad": b"reuse zero"})
    vector("range_guard_recovery", *({"plain": b"range recovery!", "guard": g}
                                    for g in ("overlap", "unaligned", "range", "capacity", "no_key", "")))
    return vectors


COVERAGE = {
    "aead_gcm_auth": ("gmac_aad_series", "gcm_tails_1_to_15", "forged_tag", "tampered_header_aad_ciphertext"),
    "lz4_full_duplex_compress": ("compressible_multiburst", "entropy_raw_guard", "lz4_hash_collisions", "history_wrap_128k"),
    "lz4_streaming_decompress": ("literal_only_import", "overlap_distances", "max_distance_65535",
                                 "history_wrap_128k", "authenticated_malformed_lz4"),
    "wide_beat_crc_dma": ("rfc_crc_tails_1_to_63", "authenticated_bad_crc", "jumbo_mixed_reuse", "range_guard_recovery"),
}


def coverage(vectors):
    def rows(name):
        return vectors[name]["steps"]

    require(set(vectors) == {n for names in COVERAGE.values() for n in names}, "board vector set changed")
    require([len(step_bytes(s)[3]) % 16 for s in rows("gcm_tails_1_to_15")] == list(range(1, 16)),
            "GCM tail sweep incomplete")
    require({len(step_bytes(s)[3]) % 64 for s in rows("rfc_crc_tails_1_to_63")} >= set(range(1, 64)),
            "DDR tail sweep incomplete")
    stats = {}
    plain = step_bytes(rows("lz4_hash_collisions")[0])[3]
    require(len(compress(plain, stats)) < len(plain) and stats.get("collisions", 0) >= 12,
            "collision vector does not stress replacement and compression")
    report = {"compressor_hash_collisions": stats["collisions"]}
    for name in ("entropy_raw_guard", "gcm_tails_1_to_15"):
        for step in rows(name):
            require(seal(*step_bytes(step)[:4])[5] == 1, f"{name} does not select raw")
    for name in ("history_wrap_128k", "max_distance_65535", "overlap_distances", "literal_only_import"):
        stats = {}
        for step in rows(name):
            key, iv, aad, _, record = step_bytes(step)
            if not record:
                continue
            coded = AESGCM(key).decrypt(iv, record[64:], record[:64] + aad)
            decompress(coded, step["destination_bytes"], stats)
        offsets = stats.get("match_offsets", set())
        require((name == "history_wrap_128k" and stats.get("wrapped_match") and 65535 in offsets)
                or (name == "max_distance_65535" and 65535 in offsets)
                or (name == "overlap_distances" and stats.get("overlap") and offsets == {1, 2, 3, 7, 17})
                or (name == "literal_only_import" and not offsets), f"{name} does not exercise intended LZ4 paths")
        report[name] = {**stats, "match_offsets": sorted(offsets)}
    for name, codes in (("authenticated_malformed_lz4", {4}), ("authenticated_bad_crc", {0, 5})):
        require({RESULT.unpack_from(evaluate(s))[0] >> 8 for s in rows(name)} == codes,
                f"{name} does not exercise intended result codes")
    return report
