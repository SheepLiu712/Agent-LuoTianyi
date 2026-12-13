"""Validate the chat.v1 shared fixtures.

The fixtures are the single source of truth for the Android client's focused
tests and for this portability check. They describe observable contracts only;
client behavior is exercised by the GDScript suite against these same files.
"""

from __future__ import annotations

import base64
import hashlib
import json
from pathlib import Path

import pytest
from cryptography.hazmat.primitives import serialization
from cryptography.hazmat.primitives.asymmetric import rsa

FIXTURES = Path(__file__).resolve().parents[1] / "fixtures"
CHAT_EVENTS = {
    "message.committed",
    "history.changed",
    "message.processing_failed",
}
ENVELOPE_KEYS = {"type", "ts", "payload"}


def load(name: str) -> dict:
    return json.loads((FIXTURES / name).read_text(encoding="utf-8"))


def mgf1(seed: bytes, length: int) -> bytes:
    output = bytearray()
    counter = 0
    while len(output) < length:
        output.extend(hashlib.sha256(seed + counter.to_bytes(4, "big")).digest())
        counter += 1
    return bytes(output[:length])


def oaep_encode(message: bytes, size: int, seed: bytes) -> bytes:
    label_hash = hashlib.sha256(b"").digest()
    max_message = size - 2 * 32 - 2
    assert len(message) <= max_message
    data_block = (
        label_hash + b"\x00" * (max_message - len(message)) + b"\x01" + message
    )
    data_mask = mgf1(seed, size - 33)
    masked_data = bytes(a ^ b for a, b in zip(data_block, data_mask))
    seed_mask = mgf1(masked_data, 32)
    masked_seed = bytes(a ^ b for a, b in zip(seed, seed_mask))
    return b"\x00" + masked_seed + masked_data


@pytest.fixture(scope="module")
def auth() -> dict:
    return load("auth.json")


@pytest.fixture(scope="module")
def ws() -> dict:
    return load("ws_frames.json")


@pytest.fixture(scope="module")
def history() -> dict:
    return load("history.json")


def test_auth_oaep_vectors(auth: dict) -> None:
    algorithm = auth["algorithm"]
    assert algorithm["key"] == "RSA-2048"
    assert algorithm["exponent"] == 65537
    assert algorithm["mgf"] == "MGF1-SHA-256"
    assert algorithm["label"] == ""
    assert algorithm["max_password_utf8_bytes"] == 190

    key = serialization.load_pem_public_key(auth["public_key_pem"].encode("ascii"))
    assert isinstance(key, rsa.RSAPublicKey)
    numbers = key.public_numbers()
    assert numbers.n.bit_length() == 2048
    assert numbers.e == 65537
    size = (numbers.n.bit_length() + 7) // 8

    for vector in auth["vectors"]:
        message = bytes.fromhex(vector["password_utf8_hex"])
        assert message.decode("utf-8") == vector["password"]
        encoded = oaep_encode(message, size, bytes.fromhex(vector["seed_hex"]))
        ciphertext = pow(int.from_bytes(encoded, "big"), numbers.e, numbers.n)
        assert base64.b64encode(ciphertext.to_bytes(size, "big")).decode("ascii") == (
            vector["ciphertext_b64"]
        )


def test_auth_invalid_vectors(auth: dict) -> None:
    for invalid in auth["invalid_vectors"]:
        assert invalid["code"] == "ENCRYPTION_ERROR"
        if "password_utf8_bytes" in invalid:
            assert (
                invalid["password_utf8_bytes"]
                > auth["algorithm"]["max_password_utf8_bytes"]
            )
        else:
            with pytest.raises(ValueError):
                serialization.load_pem_public_key(
                    invalid["public_key_pem"].encode("ascii")
                )


def test_ws_capabilities_are_text_only(ws: dict) -> None:
    capabilities = ws["capabilities"]
    assert capabilities["client_advertised"] == ["negative_ack_v1"]
    assert "chat_playback_v1" not in capabilities["client_advertised"]
    assert capabilities["forbidden_for_text_client"] == ["chat_playback_v1"]


def test_ws_frames_are_well_formed(ws: dict) -> None:
    scenario = ws["scenarios"][0]
    frames = scenario["frames"]
    assert [frame["seq"] for frame in frames] == list(range(1, len(frames) + 1))
    seen_types = {frame["frame"]["type"] for frame in frames}
    for frame in frames:
        envelope = frame["frame"]
        assert ENVELOPE_KEYS <= set(envelope)
        assert isinstance(envelope["type"], str) and envelope["type"]
        assert isinstance(envelope["ts"], int)
        assert isinstance(envelope["payload"], dict)
        assert frame["direction"] in {"client_to_server", "server_to_client"}
        if frame["direction"] == "client_to_server":
            assert envelope["client_msg_id"]
        if "reply_to" in envelope:
            assert envelope["reply_to"]
    for transition in scenario["transitions"]:
        assert transition["after"] in seen_types
    for notice in (
        frame for frame in frames if frame["frame"]["type"] in CHAT_EVENTS
    ):
        payload = notice["frame"]["payload"]
        if notice["frame"]["type"] in {"message.committed", "history.changed"}:
            assert payload["event_type"] == notice["frame"]["type"]


def test_ws_rejections_and_close_cases(ws: dict) -> None:
    for case in ws["rejection_cases"]:
        assert case["frame"]["type"] == "auth_error"
        assert case["frame"]["payload"]["code"] == case["expected_code"]
    for case in ws["close_cases"]:
        assert case["code"] in {1008, 1013}
        assert case["state"] in {"reconnecting", "auth_rejected"}
    for invalid in ws["invalid_frames"]:
        parsed = json.loads(invalid["raw"])
        assert not (
            isinstance(parsed, dict)
            and ENVELOPE_KEYS <= set(parsed)
            and isinstance(parsed["payload"], dict)
            and isinstance(parsed["ts"], int)
        )


def test_history_pages_are_consistent(history: dict) -> None:
    identity = history["identity"]
    for page in history["pages"]:
        response = page["response"]
        request = page["request"]
        assert response["history_epoch"] == identity["history_epoch"]
        assert request["protocol_version"] == history["limits"]["protocol_version"]
        assert 1 <= request["limit"] <= history["limits"]["max_page_size"]
        indexes = [item["index"] for item in response["items"]]
        assert indexes == sorted(indexes)
        assert len({item["uuid"] for item in response["items"]}) == len(indexes)
        covered = response["covered_range"]
        if indexes:
            assert indexes[0] > request["after_index"]
            assert indexes[-1] <= request["through_index"]
            assert indexes[0] >= covered["after_index"]
            assert indexes[-1] <= covered["through_index"]
        if response["has_more"]:
            boundary = (
                covered["after_index"]
                if request["direction"] == "desc"
                else covered["through_index"]
            )
            assert response["next_boundary"] == boundary
        else:
            assert response["next_boundary"] is None


def test_history_isolation_and_epoch(history: dict) -> None:
    identity = history["identity"]
    for case in history["isolation_cases"]:
        payload = case["payload"]
        if case["kind"] == "state":
            assert payload["user_id"] != identity["user_id"] or (
                payload["character_id"] != identity["character_id"]
            )
        elif case["kind"] == "page":
            assert payload["history_epoch"] != identity["history_epoch"]
        else:
            assert payload["character_id"] != identity["character_id"]
        assert case["expected_code"] in {
            "IDENTITY_MISMATCH",
            "HISTORY_EPOCH_MISMATCH",
        }

    change = history["epoch_change"]
    assert change["state"]["user_id"] == identity["user_id"]
    assert change["state"]["character_id"] == identity["character_id"]
    assert change["state"]["history_epoch"] != identity["history_epoch"]
    assert change["expected"] == {
        "epoch_changed": True,
        "cleared": True,
        "indexes": [],
    }
