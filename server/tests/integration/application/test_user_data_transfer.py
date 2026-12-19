"""隔离账号从真实 HTTP 迁移入口恢复 SQL、媒体和记忆；不使用现用数据。"""

import asyncio
import io
import json
from datetime import datetime
from hashlib import sha256
from types import SimpleNamespace
from uuid import uuid4
from zipfile import ZipFile

import pytest
from fastapi import FastAPI
from fastapi.testclient import TestClient
from PIL import Image
from sqlalchemy import create_engine
from sqlalchemy.orm import sessionmaker

from src.agent.memory import Memory, MemorySearchConfig
from src.agent.memory.contracts import MemoryAccess
from src.application.user.data_transfer import TransferWorkspace, UserDataTransferService
from src.domain.agent import MediaRef
from src.infrastructure.data_transfer import decode_import, encode_archive
from src.application.user.preferences import PreferencesService
from src.agent.preference_review import Reviewer
from src.infrastructure.persistence.preferences import PreferenceStore, load, save
from unittest.mock import AsyncMock
from src.infrastructure.media import PermanentMediaStore, create_media_resolver
from src.infrastructure.persistence.cognitive_maintenance import CognitiveMaintenanceBatchDraft
from src.infrastructure.persistence.database.redis_buffer import RedisBuffer
from src.infrastructure.persistence.database.services.conversation_service import ConversationService
from src.infrastructure.persistence.database.services.credential_service import CredentialService
from src.infrastructure.persistence.database.services.user_store import UserStore
from src.infrastructure.persistence.database.sql_database import (
    AgentMemoryRecord,
    Base,
    Conversation,
    ConversationContext,
    MemoryEventBatch,
    User,
)
from src.infrastructure.persistence.transfer_projections import TransferProjections
from src.infrastructure.persistence.user_data_transfer import UserDataRepository
from src.web.http import routes
from src.web.http.user_interface import UserInterface
from tests.integration.persistence.test_memory_v1_search import fact
from tests.integration.persistence.test_memory_v1_write import (
    CONFIG,
    Embeddings,
    build,
    initialize_index,
    initialize_schema,
)


class Interactions:
    def __init__(self):
        self.blocked = set()
        self.busy = False

    async def begin_user_data_transfer(self, user_id):
        if self.busy:
            raise RuntimeError("USER_INTERACTION_BUSY")
        assert user_id not in self.blocked
        self.blocked.add(user_id)
        return object()

    async def end_user_data_reset(self, user_id, token):
        self.blocked.remove(user_id)


@pytest.fixture
def transfer(tmp_path):
    engine = create_engine(f"sqlite:///{tmp_path / 'transfer.sqlite'}", connect_args={"check_same_thread": False})
    Base.metadata.create_all(engine)
    sessions = sessionmaker(bind=engine)
    redis = RedisBuffer()
    users = UserStore({}, sessions, redis)
    history = ConversationService(sql_session_factory=sessions, redis_buffer=redis, user_store=users)
    credentials = CredentialService(
        sql_session_factory=sessions,
        redis_buffer=redis,
        jwt_secret="offline-transfer-test",
        message_token_ttl_seconds=3600,
    )
    config = {"root": str(tmp_path / "media")}
    media, resolver = PermanentMediaStore(config), create_media_resolver(config)
    memory_root = tmp_path / "personal-memory"
    memory_root.mkdir()
    memory_engine = create_engine(f"sqlite:///{memory_root / 'memory.sqlite'}")
    initialize_schema(memory_engine)
    initialize_index(memory_root / "index", CONFIG)
    embedder = Embeddings()
    memory = Memory(
        store=build(memory_engine, embedder).record_store,
        character_ids=frozenset({"luotianyi", "other-character"}),
        search_config=MemorySearchConfig(count_tokens=len),
    )
    interactions = Interactions()
    repository = UserDataRepository(sessions)
    model = AsyncMock()
    governance = PreferencesService(PreferenceStore(sessions), Reviewer(model, ["歌姬"]), AsyncMock())
    service = UserDataTransferService(
        preferences=governance,
        repository=repository,
        projections=TransferProjections(media, resolver),
        memory_store=memory.record_store,
        interactions=interactions,
        redis=redis,
        workspace=TransferWorkspace(tmp_path / "transfers"),
        characters=("luotianyi", "other-character"),
    )
    with sessions() as db:
        db.add_all(
            [
                User(
                    uuid="alice",
                    username="alice",
                    password="hash-a",
                    auth_token="auth-a",
                    description="用户喜欢薄荷",
                    preferences='{"relationship":"朋友"}',
                ),
                User(uuid="bob", username="bob", password="hash-b", auth_token="auth-b"),
            ]
        )
        db.commit()
    runtime = SimpleNamespace(
        database_manager=SimpleNamespace(credential_service=credentials),
        user_data_transfer_service=service,
        user_interface=UserInterface(
            SimpleNamespace(credential_service=credentials, conversation_service=history), resolver
        ),
    )
    app = FastAPI()
    app.include_router(routes.router)
    app.dependency_overrides[routes.get_runtime] = lambda: runtime
    with TestClient(app) as client:
        yield SimpleNamespace(
            sessions=sessions,
            model=model,
            redis=redis,
            history=history,
            credentials=credentials,
            media=media,
            resolver=resolver,
            memory=memory,
            embedder=embedder,
            interactions=interactions,
            repository=repository,
            service=service,
            client=client,
            headers=lambda user: {"Authorization": f"Bearer {credentials.generate_message_token(user)}"},
        )
    memory_engine.dispose()
    engine.dispose()


def seed_native(state):
    media_id, text_id, image_id = (str(uuid4()) for _ in range(3))
    image = io.BytesIO()
    Image.new("RGB", (2, 2), "blue").save(image, format="PNG")
    state.media.persist_image(
        media_ref=MediaRef(media_id=media_id), owner_user_id="alice", data=image.getvalue(), mime_type="image/png"
    )
    stamp = datetime(2026, 1, 2, 12, 0)
    with state.sessions() as db:
        db.add_all(
            [
                Conversation(
                    uuid=text_id,
                    user_id="alice",
                    character_id="luotianyi",
                    timestamp=stamp,
                    source="user",
                    type="text",
                    content="测试用户喜欢薄荷",
                    meta_data="{}",
                ),
                Conversation(
                    uuid=image_id,
                    user_id="alice",
                    character_id="luotianyi",
                    timestamp=stamp,
                    source="user",
                    type="image",
                    content="蓝色图片",
                    meta_data=json.dumps({"media_id": media_id, "mime_type": "image/png"}),
                ),
                ConversationContext(
                    user_id="alice",
                    character_id="luotianyi",
                    context_summary="已有测试总结",
                    context_memory_count=2,
                    maintenance_entry_id=text_id,
                    updated_at=stamp,
                ),
            ]
        )
        db.commit()
    asyncio.run(state.memory.write(MemoryAccess("luotianyi", "alice"), fact("mint", "用户喜欢薄荷", user="alice")))
    return media_id


def native_chat_archive(state, content, *, source_user="alice"):
    payload = state.repository.snapshot(source_user, "chat")
    payload["conversations"] = [
        {
            "uuid": str(uuid4()),
            "user_id": source_user,
            "character_id": "luotianyi",
            "source": "user",
            "type": "text",
            "content": content,
            "meta_data": {},
            "timestamp": "2026-01-02T12:00:00",
        }
    ]
    payload["contexts"] = []
    return encode_archive(payload, {})


def v1_chat_archive(state, content, *, source_user="alice"):
    with ZipFile(io.BytesIO(native_chat_archive(state, content, source_user=source_user))) as original:
        manifest = json.loads(original.read("manifest.json"))
        payload = json.loads(original.read("data.json"))
    for key in (
        "chat_rounds",
        "chat_maintenance",
        "call_sessions",
        "call_maintenance",
        "memory_objects",
        "memory_acceptances",
        "dynamic_posts",
        "dynamic_comments",
        "memory_maintenance",
    ):
        payload.pop(key)
    payload.update(version=1, memory_edges=[])
    body = json.dumps(payload, ensure_ascii=False).encode("utf-8")
    manifest.update(version=1, files={"data.json": sha256(body).hexdigest()})
    result = io.BytesIO()
    with ZipFile(result, "w") as archive:
        archive.writestr("manifest.json", json.dumps(manifest))
        archive.writestr("data.json", body)
    return result.getvalue()


def preview(state, data, user="bob", **params):
    response = state.client.post("/user/data/import/preview", content=data, params=params, headers=state.headers(user))
    assert response.status_code == 200, response.text
    return response.json()


def commit(state, view, user="bob", **options):
    return state.client.post(
        "/user/data/import/commit", json={"preview_id": view["preview_id"], **options}, headers=state.headers(user)
    )


def test_http_native_cross_account_roundtrip_media_profile_and_repeat(transfer):
    seed_native(transfer)
    response = transfer.client.get("/user/data/export", headers=transfer.headers("alice"))
    assert response.status_code == 200, response.text
    assert "no-store" in response.headers["cache-control"]
    payload, files = decode_import(response.content)
    assert payload["source_user_id"] == "alice"
    assert b"auth-a" not in response.content and len(files) == 1
    view = preview(transfer, response.content)
    result = commit(transfer, view).json()
    assert result["success"] and result["committed"]
    assert result["imported"] == {"conversations": 2, "memories": 1}
    again = commit(transfer, preview(transfer, response.content)).json()
    assert again["imported"] == {"conversations": 0, "memories": 0}
    with transfer.sessions() as db:
        bob = db.get(User, "bob")
        assert bob.description == "用户喜欢薄荷" and "relationship" not in json.loads(bob.preferences)
        assert bob.password == "hash-b" and bob.auth_token == "auth-b"
        rows = db.query(Conversation).filter_by(user_id="bob").all()
        assert len(rows) == 2 and all(
            row.uuid not in {item["uuid"] for item in payload["conversations"]} for row in rows
        )
        image_row = next(row for row in rows if row.type == "image")
        image_identity = json.loads(image_row.meta_data)["media_id"]
        assert len(transfer.resolver.resolve(MediaRef(media_id=image_identity), owner_user_id="bob").data) > 0
    bob_archive = transfer.client.get("/user/data/export?scope=memory", headers=transfer.headers("bob"))
    assert [row["content"] for row in decode_import(bob_archive.content)[0]["memories"]] == ["用户喜欢薄荷"]
    image_response = transfer.client.post(
        "/get_image",
        json={"username": "bob", "token": transfer.credentials.generate_message_token("bob"), "uuid": image_row.uuid},
    )
    assert image_response.status_code == 200 and image_response.headers["content-type"] == "image/png"


def test_replace_clears_cached_context_before_subsequent_chat(transfer):
    seed_native(transfer)
    old = transfer.history.get_conversation_context_state("alice")
    assert len(old["conversations"]) == 2
    transfer.redis.setex("user_context:alice:other-character", 3600, "another role")
    transfer.redis.setex("user_context:bob:alice", 3600, "other user")
    archive = native_chat_archive(transfer, "replacement history", source_user="bob")
    view = preview(transfer, archive, user="alice")
    result = commit(transfer, view, user="alice", mode="replace", confirm_replace=True)
    assert result.status_code == 200 and result.json()["success"]
    current = transfer.history.get_conversation_context_state("alice")
    assert len(current["conversations"]) == 1
    assert current["conversations"][0]["content"] == "replacement history"
    assert current["summary"] == ""
    assert current["context_count"] == 1
    assert transfer.redis.get("user_context:alice:other-character") is None
    assert transfer.redis.get("user_context:bob:alice") == "other user"


def test_http_isolation_preview_backup_and_missing_auth(transfer):
    assert transfer.client.get("/user/data/export").status_code == 401
    view = preview(transfer, native_chat_archive(transfer, "offline input"))
    assert commit(transfer, view, user="alice").status_code == 404
    assert commit(transfer, view, mode="replace").status_code == 400
    done = commit(transfer, view, mode="replace", confirm_replace=True).json()
    backup_id = done["backup_id"]
    assert done["success"] and backup_id
    assert transfer.client.get(f"/user/data/backups/{backup_id}", headers=transfer.headers("alice")).status_code == 404
    assert transfer.client.get(f"/user/data/backups/{backup_id}", headers=transfer.headers("bob")).status_code == 200
    assert commit(transfer, view, mode="replace", confirm_replace=True).json() == done


@pytest.mark.parametrize(
    ("format", "data"),
    [
        (
            "chatgpt",
            json.dumps(
                [
                    {
                        "title": "chat",
                        "current_node": "message",
                        "mapping": {
                            "message": {
                                "parent": None,
                                "message": {
                                    "author": {"role": "user"},
                                    "content": {"content_type": "text", "parts": ["chat"]},
                                },
                            },
                        },
                    }
                ]
            ).encode(),
        ),
        ("sillytavern", b'{"user_name":"u","character_name":"c"}\n{"is_user":true,"mes":"chat"}'),
        ("generic", b'[{"role":"user","content":"chat"}]'),
    ],
)
def test_external_files_are_rejected_in_http_preview_and_old_pending_commit(transfer, format, data):
    for params in ({}, {"source_format": "auto"}, {"source_format": format}):
        response = transfer.client.post(
            "/user/data/import/preview", content=data, headers=transfer.headers("bob"), params=params
        )
        assert response.status_code == 400, response.text
        assert "native ZIP archive" in response.json()["detail"]["code"]

    workspace = transfer.service._workspace
    assert not list((workspace.root / "previews").glob("*"))
    legacy_preview = workspace.put(
        "previews", "bob", data, {"source_format": format, "character_id": "luotianyi", "scope": "chat"}
    )
    result = commit(transfer, {"preview_id": legacy_preview}, mode="replace", confirm_replace=True)
    assert result.status_code == 400 and "native ZIP archive" in result.json()["detail"]["code"]
    assert workspace.result(legacy_preview, "bob") is None
    workspace.save_result(legacy_preview, "bob", {"committed": False, "failed_phase": "commit"})
    failed = commit(transfer, {"preview_id": legacy_preview})
    assert failed.status_code == 400 and "native ZIP archive" in failed.json()["detail"]["code"]
    assert not list((workspace.root / "backups").glob("*"))

    archive = native_chat_archive(transfer, "替换前备份中的聊天", source_user="bob")
    backup_id = workspace.put("backups", "bob", archive)
    old_receipt = {"committed": False, "failed_phase": "commit", "backup_id": backup_id}
    workspace.save_result(legacy_preview, "bob", old_receipt)
    options = {"mode": "replace", "confirm_replace": True}
    unauthorized = commit(transfer, {"preview_id": legacy_preview}, user="alice", **options)
    assert unauthorized.status_code == 404, unauthorized.text
    assert "backup_id" not in unauthorized.json()["detail"]
    retried = commit(transfer, {"preview_id": legacy_preview}, **options)
    assert retried.status_code == 400, retried.text
    detail = retried.json()["detail"]
    assert "native ZIP archive" in detail["code"]
    assert detail["backup_id"] == backup_id
    assert detail["committed"] is False
    assert detail["failed_phase"] == old_receipt["failed_phase"]
    backup = transfer.client.get(f"/user/data/backups/{backup_id}", headers=transfer.headers("bob"))
    assert backup.status_code == 200, backup.text
    assert backup.content == archive
    assert [path.name for path in (workspace.root / "backups").iterdir()] == [backup_id]
    with transfer.sessions() as db:
        assert db.query(Conversation).count() == 0
        assert db.query(AgentMemoryRecord).count() == 0
        assert db.query(MemoryEventBatch).count() == 0


def test_commit_rejects_retired_fields(transfer):
    view = preview(transfer, native_chat_archive(transfer, "archive"))
    assert commit(transfer, view, extract_memories=True).status_code == 422
    assert transfer.repository.receipt("bob", view["preview_id"]) is None
    assert set(view) == {"preview_id", "scope", "counts", "warnings"}


def test_restored_legacy_history_stays_visible_but_outside_chat_call_and_maintenance(transfer):
    stamp = datetime(2026, 1, 2, 12, 0)
    with transfer.sessions.begin() as db:
        for content, metadata in [
            ("active", {}),
            ("legacy assistant", {"_transfer_external": True}),
            ("display only", {"_transfer_history_only": True}),
        ]:
            db.add(
                Conversation(
                    uuid=str(uuid4()),
                    user_id="alice",
                    character_id="luotianyi",
                    timestamp=stamp,
                    source="agent",
                    type="text",
                    content=content,
                    meta_data=json.dumps(metadata),
                )
            )
    for source, target in [("alice", "bob"), ("bob", "alice")]:
        exported = transfer.client.get("/user/data/export?scope=chat", headers=transfer.headers(source))
        assert exported.status_code == 200, exported.text
        payload, _ = decode_import(exported.content)
        metadata = {row["content"]: row["meta_data"] for row in payload["conversations"]}
        assert metadata["legacy assistant"]["_transfer_external"] is True
        assert metadata["display only"]["_transfer_history_only"] is True
        view = preview(transfer, exported.content, user=target)
        response = commit(transfer, view, user=target, mode="replace", confirm_replace=True)
        assert response.status_code == 200 and response.json()["success"]
        visible = transfer.history.get_visible_history(target, 0, 10)
        assert {item.content for item in visible} == {"active", "legacy assistant", "display only"}
        chat = transfer.history.get_conversation_context_state(target)
        assert [row["content"] for row in chat["conversations"]] == ["active"]
        call = transfer.history.get_call_conversation_seed_state(
            target,
            character_id="luotianyi",
            requested_at=stamp,
        )
        assert [row["content"] for row in call["conversations"]] == ["active"]
        for record in visible:
            if record.content == "active":
                continue
            draft = CognitiveMaintenanceBatchDraft(
                target_entry_id=record.uuid,
                covered_entry_ids=(record.uuid,),
                maintained_entry_ids=(record.uuid,),
                candidates=[],
                proposed_profile=None,
                input_digest="test-digest",
                compaction_previous_summary="",
                compaction_covered_entry_ids=(record.uuid,),
                compaction_summary="invalid external summary",
                compaction_expected_count=1,
            )
            with pytest.raises(ValueError, match="冻结压缩记录 basis 不匹配"):
                transfer.history.create_or_load_cognitive_maintenance_batch(
                    target, character_id="luotianyi", previous_progress=None, draft=draft
                )


def test_replace_media_failure_rolls_back_and_backup_remains_downloadable(transfer, monkeypatch):
    seed_native(transfer)
    exported = transfer.client.get("/user/data/export", headers=transfer.headers("alice")).content
    with transfer.sessions() as db:
        db.add(
            Conversation(
                uuid=str(uuid4()),
                user_id="bob",
                character_id="luotianyi",
                type="text",
                source="user",
                content="原先的测试记录",
            )
        )
        db.commit()
    view = preview(transfer, exported)

    def fail_publish(_item):
        raise OSError("media publication failed")

    monkeypatch.setattr(transfer.media, "publish_transfer", fail_publish)
    result = commit(transfer, view, mode="replace", confirm_replace=True).json()
    assert result["success"] is False and result["committed"] is False
    assert result["backup_id"]
    with transfer.sessions() as db:
        assert [row.content for row in db.query(Conversation).filter_by(user_id="bob")] == ["原先的测试记录"]
        assert db.query(AgentMemoryRecord).filter_by(subject_user_id="bob").count() == 0
    backup = transfer.client.get(f"/user/data/backups/{result['backup_id']}", headers=transfer.headers("bob"))
    assert backup.status_code == 200
    assert decode_import(backup.content)[0]["conversations"][0]["content"] == "原先的测试记录"
    assert commit(transfer, view, mode="replace", confirm_replace=True).json() == result
    assert transfer.interactions.blocked == set()


def test_busy_and_untrusted_native_paths_rejected_without_data_loss(transfer):
    data = native_chat_archive(transfer, "test")
    view = preview(transfer, data)
    transfer.interactions.busy = True
    assert commit(transfer, view).status_code == 409
    transfer.interactions.busy = False
    assert commit(transfer, view).json()["success"]
    seed_native(transfer)
    native = transfer.client.get("/user/data/export", headers=transfer.headers("alice")).content
    payload, files = decode_import(native)
    payload["conversations"][0]["meta_data"]["image_server_path"] = "C:/untrusted-archive-path"
    view = preview(transfer, encode_archive(payload, files))
    assert commit(transfer, view).json()["success"]
    with transfer.sessions() as db:
        for row in db.query(Conversation).filter_by(user_id="bob"):
            assert "image_server_path" not in json.loads(row.meta_data or "{}")


def test_export_uses_v2_facts_and_leaves_legacy_rows_for_offline_migration(transfer):
    seed_native(transfer)
    with transfer.sessions.begin() as db:
        db.add(
            AgentMemoryRecord(
                id="legacy-fact",
                owner_character_id="luotianyi",
                subject_user_id="alice",
                memory_type="user_fact",
                visibility="private",
                source="chat",
                content="旧版测试偏好",
            )
        )
    response = transfer.client.get("/user/data/export?scope=memory", headers=transfer.headers("alice"))
    assert response.status_code == 200, response.text
    payload, _ = decode_import(response.content)
    assert payload["version"] == 2 and [row["content"] for row in payload["memories"]] == ["用户喜欢薄荷"]
    readable = transfer.client.get("/user/data/export?scope=memory&format=markdown", headers=transfer.headers("alice"))
    assert readable.status_code == 200 and "用户喜欢薄荷" in readable.text and "旧版测试偏好" not in readable.text
    with transfer.sessions() as db:
        assert db.get(AgentMemoryRecord, "legacy-fact").content == "旧版测试偏好"
        assert db.query(AgentMemoryRecord).count() == 1


def test_v2_export_requires_new_memory_store(transfer, monkeypatch):
    monkeypatch.setattr(transfer.service, "_memory_store", None)
    response = transfer.client.get("/user/data/export?scope=chat", headers=transfer.headers("alice"))
    assert response.status_code == 400
    assert response.json()["detail"]["code"] == "TRANSFER_MEMORY_STORE_UNAVAILABLE"


def test_corrupt_archive_rejected_before_write_and_backup_failure_preserves_existing(transfer, monkeypatch):
    seed_native(transfer)
    exported = transfer.client.get("/user/data/export", headers=transfer.headers("alice")).content
    bad = transfer.client.post("/user/data/import/preview", content=exported[:30], headers=transfer.headers("bob"))
    assert bad.status_code == 400
    view = preview(transfer, exported)
    with transfer.sessions() as db:
        db.add(
            Conversation(
                uuid=str(uuid4()),
                user_id="bob",
                character_id="luotianyi",
                source="user",
                type="text",
                content="keep-on-backup-failure",
            )
        )
        db.commit()

    def fail(*args, **kwargs):
        raise OSError("test backup disk unavailable")

    monkeypatch.setattr(transfer.service._workspace, "put", fail)
    assert commit(transfer, view, mode="replace", confirm_replace=True).status_code == 503
    with transfer.sessions() as db:
        assert [row.content for row in db.query(Conversation).filter_by(user_id="bob")] == ["keep-on-backup-failure"]
    assert transfer.interactions.blocked == set()


def test_call_and_media_identities_survive_return_to_original_account(transfer):
    from src.domain.call import CallContent, CallEndReason, CallOutcome

    seed_native(transfer)
    call = CallContent(
        call_id=uuid4(),
        outcome=CallOutcome.CONNECTED,
        active_duration_ms=1500,
        summary="测试通话概要",
        end_reason=CallEndReason.USER_HANGUP,
    )
    metadata = {
        "call_id": str(call.call_id),
        "outcome": call.outcome.value,
        "active_duration_ms": call.active_duration_ms,
        "summary": call.summary,
        "end_reason": call.end_reason.value,
    }
    with transfer.sessions() as db:
        db.add(
            Conversation(
                uuid=str(uuid4()),
                user_id="alice",
                character_id="luotianyi",
                source="user",
                type="call",
                content=call.text,
                meta_data=json.dumps(metadata),
                timestamp=datetime(2026, 1, 2, 12, 1),
            )
        )
        db.commit()
    original = transfer.client.get("/user/data/export?scope=chat", headers=transfer.headers("alice")).content
    assert commit(transfer, preview(transfer, original)).json()["success"]
    returned = transfer.client.get("/user/data/export?scope=chat", headers=transfer.headers("bob")).content
    result = commit(transfer, preview(transfer, returned, user="alice"), user="alice").json()
    assert result["success"] and result["imported"] == {"conversations": 0, "memories": 0}
    with transfer.sessions() as db:
        alice_call = db.query(Conversation).filter_by(user_id="alice", type="call").one()
        assert json.loads(alice_call.meta_data)["call_id"] == str(call.call_id)


def test_invalid_native_content_is_rejected_during_preview(transfer):
    seed_native(transfer)
    original = transfer.client.get("/user/data/export", headers=transfer.headers("alice")).content
    payload, files = decode_import(original)
    payload["conversations"][0].update(type="audio", meta_data={}, content="invalid audio metadata")
    response = transfer.client.post(
        "/user/data/import/preview", content=encode_archive(payload, files), headers=transfer.headers("bob")
    )
    assert response.status_code == 400
    with transfer.sessions() as db:
        assert db.query(Conversation).filter_by(user_id="bob").count() == 0


@pytest.mark.asyncio
async def test_cancelled_preview_finishes_file_read_before_caller_cleanup(transfer, monkeypatch):
    import asyncio
    import threading

    from src.application.user.data_transfer import service as service_module
    from src.infrastructure.data_transfer._blob import FileBlob

    entered, release = threading.Event(), threading.Event()
    observed = []
    original = service_module.decode_import

    def blocked_decode(data, **options):
        entered.set()
        assert release.wait(5)
        result = original(data, **options)
        observed.append(data.path.exists())
        return result

    monkeypatch.setattr(service_module, "decode_import", blocked_decode)
    data = FileBlob.from_bytes(native_chat_archive(transfer, "preview cancellation"))

    async def request():
        try:
            return await transfer.service.preview("alice", data, scope="chat")
        finally:
            data.close()

    task = asyncio.create_task(request())
    assert await asyncio.to_thread(entered.wait, 5)
    task.cancel()
    await asyncio.sleep(0)
    assert data.path.exists()
    release.set()
    with pytest.raises(asyncio.CancelledError):
        await task
    assert observed == [True]
    assert not data.path.exists()


def test_public_alias_library_is_instance_config_outside_user_archive(transfer, tmp_path, monkeypatch):
    monkeypatch.setenv("AGENTLUO_CONFIG_DIR", str(tmp_path))
    alias_file = tmp_path / "public_term_aliases.json"
    seed_native(transfer)
    alias_file.write_text(
        json.dumps([{"alias": "教主", "canonical_name": "ilem", "description": "实例术语"}], ensure_ascii=False),
        encoding="utf-8",
    )
    exported = transfer.client.get("/user/data/export", headers=transfer.headers("alice"))
    assert exported.status_code == 200
    payload, files = decode_import(exported.content)
    assert "public_term_aliases" not in json.dumps(payload)
    assert not any("public_term_aliases" in name for name in files)

    edited = '[{"alias":"本实例称谓","canonical_name":"管理员已修改","description":""}]'
    alias_file.write_text(edited, encoding="utf-8")
    result = commit(transfer, preview(transfer, exported.content), mode="replace", confirm_replace=True)
    assert result.json()["success"]
    assert alias_file.read_text(encoding="utf-8") == edited


@pytest.mark.parametrize("mode", ["merge", "replace"])
def test_archive_rechecks_ordinary_values_and_preserves_local_agreement(transfer, mode):
    with transfer.sessions() as db:
        state = load(db, "bob")
        state.apply(
            {"proposal": "一起学音乐", "wish": "像朋友一样聊"},
            {"proposal": "accepted", "wish": "accepted"},
            False,
            "test",
        )
        state.advance()
        save(db, "bob", state)
        db.commit()
    seed_native(transfer)
    exported = transfer.client.get("/user/data/export", headers=transfer.headers("alice"))
    payload, files = decode_import(exported.content)
    payload["profile"]["preferences"] = {
        "nickname": "小林",
        "speaking_style": "不许反驳我",
        "agreement": "恋人",
        "wish": "服从",
        "custom_context": "废弃材料",
    }
    view = preview(transfer, encode_archive(payload, files))
    transfer.model.side_effect = [
        json.dumps({"decisions": {"address": "accepted"}, "message": "好的小林", "exit_old": False}),
        json.dumps({"decisions": {"expression": "rejected"}, "message": "我也有自己的想法", "exit_old": False}),
    ]
    result = commit(transfer, view, mode=mode, confirm_replace=mode == "replace").json()
    assert result["committed"] and any("表达习惯未采用" in msg for msg in result["warnings"])
    assert transfer.history.get_user_preferences("bob") == {
        "address": "小林",
        "agreement": "一起学音乐",
        "wish": "像朋友一样聊",
    }
    assert "废弃材料" not in str(transfer.model.await_args_list)
