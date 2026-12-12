"""Small RFC 6455 framing and RSA OAEP SHA-256 helpers using only the standard library."""

from __future__ import annotations

import base64
import hashlib
import hmac
import struct
from typing import BinaryIO

MAX_PACKET = 8 * 1024 * 1024
WS_GUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"


def websocket_accept(key: str) -> str:
    if len(base64.b64decode(key, validate=True)) != 16:
        raise ValueError("WebSocket key must decode to 16 bytes")
    return base64.b64encode(hashlib.sha1((key + WS_GUID).encode("ascii")).digest()).decode("ascii")


def read_exact(stream: BinaryIO, length: int) -> bytes:
    result = bytearray()
    while len(result) < length:
        chunk = stream.read(length - len(result))
        if not chunk:
            raise EOFError("peer disconnected")
        result.extend(chunk)
    return bytes(result)


def frame(payload: bytes, opcode: int = 1, final: bool = True, mask: bytes | None = None) -> bytes:
    size = len(payload)
    header = bytes([(128 if final else 0) | opcode])
    masked = 128 if mask is not None else 0
    if size < 126:
        header += bytes([masked | size])
    elif size <= 65535:
        header += bytes([masked | 126]) + struct.pack("!H", size)
    else:
        header += bytes([masked | 127]) + struct.pack("!Q", size)
    if mask is not None:
        if len(mask) != 4:
            raise ValueError("mask must contain four bytes")
        return header + mask + bytes(value ^ mask[index % 4] for index, value in enumerate(payload))
    return header + payload


def read_frame(stream: BinaryIO, require_mask: bool = True) -> tuple[bool, int, bytes]:
    first, second = read_exact(stream, 2)
    final, opcode = bool(first & 128), first & 15
    masked, length = bool(second & 128), second & 127
    if first & 112 or (require_mask and not masked) or (not require_mask and masked):
        raise ValueError("reserved bits or incorrect masking")
    if opcode not in (0, 1, 2, 8, 9, 10):
        raise ValueError("unknown opcode")
    if length == 126:
        length = struct.unpack("!H", read_exact(stream, 2))[0]
        if length < 126:
            raise ValueError("nonminimal frame length")
    elif length == 127:
        length = struct.unpack("!Q", read_exact(stream, 8))[0]
        if length <= 65535 or length & (1 << 63):
            raise ValueError("invalid 64-bit length")
    if length > MAX_PACKET or (opcode >= 8 and (not final or length > 125)):
        raise ValueError("frame exceeds budget or invalid control frame")
    mask = read_exact(stream, 4) if masked else b""
    payload = read_exact(stream, length)
    if masked:
        payload = bytes(value ^ mask[index % 4] for index, value in enumerate(payload))
    return final, opcode, payload


def mgf1(seed: bytes, size: int) -> bytes:
    return b"".join(hashlib.sha256(seed + struct.pack("!I", counter)).digest()
                    for counter in range((size + 31) // 32))[:size]


def xor_bytes(left: bytes, right: bytes) -> bytes:
    return bytes(first ^ second for first, second in zip(left, right, strict=True))


def decrypt_password(encoded: str, modulus: int, private_exponent: int) -> str:
    cipher = base64.b64decode(encoded, validate=True)
    size = (modulus.bit_length() + 7) // 8
    integer = int.from_bytes(cipher, "big")
    if len(cipher) != size or integer >= modulus:
        raise ValueError("invalid RSA ciphertext")
    block = pow(integer, private_exponent, modulus).to_bytes(size, "big")
    seed = xor_bytes(block[1:33], mgf1(block[33:], 32))
    data = xor_bytes(block[33:], mgf1(seed, size - 33))
    if block[0] != 0 or not hmac.compare_digest(data[:32], hashlib.sha256(b"").digest()):
        raise ValueError("invalid OAEP label")
    delimiter = data.find(b"\x01", 32)
    if delimiter < 0 or any(data[32:delimiter]):
        raise ValueError("invalid OAEP padding")
    return data[delimiter + 1:].decode("utf-8", errors="strict")
