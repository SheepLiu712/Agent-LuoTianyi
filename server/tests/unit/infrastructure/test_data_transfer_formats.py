"""Transfer acceptance at the pure byte boundary; all content is synthetic."""

import copy
import hashlib
import io
import json
import stat
import zipfile

import pytest

from src.infrastructure import data_transfer as transfer
from src.infrastructure.data_transfer import _archive


def _json(value):
    return json.dumps(value, ensure_ascii=False).encode("utf-8")


def _conversation():
    return {
        "uuid": "conversation-1",
        "user_id": "source-owner",
        "character_id": "luotianyi",
        "timestamp": "2020-01-02T03:04:05",
        "source": "user",
        "type": "text",
        "content": "你好，世界 🌟\n第二行",
        "meta_data": {"call_duration_ms": 1234},
    }


@pytest.fixture
def payload():
    stamp = "2020-01-02T03:04:05"
    ownership = {
        "owner_character_id": "luotianyi",
        "subject_user_id": "source-owner",
        "visibility": "user_private",
        "occurred_at": stamp,
        "created_at": stamp,
    }
    return {
        "format": "agentluo-data",
        "version": 2,
        "scope": "all",
        "source_user_id": "source-owner",
        "exported_at": "2026-11-19T08:00:00+00:00",
        "conversations": [_conversation()],
        "memory_objects": [
            {**ownership, "id": "object-1", "kind": "fact", "source_namespace": "fact", "source_record_id": "fact-1"},
        ],
        "memory_acceptances": [
            {
                "id": "acceptance-1",
                "owner_character_id": "luotianyi",
                "created_at": stamp,
                "source_namespace": "fact",
                "source_record_id": "fact-1",
                "input_kind": "accepted_fact",
                "object_id": "object-1",
                "input_hash": "a" * 64,
            },
        ],
        "memories": [
            {
                **ownership,
                "id": "memory-1",
                "object_id": "object-1",
                "acceptance_id": "acceptance-1",
                "content_kind": "fact",
                "position": 0,
                "content": "喜欢音乐♪",
                "material_map": [],
                "reply_to_content_id": None,
            },
        ],
        "contexts": [
            {
                "character_id": "luotianyi",
                "context_summary": "聊过音乐",
                "context_memory_count": 1,
                "maintenance_entry_id": "conversation-1",
                "updated_at": "2020-01-02T03:04:05",
            }
        ],
        "profile": {"description": "测试画像", "preferences": {"language": "中文"}},
        "media": [],
        "warnings": [],
        "chat_rounds": [],
        "chat_maintenance": [],
        "call_sessions": [],
        "call_maintenance": [],
        "dynamic_posts": [],
        "dynamic_comments": [],
        "memory_maintenance": [],
    }


def _with_media(payload):
    payload["conversations"][0]["meta_data"]["media_id"] = "media-1"
    data = b"synthetic-media-not-real-user-data"
    path = "media/media-1/content.bin"
    payload["media"] = [
        {
            "id": "media-1",
            "kind": "audio",
            "mime_type": "audio/wav",
            "duration_ms": 1234,
            "path": path,
            "sha256": hashlib.sha256(data).hexdigest(),
        }
    ]
    return {path: data}


def _package(payload, files=None, *, manifest_changes=None, extra=None):
    members = {"data.json": _json(payload), **(files or {}), **(extra or {})}
    manifest = {
        "format": "agentluo-data",
        "version": 2,
        "scope": payload.get("scope", "all"),
        "warnings": payload.get("warnings", []),
        "files": {path: hashlib.sha256(data).hexdigest() for path, data in members.items()},
    }
    manifest.update(manifest_changes or {})
    if manifest["version"] is _MISSING:
        manifest.pop("version")
    members["manifest.json"] = _json(manifest)
    return _zip(members)


def _zip(members):
    output = io.BytesIO()
    with zipfile.ZipFile(output, "w", compression=zipfile.ZIP_DEFLATED) as archive:
        for path, content in members.items():
            archive.writestr(path, content)
    return output.getvalue()


def test_only_root_data_json_has_a_larger_limit(payload, monkeypatch):
    monkeypatch.setattr(_archive, "MAX_ENTRY_BYTES", 1024)
    archive = transfer.encode_archive(payload, {})
    with zipfile.ZipFile(io.BytesIO(archive)) as package:
        size = package.getinfo("data.json").file_size
    assert size > 1024
    with pytest.raises(transfer.TransferFormatError, match="Archive member exceeds"):
        transfer.decode_import(_package(payload, extra={"media/data.json": b"x" * 1025}))
    monkeypatch.setattr(_archive, "MAX_DATA_JSON_BYTES", size)
    assert transfer.encode_archive(payload, {}) == archive
    transfer.decode_import(archive)
    monkeypatch.setattr(_archive, "MAX_DATA_JSON_BYTES", size - 1)
    with pytest.raises(transfer.TransferFormatError, match="TRANSFER_DATA_JSON_TOO_LARGE"):
        transfer.encode_archive(payload, {}, file_backed=True)
    with pytest.raises(transfer.TransferFormatError, match="TRANSFER_DATA_JSON_TOO_LARGE"):
        transfer.decode_import(archive)


def test_native_round_trip_keeps_unicode_metadata_contexts_memory_graph_and_bytes(payload):
    payload["source_format"] = "generic"
    files = _with_media(payload)
    original = copy.deepcopy(payload)
    archive = transfer.encode_archive(payload, files)
    decoded, decoded_files = transfer.decode_import(archive)
    assert decoded == {**original, "source_format": "native"}
    assert decoded_files == files and payload == original
    assert transfer.encode_archive(payload, files) == archive
    with zipfile.ZipFile(io.BytesIO(archive)) as package:
        manifest = json.loads(package.read("manifest.json"))
        assert set(package.namelist()) == {"manifest.json", "data.json", *files}
        assert manifest["files"]["data.json"] == hashlib.sha256(package.read("data.json")).hexdigest()


def test_native_metadata_json_and_profile_are_normalized_without_mutating_input(payload):
    payload["conversations"][0]["meta_data"] = '{"nested":{"字幕":"中文"}}'
    payload["profile"] = {"description": None, "preferences": '{"回复":"简短"}'}
    result, _ = transfer.decode_import(_package(payload))
    assert result["conversations"][0]["meta_data"] == {"nested": {"字幕": "中文"}}
    assert result["profile"] == {"description": "", "preferences": {"回复": "简短"}}
    assert isinstance(payload["conversations"][0]["meta_data"], str)


@pytest.mark.parametrize("scope", ["chat", "memory"])
def test_native_scope_filters_only_after_whole_archive_validation(payload, scope):
    files = _with_media(payload)
    decoded, result_files = transfer.decode_import(_package(payload, files), scope=scope)
    assert decoded["scope"] == scope
    if scope == "chat":
        assert decoded["contexts"] and decoded["conversations"] and result_files == files
        assert (
            decoded["memories"] == []
            and decoded["profile"] == {}
            and decoded["memory_objects"] == decoded["memory_acceptances"] == []
        )
    else:
        assert decoded["memories"] and decoded["profile"]
        assert decoded["conversations"] == decoded["contexts"] == decoded["media"] == []
        assert result_files == {}


def test_chat_native_allows_empty_profile_and_rejects_incompatible_scope(payload):
    payload.update(scope="chat", memories=[], memory_objects=[], memory_acceptances=[], profile={})
    archive = transfer.encode_archive(payload, {})
    assert transfer.decode_import(archive)[0]["scope"] == "chat"
    with pytest.raises(transfer.TransferFormatError, match="requested scope"):
        transfer.decode_import(archive, scope="memory")


def test_native_missing_media_is_explicit_and_never_gets_fabricated_bytes(payload):
    _with_media(payload)
    payload["media"][0].update(path=None, sha256=None)
    payload["warnings"] = ["媒体 media-1 的原始文件缺失。"]
    decoded, files = transfer.decode_import(transfer.encode_archive(payload, {}))
    assert files == {} and decoded["media"][0]["path"] is None
    payload["warnings"] = []
    with pytest.raises(transfer.TransferFormatError, match="reported"):
        transfer.encode_archive(payload, {})


_MISSING = object()


@pytest.mark.parametrize(
    ("manifest_version", "data_version"),
    [(1, 1), (1, 2), (2, 1)]
    + [pair for value in (19, "2", 2.0, True, False, _MISSING) for pair in ((value, 2), (2, value))],
)
def test_rejects_unsupported_versions_in_both_archive_documents(payload, manifest_version, data_version):
    payload["version"] = data_version
    if data_version is _MISSING:
        payload.pop("version")
    data = _package(payload, manifest_changes={"version": manifest_version})
    invalid_file = "manifest.json" if type(manifest_version) is not int or manifest_version != 2 else "data.json"
    with pytest.raises(transfer.TransferFormatError, match=rf"{invalid_file}: only version 2 is supported"):
        transfer.decode_import(data)


@pytest.mark.parametrize("version", [1, "2", 2.0, True])
def test_native_encoder_rejects_non_v2_payload(payload, version):
    payload["version"] = version
    with pytest.raises(transfer.TransferFormatError, match="only version 2 is supported"):
        transfer.encode_archive(payload, {})


@pytest.mark.parametrize("scope", ["unknown", "", None, [], 1])
def test_rejects_invalid_native_scope(payload, scope):
    payload["scope"] = scope
    with pytest.raises(transfer.TransferFormatError):
        transfer.decode_import(_package(payload))


@pytest.mark.parametrize(
    ("collection", "field", "value"),
    [
        ("conversations", "uuid", None),
        ("conversations", "timestamp", "not-a-date"),
        ("conversations", "content", {"unexpected": "object"}),
        ("conversations", "source", "system"),
        ("conversations", "user_id", "other-owner"),
        ("conversations", "meta_data", "[]"),
        ("memories", "subject_user_id", None),
        ("memories", "subject_user_id", "other-owner"),
        ("memories", "position", True),
        ("memories", "object_id", "missing-object"),
        ("contexts", "context_memory_count", -1),
        ("contexts", "updated_at", "bad"),
    ],
)
def test_rejects_malformed_native_business_fields(payload, collection, field, value):
    payload[collection][0][field] = value
    with pytest.raises(transfer.TransferFormatError):
        transfer.decode_import(_package(payload))


@pytest.mark.parametrize(
    "field",
    [
        "format",
        "version",
        "scope",
        "source_user_id",
        "exported_at",
        "conversations",
        "contexts",
        "memories",
        "profile",
        "media",
        "warnings",
    ],
)
def test_native_requires_explicit_complete_shape(payload, field):
    del payload[field]
    with pytest.raises(transfer.TransferFormatError):
        transfer.decode_import(_package(payload))


@pytest.mark.parametrize("preferences", [None, [], 123, "null", "[]"])
def test_native_rejects_non_object_preferences(payload, preferences):
    payload["profile"]["preferences"] = preferences
    with pytest.raises(transfer.TransferFormatError):
        transfer.decode_import(_package(payload))


def test_duplicate_record_id_and_embedding_projection_are_rejected(payload):
    payload["conversations"].append(copy.deepcopy(payload["conversations"][0]))
    with pytest.raises(transfer.TransferFormatError, match="Duplicate"):
        transfer.decode_import(_package(payload))
    payload["conversations"].pop()
    payload["conversations"][0]["meta_data"]["embedding"] = [1.0]
    with pytest.raises(transfer.TransferFormatError, match="administrator public aliases"):
        transfer.decode_import(_package(payload))


@pytest.mark.parametrize(
    "path", ["../escape", "/absolute", "C:/escape", "media\\escape", "media/../escape", "./data.json", "media//x"]
)
def test_archive_rejects_unsafe_paths_before_using_payload(payload, path):
    with pytest.raises(transfer.TransferFormatError):
        transfer.decode_import(_package(payload, extra={path: b"unsafe"}))


def test_archive_rejects_duplicate_and_case_colliding_paths(payload):
    output = io.BytesIO(_package(payload))
    with zipfile.ZipFile(output, "a") as package:
        with pytest.warns(UserWarning, match="Duplicate"):
            package.writestr("data.json", _json(payload))
    with pytest.raises(transfer.TransferFormatError, match="duplicate"):
        transfer.decode_import(output.getvalue())
    with pytest.raises(transfer.TransferFormatError, match="duplicate"):
        transfer.decode_import(_package(payload, extra={"DATA.JSON": b"case collision"}))


def test_archive_rejects_symlink_and_special_entries(payload):
    for mode in (stat.S_IFLNK, stat.S_IFIFO):
        output = io.BytesIO(_package(payload))
        with zipfile.ZipFile(output, "a") as archive:
            entry = zipfile.ZipInfo("media/link/content.bin")
            entry.create_system = 3
            entry.external_attr = (mode | 0o777) << 16
            archive.writestr(entry, "../../outside")
        with pytest.raises(transfer.TransferFormatError, match="special files"):
            transfer.decode_import(output.getvalue())


def test_archive_rejects_manifest_payload_and_media_checksum_errors(payload):
    files = _with_media(payload)
    checksums = {path: hashlib.sha256(data).hexdigest() for path, data in files.items()}
    checksums["data.json"] = "0" * 64
    with pytest.raises(transfer.TransferFormatError, match="checksum"):
        transfer.decode_import(_package(payload, files, manifest_changes={"files": checksums}))
    payload["media"][0]["sha256"] = "0" * 64
    with pytest.raises(transfer.TransferFormatError, match="Media checksum"):
        transfer.decode_import(_package(payload, files))


@pytest.mark.parametrize("manifest_changes", [{"scope": "chat"}, {"warnings": ["inconsistent"]}, {"files": {}}])
def test_archive_rejects_inconsistent_manifest(payload, manifest_changes):
    with pytest.raises(transfer.TransferFormatError):
        transfer.decode_import(_package(payload, manifest_changes=manifest_changes))


def test_archive_rejects_missing_unreferenced_and_misnamed_media(payload):
    files = _with_media(payload)
    with pytest.raises(transfer.TransferFormatError, match="missing files"):
        transfer.decode_import(_package(payload))
    with pytest.raises(transfer.TransferFormatError, match="unreferenced"):
        transfer.decode_import(_package(payload, files, extra={"secret.txt": b"not portable"}))
    payload["media"][0]["path"] = "media/other-id/content.bin"
    with pytest.raises(transfer.TransferFormatError, match="media path"):
        transfer.decode_import(_package(payload, files))


@pytest.mark.parametrize(
    ("module", "limit", "value"),
    [
        (transfer, "MAX_UPLOAD_BYTES", 1),
        (_archive, "MAX_ENTRY_BYTES", 32),
        (_archive, "MAX_EXPANDED_BYTES", 64),
        (_archive, "MAX_ARCHIVE_ENTRIES", 1),
    ],
)
def test_input_limits_reject_before_import(payload, monkeypatch, module, limit, value):
    data = _package(payload)
    monkeypatch.setattr(module, limit, value)
    with pytest.raises(transfer.TransferFormatError, match="limit|many|oversized"):
        transfer.decode_import(data)


@pytest.mark.parametrize(
    "data", [b"", b"PK\x03\x04broken", b"not json", b"\xff", b'{"messages":[],"messages":[]}', b"NaN", b"1e9999"]
)
def test_invalid_input_always_has_public_format_error(data):
    with pytest.raises(transfer.TransferFormatError):
        transfer.decode_import(data)


def test_native_json_is_not_mistaken_for_restoration_and_readable_is_not_importable(payload):
    with pytest.raises(transfer.TransferFormatError):
        transfer.decode_import(_json(payload))
    for format in ("markdown", "txt"):
        with pytest.raises(transfer.TransferFormatError):
            transfer.decode_import(transfer.render_readable(payload, format))


@pytest.mark.parametrize("format", ["markdown", "txt"])
def test_readable_copies_include_unicode_call_facts_memory_profile_and_missing_media(payload, format):
    _with_media(payload)
    payload["media"][0].update(path=None, sha256=None)
    payload["warnings"] = ["原始媒体缺失"]
    result = transfer.render_readable(payload, format).decode("utf-8")
    for expected in (
        "你好，世界 🌟",
        "2020-01-02T03:04:05",
        "call_duration_ms",
        "1234",
        "喜欢音乐♪",
        " · fact · ",
        "测试画像",
        "中文",
        "原始媒体缺失",
        "不可回放",
        "聊过音乐",
    ):
        assert expected in result
    assert result.startswith("# " if format == "markdown" else "AgentLuo")


def test_public_format_selectors_fail_explicitly(payload):
    with pytest.raises(transfer.TransferFormatError):
        transfer.render_readable(payload, "html")
    with pytest.raises(transfer.TransferFormatError):
        transfer.decode_import(transfer.encode_archive(payload, {}), scope="unknown")


@pytest.mark.parametrize(
    "data",
    [
        b'[{"title":"chat","mapping":{"message":{"message":{"author":{"role":"user"},'
        b'"content":{"content_type":"text","parts":["chat"]}}}},"current_node":"message"}]',
        b'{"user_name":"u","character_name":"c"}\n{"is_user":true,"mes":"chat"}',
        b'[{"role":"user","content":"chat"}]',
    ],
    ids=["chatgpt", "sillytavern", "generic"],
)
def test_native_decoder_rejects_third_party_history(data):
    with pytest.raises(transfer.TransferFormatError, match="native ZIP archive"):
        transfer.decode_import(data)


def test_native_rejects_non_finite_metadata_numbers_and_surrogate_text(payload):
    payload["conversations"][0]["meta_data"] = '{"number":1e9999}'
    with pytest.raises(transfer.TransferFormatError):
        transfer.decode_import(_package(payload))
    payload["conversations"][0]["meta_data"] = {}
    raw = _json(payload).replace("你好，世界".encode("utf-8"), b"\\ud800")
    manifest = {
        "format": "agentluo-data",
        "version": 2,
        "scope": "all",
        "warnings": [],
        "files": {"data.json": hashlib.sha256(raw).hexdigest()},
    }
    with pytest.raises(transfer.TransferFormatError):
        transfer.decode_import(_zip({"data.json": raw, "manifest.json": _json(manifest)}))


def test_native_corrupt_zip_crc_is_a_public_format_error(payload):
    output = io.BytesIO()
    with zipfile.ZipFile(output, "w", compression=zipfile.ZIP_STORED) as archive:
        archive.writestr("data.json", _json(payload))
    corrupted = output.getvalue().replace(b"source-owner", b"source-xxxxx", 1)
    with pytest.raises(transfer.TransferFormatError):
        transfer.decode_import(corrupted)


def test_disk_archive_roundtrip_above_old_expanded_limit(payload):
    from src.infrastructure.data_transfer._blob import FileBlob, content_digest

    content = FileBlob.temporary()
    for _ in range(60):
        content.stream.write(b"x" * 1024 * 1024)
    content.seal()
    files = {}
    for index in range(5):
        path = f"media/item-{index}/content.bin"
        files[path] = content
        payload["media"].append(
            {
                "id": f"item-{index}",
                "kind": "image",
                "mime_type": "image/png",
                "duration_ms": None,
                "path": path,
                "sha256": content_digest(content),
            }
        )
    archive = transfer.encode_archive(payload, files, file_backed=True)
    restored, decoded = transfer.decode_import(archive)
    assert len(restored["media"]) == 5
    assert sum(map(len, decoded.values())) == 300 * 1024 * 1024
    assert all(content_digest(value) == content_digest(content) for value in decoded.values())
