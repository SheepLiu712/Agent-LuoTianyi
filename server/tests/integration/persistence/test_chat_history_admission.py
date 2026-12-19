"""缓存规格：立即可见、持久确认去重、固定顺序与失效版本隔离。"""

from concurrent.futures import ThreadPoolExecutor
from dataclasses import replace

import pytest
from sqlalchemy import create_engine
from sqlalchemy.orm import sessionmaker

from src.domain import ConversationItem
from src.infrastructure.persistence.chat_history import ChatHistoryStore, HistoryEpochMismatch, SubmissionConflict
from src.infrastructure.persistence.database.redis_buffer import RedisBuffer
from src.infrastructure.persistence.database.services.conversation_service import ConversationService
from src.infrastructure.persistence.database.sql_database import Base, User


@pytest.fixture
def history(tmp_path):
    engine = create_engine(f"sqlite:///{tmp_path / 'history.db'}", connect_args={"timeout": 10})
    Base.metadata.create_all(engine)
    sessions = sessionmaker(bind=engine)
    with sessions() as db:
        db.add_all(
            [
                User(uuid="user", username="user", password="unused"),
                User(uuid="other", username="other", password="unused"),
            ]
        )
        db.commit()
    service = ConversationService(sql_session_factory=sessions, redis_buffer=RedisBuffer(), user_store=None)
    yield service, sessions
    engine.dispose()


def message(content="你好", kind="text", metadata=None):
    return ConversationItem("", "2026-11-28 12:00:00", "user", kind, content, metadata)


def test_accepted_media_is_visible_before_understanding_and_keeps_identity(history):
    service, _ = history
    image = service.history.accept("user", "luotianyi", "image", message("", "image", {"media_id": "image"}))
    text = service.history.accept("user", "luotianyi", "text", message())
    assert [row.uuid for row in service.get_visible_history("user", 0, 50)] == [image.message_uuid, text.message_uuid]
    assert service.get_history_from_db("user", 0, 50) == []
    # 模型先处理完文本，再处理图片，认知记录仍沿用接纳序号。
    service.add_conversations("user", [replace(message(), uuid=text.message_uuid)])
    service.add_conversations(
        "user", [replace(message("图片理解", "image", {"media_id": "image"}), uuid=image.message_uuid)]
    )
    visible = service.get_visible_history("user", 0, 50)
    assert [(row.uuid, row.content) for row in visible] == [(image.message_uuid, ""), (text.message_uuid, "你好")]
    context = service.get_conversation_context_state("user")
    assert [(row["uuid"], row["index"]) for row in context["conversations"]] == [
        (image.message_uuid, 1),
        (text.message_uuid, 2),
    ]
    assert context["context_count"] == 2


def test_reopen_and_concurrent_retries_return_one_identity(history):
    service, sessions = history
    with ThreadPoolExecutor(max_workers=4) as workers:
        results = list(
            workers.map(lambda _: ChatHistoryStore(sessions).accept("user", "luotianyi", "retry", message()), range(8))
        )
    assert len({(row.message_uuid, row.index, row.history_epoch) for row in results}) == 1
    assert sum(not row.duplicate for row in results) == 1
    reopened = ChatHistoryStore(sessions).accept("user", "luotianyi", "retry", message())
    assert reopened.duplicate
    assert service.get_visible_history_count("user") == 1
    with pytest.raises(SubmissionConflict):
        service.history.accept("user", "luotianyi", "retry", message("另一段文字"))


def test_export_keeps_accepted_message_before_cognition_finishes(history):
    from src.infrastructure.persistence.user_data_transfer import UserDataRepository

    service, sessions = history
    receipt = service.history.accept("user", "luotianyi", "accepted", message())
    snapshot = UserDataRepository(sessions).snapshot("user", "chat")
    assert [item["uuid"] for item in snapshot["conversations"]] == [receipt.message_uuid]
    assert snapshot["conversations"][0]["meta_data"]["_transfer_history_only"] is True


def test_page_boundaries_include_every_message_without_using_count_as_index(history):
    service, _ = history
    for index in range(5):
        service.history.accept("user", "luotianyi", str(index), message(str(index)))
    epoch = service.history.state("user")["history_epoch"]
    page = service.history.page("user", "luotianyi", epoch, through_index=5, limit=2)
    assert [row["index"] for row in page["items"]] == [4, 5]
    assert page["covered_range"] == {"after_index": 3, "through_index": 5}
    page = service.history.page("user", "luotianyi", epoch, through_index=page["next_boundary"], limit=2)
    assert [row["index"] for row in page["items"]] == [2, 3]
    page = service.history.page("user", "luotianyi", epoch, through_index=page["next_boundary"], limit=2)
    assert [row["index"] for row in page["items"]] == [1]
    assert page["covered_range"] == {"after_index": 0, "through_index": 1}
    assert not page["has_more"]
    with pytest.raises(ValueError):
        service.history.page("user", "luotianyi", epoch, through_index=5, limit=201)


def test_reset_changes_epoch_and_rejects_delayed_ingress_and_understanding(history):
    service, _ = history
    accepted = service.history.accept("user", "luotianyi", "old", message())
    service.reset_user_conversations("user")
    state = service.history.state("user")
    assert state["history_epoch"] != accepted.history_epoch
    assert state["latest_index"] == 0
    with pytest.raises(HistoryEpochMismatch):
        service.history.accept("user", "luotianyi", "old", message(), expected_epoch=accepted.history_epoch)
    with pytest.raises(HistoryEpochMismatch):
        service.history.accept("user", "luotianyi", "old", message())
    with pytest.raises(HistoryEpochMismatch):
        service.add_conversations(
            "user", [replace(message(metadata={"_history_epoch": accepted.history_epoch}), uuid=accepted.message_uuid)]
        )
    assert service.get_visible_history_count("user") == 0


def test_history_and_receipts_are_isolated_by_user_and_character(history):
    service, _ = history
    first = service.history.accept("user", "luotianyi", "same-request", message())
    other = service.history.accept("other", "luotianyi", "same-request", message())
    role = service.history.accept("user", "another", "same-request", message())
    assert len({first.message_uuid, other.message_uuid, role.message_uuid}) == 3
    assert [first.index, other.index, role.index] == [1, 1, 1]
    assert service.history.receipt("other", "luotianyi", first.message_uuid) is None


@pytest.mark.asyncio
async def test_raw_websocket_ack_matches_visible_history_after_adapter_recreation(history):
    import asyncio
    import json

    from integration.websocket.test_adapter_network_boundary import _Manager

    from src.adapter.websocket.chat import WebSocketAdapter

    service, _ = history
    identity = None
    for attempt in range(2):
        adapter = WebSocketAdapter()
        manager = _Manager()
        adapter.initialize(manager, history=service.history)
        connection = await adapter.open(user_id="user", connection_id=object())
        try:
            ready = await adapter.next_output(connection)
            adapter.complete_output(connection, ready.delivery_id)
            await adapter.receive(
                connection,
                json.dumps({"type": "user_text", "client_msg_id": "durable-request", "payload": {"message": "你好"}}),
            )
            while True:
                delivery = await asyncio.wait_for(adapter.next_output(connection), 1)
                event = json.loads(delivery.message)
                adapter.complete_output(connection, delivery.delivery_id)
                if event["type"] == "server_ack":
                    break
            payload = event["payload"]
            assert payload["ok"] is True
            assert payload["index"] == 1
            assert len(manager.stage.stimuli) == (1 if attempt == 0 else 0)
            if identity is not None:
                assert payload["message_uuid"] == identity
                assert payload["duplicate"] is True
            identity = payload["message_uuid"]
            assert [row.uuid for row in service.get_visible_history("user", 0, 50)] == [identity]
        finally:
            await adapter.close()


def test_http_old_and_new_history_share_identity_and_media_probe_does_not_read_body(history, tmp_path, monkeypatch):
    from io import BytesIO
    from pathlib import Path
    from types import SimpleNamespace

    from fastapi import FastAPI
    from fastapi.testclient import TestClient
    from PIL import Image

    from src.infrastructure.media import PermanentMediaStore
    from src.infrastructure.media.media_resolver import FilesystemMediaResolver
    from src.web.http.routes import get_runtime, router
    from src.web.http.user_interface import UserInterface

    service, _ = history
    store = PermanentMediaStore({"root": str(tmp_path / "media")})
    ref = store.mint_ref(user_id="user", client_msg_id="image")
    image = BytesIO()
    Image.new("RGB", (2, 2)).save(image, format="PNG")
    store.persist_image(media_ref=ref, owner_user_id="user", data=image.getvalue())
    admitted = service.history.accept("user", "luotianyi", "image", message("", "image", {"media_id": ref.media_id}))
    credentials = SimpleNamespace(
        authenticate_message_token=lambda token: token if token in {"user", "other"} else None,
        check_message_token=lambda username, token: (username == token == "user", "user"),
    )
    database = SimpleNamespace(conversation_service=service, credential_service=credentials)
    runtime = SimpleNamespace(
        database_manager=database,
        user_interface=UserInterface(database, FilesystemMediaResolver({"root": str(tmp_path / "media")})),
    )
    app = FastAPI()
    app.include_router(router)
    app.dependency_overrides[get_runtime] = lambda: runtime
    with TestClient(app) as client:
        headers = {"Authorization": "Bearer user"}
        old = client.get("/history", params={"username": "user", "count": 500}, headers=headers)
        assert old.status_code == 200
        assert old.json()["history"][0]["uuid"] == admitted.message_uuid
        assert old.json()["history"][0]["content"] == ""
        query = {
            "protocol_version": 2,
            "character_id": "luotianyi",
            "history_epoch": admitted.history_epoch,
            "through_index": 1,
        }
        original = Path.read_bytes

        def prohibit_media_read(path):
            if path.name == "content.bin":
                raise AssertionError("仅查询状态不应读取媒体正文")
            return original(path)

        monkeypatch.setattr(Path, "read_bytes", prohibit_media_read)
        page = client.get("/history", params=query, headers=headers)
        assert page.status_code == 200
        assert page.json()["items"][0]["media"][0]["available"] is True
        assert client.get("/history", params={**query, "count": 5}, headers=headers).status_code == 422
        assert client.get("/history", params={**query, "limit": 201}, headers=headers).status_code == 422
        body = {
            "character_id": "luotianyi",
            "history_epoch": admitted.history_epoch,
            "items": [{"message_uuid": admitted.message_uuid, "purpose": "image"}],
        }
        assert client.post("/media/status", json=body, headers=headers).json()["items"][0]["available"] is True
        monkeypatch.setattr(Path, "read_bytes", original)
        url = f"/media/messages/{admitted.message_uuid}/image"
        media_query = {"character_id": "luotianyi", "history_epoch": admitted.history_epoch}
        download = client.get(url, params=media_query, headers=headers)
        assert download.status_code == 200
        assert download.content == image.getvalue()
        other_epoch = service.history.state("other")["history_epoch"]
        forbidden = client.get(
            url, params={**media_query, "history_epoch": other_epoch}, headers={"Authorization": "Bearer other"}
        )
        assert forbidden.status_code == 404
        service.reset_user_conversations("user")
        assert client.get("/history", params=query, headers=headers).status_code == 409
