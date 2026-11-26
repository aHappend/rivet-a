"""Byte-oriented FIPS 197 AES-128 reference, independent of the RTL."""

from functools import lru_cache


def _multiply(a, b):
    product = 0
    while b:
        if b & 1:
            product ^= a
        a = (a << 1) ^ (0x11B if a & 0x80 else 0)
        b >>= 1
    return product


def _substitute(value):
    inverse, power, exponent = 1, value, 254
    while exponent:
        if exponent & 1:
            inverse = _multiply(inverse, power)
        power = _multiply(power, power)
        exponent >>= 1
    affine = inverse ^ 0x63
    for shift in range(1, 5):
        affine ^= ((inverse << shift) | (inverse >> (8 - shift))) & 0xFF
    return affine


_FORWARD = tuple(map(_substitute, range(256)))
_INVERSE = tuple(sorted(range(256), key=_FORWARD.__getitem__))
_MIX = (2, 3, 1, 1)
_UNMIX = (14, 11, 13, 9)


@lru_cache(maxsize=128)
def _round_keys(key):
    keys, rcon = [key], 1
    for _ in range(10):
        previous = keys[-1]
        tail = [_FORWARD[previous[i]] for i in (13, 14, 15, 12)]
        tail[0] ^= rcon
        next_key = bytearray()
        for i, byte in enumerate(previous):
            next_key.append(byte ^ (tail[i] if i < 4 else next_key[i - 4]))
        keys.append(bytes(next_key))
        rcon = _multiply(rcon, 2)
    return keys


def _xor(a, b):
    return bytes(x ^ y for x, y in zip(a, b, strict=True))


def _mix(state, coefficients):
    output = bytearray()
    for offset in range(0, 16, 4):
        for row in range(4):
            value = 0
            for col in range(4):
                value ^= _multiply(state[offset + col], coefficients[(col - row) % 4])
            output.append(value)
    return bytes(output)


def aes128(key, blocks, decrypt=False):
    """Transform complete 16-byte blocks in printed byte order, without padding."""
    if len(key) != 16 or len(blocks) % 16:
        raise ValueError("AES-128 requires a 16-byte key and whole blocks")
    keys = _round_keys(key)
    if decrypt:
        keys = keys[::-1]
    sbox = _INVERSE if decrypt else _FORWARD
    step = -1 if decrypt else 1
    output = bytearray()
    for offset in range(0, len(blocks), 16):
        state = _xor(blocks[offset:offset + 16], keys[0])
        for index, key in enumerate(keys[1:], 1):
            state = bytes(sbox[state[4 * ((col + step * row) % 4) + row]]
                          for col in range(4) for row in range(4))
            if not decrypt and index < 10:
                state = _mix(state, _MIX)
            state = _xor(state, key)
            if decrypt and index < 10:
                state = _mix(state, _UNMIX)
        output.extend(state)
    return bytes(output)
