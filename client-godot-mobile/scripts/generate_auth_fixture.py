"""Generate deterministic RSA-OAEP-SHA256 fixtures for chat.v1 auth tests.

The fixture contains only public material (public key + ciphertext). The
throwaway private key lives in memory while this script runs, is used to
assert that the ciphertext really decrypts back to the fixture password, and
is never written to disk.

Run with the project Python interpreter:
    python client-godot-mobile/scripts/generate_auth_fixture.py

Requires `cryptography` (already a server test dependency).
"""

from __future__ import annotations

import base64
import hashlib
import json
from pathlib import Path

from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import padding, rsa

PROJECT = Path(__file__).resolve().parents[1]
FIXTURE = PROJECT.parent / "contracts" / "chat_v1" / "fixtures" / "auth.json"
HLEN = 32


def mgf1(seed: bytes, length: int) -> bytes:
    output = bytearray()
    counter = 0
    while len(output) < length:
        output.extend(hashlib.sha256(seed + counter.to_bytes(4, "big")).digest())
        counter += 1
    return bytes(output[:length])


def oaep_encode(message: bytes, size: int, seed: bytes) -> bytes:
    if len(seed) != HLEN:
        raise ValueError("seed must be 32 bytes")
    max_message = size - 2 * HLEN - 2
    if len(message) > max_message:
        raise ValueError("message too long")
    label_hash = hashlib.sha256(b"").digest()
    padding_bytes = b"\x00" * (max_message - len(message))
    data_block = label_hash + padding_bytes + b"\x01" + message
    data_mask = mgf1(seed, size - HLEN - 1)
    masked_data = bytes(a ^ b for a, b in zip(data_block, data_mask))
    seed_mask = mgf1(masked_data, HLEN)
    masked_seed = bytes(a ^ b for a, b in zip(seed, seed_mask))
    return b"\x00" + masked_seed + masked_data


def vector(public_key: rsa.RSAPublicKey, password: str, seed_hex: str) -> dict:
    numbers = public_key.public_numbers()
    size = (numbers.n.bit_length() + 7) // 8
    encoded = oaep_encode(password.encode("utf-8"), size, bytes.fromhex(seed_hex))
    ciphertext = pow(int.from_bytes(encoded, "big"), numbers.e, numbers.n)
    raw = ciphertext.to_bytes(size, "big")
    return {
        "password": password,
        "password_utf8_hex": password.encode("utf-8").hex(),
        "seed_hex": seed_hex,
        "ciphertext_b64": base64.b64encode(raw).decode("ascii"),
    }


def main() -> None:
    private_key = rsa.generate_private_key(public_exponent=65537, key_size=2048)
    public_key = private_key.public_key()
    pem = public_key.public_bytes(
        serialization.Encoding.PEM,
        serialization.PublicFormat.SubjectPublicKeyInfo,
    ).decode("ascii")

    vectors = [
        vector(public_key, "correct horse battery staple", "00" * 31 + "01"),
        vector(public_key, "洛天依 é 🌍 密码", "a1" * 32),
    ]

    for item in vectors:
        size = (public_key.public_numbers().n.bit_length() + 7) // 8
        raw = base64.b64decode(item["ciphertext_b64"])
        decoded = private_key.decrypt(
            raw,
            padding.OAEP(
                mgf=padding.MGF1(algorithm=hashes.SHA256()),
                algorithm=hashes.SHA256(),
                label=None,
            ),
        ).decode("utf-8")
        assert decoded == item["password"], "fixture ciphertext does not round-trip"

    document = {
        "contract": "chat.v1.auth",
        "status": "mvp",
        "generated_by": "client-godot-mobile/scripts/generate_auth_fixture.py",
        "note": (
            "TEST KEY ONLY. The key pair is generated per regeneration and the "
            "private key is discarded; never reuse this key for a real server."
        ),
        "algorithm": {
            "key": "RSA-2048",
            "exponent": 65537,
            "padding": "OAEP",
            "hash": "SHA-256",
            "mgf": "MGF1-SHA-256",
            "label": "",
            "max_password_utf8_bytes": 190,
        },
        "public_key_pem": pem,
        "vectors": vectors,
        "invalid_vectors": [
            {"name": "not_pem", "public_key_pem": "not a pem", "code": "ENCRYPTION_ERROR"},
            {
                "name": "bad_base64_pem",
                "public_key_pem": (
                    "-----BEGIN PUBLIC KEY-----\nnot-base64!!\n"
                    "-----END PUBLIC KEY-----\n"
                ),
                "code": "ENCRYPTION_ERROR",
            },
            {
                "name": "password_too_long",
                "public_key_pem": pem,
                "password_utf8_bytes": 191,
                "code": "ENCRYPTION_ERROR",
            },
        ],
    }
    FIXTURE.parent.mkdir(parents=True, exist_ok=True)
    FIXTURE.write_text(
        json.dumps(document, ensure_ascii=False, indent=2) + "\n",
        encoding="utf-8",
    )
    print(f"wrote {FIXTURE.relative_to(PROJECT.parent)}")


if __name__ == "__main__":
    main()
