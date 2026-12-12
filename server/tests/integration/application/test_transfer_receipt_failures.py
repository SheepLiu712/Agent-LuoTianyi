"""HTTP-visible commit receipts remain truthful when result-file writes fail.

The shared fixture uses a fresh SQLite database, local temporary media and a
controlled embedding provider. No live user data or external model is accessed.
"""

import json
import logging
from datetime import datetime
from uuid import uuid4

import pytest
from integration.application import test_user_data_transfer as shared

from src.infrastructure.data_transfer import decode_import
from src.infrastructure.persistence.database.sql_database import AgentMemoryRecord, Conversation, MemoryEventBatch
from src.utils.logger import get_logger

transfer = shared.transfer


CONTENT = "synthetic imported history"


def _add_chat(state, content):
    identity = str(uuid4())
    with state.sessions() as db:
        db.add(
            Conversation(
                uuid=identity,
                user_id="bob",
                character_id="luotianyi",
                timestamp=datetime(2026, 1, 2, 12, 0),
                source="user",
                type="text",
                content=content,
                meta_data="{}",
            )
        )
        db.commit()
    return identity


def _chats(state):
    with state.sessions() as db:
        rows = db.query(Conversation).filter_by(user_id="bob").order_by(Conversation.uuid).all()
        return [(row.uuid, row.content, row.timestamp, row.meta_data) for row in rows]


def _backup(state, identity):
    response = state.client.get(f"/user/data/backups/{identity}", headers=state.headers("bob"))
    assert response.status_code == 200, response.text
    return decode_import(response.content)[0]


def test_sql_receipt_prevents_second_replace_when_sidecar_is_unreadable(transfer, monkeypatch):
    _add_chat(transfer, "original synthetic history")
    view = shared.preview(transfer, shared.native_chat_archive(transfer, CONTENT))
    workspace = transfer.service._workspace
    first = shared.commit(transfer, view, mode="replace", confirm_replace=True)
    assert first.status_code == 200, first.text
    result = first.json()
    assert result["success"] and result["committed"] and result["failed_phase"] is None
    workspace.save_result(view["preview_id"], "bob", {"committed": False})
    assert [row[1] for row in _chats(transfer)] == ["synthetic imported history"]
    assert [row["content"] for row in _backup(transfer, result["backup_id"])["conversations"]] == [
        "original synthetic history"
    ]
    # A second replace would delete this record, even if merge-style dedup were correct.
    sentinel = _add_chat(transfer, "created after the completed replacement")

    def fail_result(_identity, _owner):
        raise OSError("synthetic unreadable sidecar")

    monkeypatch.setattr(workspace, "result", fail_result)
    retried = shared.commit(transfer, view, mode="replace", confirm_replace=True)
    assert retried.status_code == 200, retried.text
    assert retried.json()["committed"] and retried.json()["success"]
    assert retried.json()["backup_id"] == result["backup_id"]
    assert len(_chats(transfer)) == 2 and sentinel in {row[0] for row in _chats(transfer)}
    assert transfer.repository.receipt("bob", view["preview_id"])["committed"] is True


def test_cache_refresh_failure_resumes_from_sql_receipt_after_preview_expires(transfer, monkeypatch):
    _add_chat(transfer, "original synthetic history")
    view = shared.preview(transfer, shared.native_chat_archive(transfer, CONTENT))

    def fail_clear_user(_user_id):
        raise OSError("synthetic cache refresh failure")

    clear_user = transfer.redis.clear_user
    monkeypatch.setattr(transfer.redis, "clear_user", fail_clear_user)
    first = shared.commit(transfer, view, mode="replace", confirm_replace=True)
    assert first.status_code == 200, first.text
    result = first.json()
    assert (result["success"], result["committed"], result["failed_phase"]) == (False, True, "index")
    assert [row[1] for row in _chats(transfer)] == [CONTENT]
    assert [row["content"] for row in _backup(transfer, result["backup_id"])["conversations"]] == [
        "original synthetic history"
    ]

    workspace = transfer.service._workspace
    directory = workspace.root / "previews" / view["preview_id"]
    info_file = directory / "info.json"
    info = json.loads(info_file.read_text(encoding="utf-8"))
    info["created_at"] = 0
    info_file.write_text(json.dumps(info), encoding="utf-8")
    workspace.cleanup_expired()
    assert not directory.exists()

    _add_chat(transfer, "created after the completed replacement")
    before_retry = _chats(transfer)
    monkeypatch.setattr(transfer.redis, "clear_user", clear_user)
    retry = shared.commit(transfer, view, mode="replace", confirm_replace=True)
    assert retry.status_code == 200, retry.text
    assert retry.json()["success"] and retry.json()["backup_id"] == result["backup_id"]
    assert _chats(transfer) == before_retry
    assert [path.name for path in (workspace.root / "backups").iterdir()] == [result["backup_id"]]


def test_replace_recovery_file_failure_returns_backup_and_preserves_original_sql(transfer, monkeypatch):
    _add_chat(transfer, "must remain untouched")
    original = _chats(transfer)
    view = shared.preview(transfer, shared.native_chat_archive(transfer, CONTENT))

    workspace = transfer.service._workspace
    original_put = workspace.put

    def fail_recovery(kind, *args):
        if kind == "recovery":
            raise OSError("synthetic recovery file failure")
        return original_put(kind, *args)

    monkeypatch.setattr(workspace, "put", fail_recovery)
    response = shared.commit(transfer, view, mode="replace", confirm_replace=True)
    assert response.status_code == 500, response.text
    detail = response.json()["detail"]
    assert detail["backup_id"] and detail["committed"] is False and detail["failed_phase"] == "commit"
    assert _chats(transfer) == original
    assert transfer.repository.receipt("bob", view["preview_id"]) is None
    assert [row["content"] for row in _backup(transfer, detail["backup_id"])["conversations"]] == [
        "must remain untouched"
    ]
    assert transfer.interactions.blocked == set()


@pytest.mark.parametrize("status", ["failed", "unavailable"])
def test_committed_legacy_preview_returns_existing_backup_without_replaying_candidates(transfer, status):
    workspace = transfer.service._workspace
    _add_chat(transfer, "historical imported chat")
    backup = workspace.put("backups", "bob", shared.native_chat_archive(transfer, "pre-replace chat"))
    preview_id = workspace.put(
        "previews",
        "bob",
        shared.v1_chat_archive(transfer, "historical imported chat"),
        {"scope": "chat"},
    )
    counts = {"conversations": 1, "memories": 0, "media": 0}
    committed = {
        "success": True,
        "committed": True,
        "failed_phase": None,
        "imported": counts,
        "skipped": dict.fromkeys(counts, 0),
        "backup_id": backup,
        "warnings": ["历史媒体缺失"],
    }
    legacy = {**committed, "extraction": {"status": status, "memories": 0}}
    with transfer.sessions.begin() as db:
        db.add_all(
            [
                MemoryEventBatch(
                    identity=f"data-transfer-commit:{preview_id}",
                    subject_user_id="bob",
                    envelope=json.dumps({"kind": "data_transfer_commit", "preview_id": preview_id}),
                    candidates=json.dumps(legacy),
                ),
                MemoryEventBatch(
                    identity="legacy-frozen",
                    subject_user_id="bob",
                    envelope=json.dumps({"kind": "explicit_external_import"}),
                    candidates='[{"memory_type":"user_fact","content":"unwritten frozen candidate"}]',
                ),
            ]
        )
    workspace.save_result(preview_id, "bob", {"committed": False, "backup_id": backup})
    sentinel = _add_chat(transfer, "created after historical replacement")
    response = shared.commit(transfer, {"preview_id": preview_id}, mode="replace", confirm_replace=True)
    assert response.status_code == 200, response.text
    assert response.json() == committed
    assert [row["content"] for row in _backup(transfer, backup)["conversations"]] == ["pre-replace chat"]
    assert len(_chats(transfer)) == 2 and sentinel in {row[0] for row in _chats(transfer)}
    with transfer.sessions() as db:
        assert db.query(AgentMemoryRecord).filter_by(subject_user_id="bob").count() == 0
        assert {row.identity for row in db.query(MemoryEventBatch)} == {
            f"data-transfer-commit:{preview_id}",
            "legacy-frozen",
        }
    assert transfer.repository.receipt("bob", preview_id) == legacy


@pytest.mark.parametrize("receipt", ["absent", "failed", "backup"])
def test_uncommitted_v1_preview_is_rejected_without_replacing_data(transfer, receipt):
    _add_chat(transfer, "existing chat")
    original = _chats(transfer)
    data = shared.v1_chat_archive(transfer, CONTENT)
    upload = transfer.client.post("/user/data/import/preview", content=data, headers=transfer.headers("bob"))
    assert upload.status_code == 400 and "only version 2 is supported" in upload.json()["detail"]["code"]

    workspace = transfer.service._workspace
    assert not list((workspace.root / "previews").glob("*"))
    preview_id = workspace.put("previews", "bob", data, {"scope": "chat"})
    backup = workspace.put("backups", "bob", data) if receipt == "backup" else None
    old = {"success": False, "committed": False, "failed_phase": "commit", "backup_id": backup}
    if receipt != "absent":
        workspace.save_result(preview_id, "bob", old)

    view = {"preview_id": preview_id}
    options = {"mode": "replace", "confirm_replace": True}
    status = shared.commit(transfer, view, status_only=True)
    assert status.status_code == 200 and status.json() == old
    other = shared.commit(transfer, view, user="alice", status_only=True)
    assert other.status_code == 404 and "backup_id" not in other.json()["detail"]
    other = shared.commit(transfer, view, user="alice", **options)
    assert other.status_code == 404 and "backup_id" not in other.json()["detail"]

    rejected = shared.commit(transfer, view, **options)
    assert rejected.status_code == 400, rejected.text
    detail = rejected.json()["detail"]
    assert "only version 2 is supported" in detail.pop("code")
    assert detail == {"committed": False, "failed_phase": "commit", "backup_id": backup}
    assert workspace.result(preview_id, "bob") == (None if receipt == "absent" else old)
    assert [path.name for path in (workspace.root / "backups").glob("*")] == ([backup] if backup else [])
    assert transfer.repository.receipt("bob", preview_id) is None
    assert _chats(transfer) == original
    if backup:
        path = f"/user/data/backups/{backup}"
        assert transfer.client.get(path, headers=transfer.headers("alice")).status_code == 404
        assert transfer.client.get(path, headers=transfer.headers("bob")).content == data


def test_commit_failure_logs_original_cause_with_operation_id(transfer, monkeypatch):
    """回执只暴露通用类型名时，服务端日志仍要能定位原始异常与操作标识。"""
    view = shared.preview(transfer, shared.native_chat_archive(transfer, CONTENT))
    logger = get_logger("application.user.data_transfer")
    messages = []

    class _Capture(logging.Handler):
        def emit(self, record):
            messages.append(self.format(record))

    handler = _Capture()
    logger.addHandler(handler)
    try:

        def fail_commit(*_args, **_kwargs):
            raise RuntimeError("synthetic sqlite commit failure")

        monkeypatch.setattr(transfer.repository, "apply", fail_commit)
        response = shared.commit(transfer, view)
    finally:
        logger.removeHandler(handler)

    assert response.status_code == 200, response.text
    result = response.json()
    assert result["success"] is False and result["committed"] is False
    assert result["error"] == "TransferCommitError"
    logged = "\n".join(messages)
    assert view["preview_id"] in logged
    assert "RuntimeError: synthetic sqlite commit failure" in logged
    assert "synthetic imported history" not in logged


def test_real_database_failure_hides_chat_parameters(transfer, tmp_path, monkeypatch):
    """实际SQL插入失败仍能诊断，但完整异常链不暴露聊天正文。"""
    from sqlalchemy import event

    from src.infrastructure.persistence.database import sql_database

    marker = "PRIVATE_CHAT_CONTENT_MUST_NOT_ENTER_LOG"
    view = shared.preview(transfer, shared.native_chat_archive(transfer, marker))
    old_engine = transfer.sessions.kw["bind"]
    monkeypatch.setattr(sql_database, "engine", sql_database.engine)
    monkeypatch.setattr(sql_database, "SessionLocal", sql_database.SessionLocal)
    sql_database.init_sql_db(str(tmp_path), "transfer.sqlite")
    engine = sql_database.engine
    transfer.sessions.configure(bind=engine)

    @event.listens_for(engine, "checkout")
    def readonly(connection, record, proxy):
        connection.execute("PRAGMA query_only=ON")

    messages = []

    class Capture(logging.Handler):
        def emit(self, record):
            messages.append(self.format(record))

    logger = get_logger("application.user.data_transfer")
    capture = Capture()
    logger.addHandler(capture)
    try:
        response = shared.commit(transfer, view)
        assert response.status_code == 200
        assert response.json()["committed"] is False
        logged = "\n".join(messages)
        assert "OperationalError" in logged
        assert "readonly" in logged
        assert view["preview_id"] in logged
        assert marker not in logged
    finally:
        logger.removeHandler(capture)
        transfer.sessions.configure(bind=old_engine)
        engine.dispose()
