from __future__ import annotations

import asyncio
from dataclasses import replace
from datetime import datetime, timezone
from types import SimpleNamespace
from uuid import uuid4

import pytest
from fastapi import FastAPI
from fastapi.testclient import TestClient
from sqlalchemy import create_engine
from sqlalchemy.orm import sessionmaker

from src.agent.handlers.chat_memory import ChatMemoryPipeline
from src.agent.memory import Memory
from src.agent.memory.contracts import MemoryAccess, MemoryBudget, MemorySourceRef
from src.agent.skills.memory_retrieval import MemoryRetrievalSkill
from src.agent.skills.memory_write import MemoryWriteSkill
from src.agent_runtime.agent_runtime import AgentRuntime
from src.agent_runtime.chat_memory import open_chat_memory_store
from src.application.user.user_reset import UserResetService
from src.domain.agent import MaintenanceCandidate, MaintenanceMemoryType
from src.domain.call import CallState
from src.infrastructure.persistence.call_maintenance import CallMaintenanceBatch, SqlCallMaintenanceBatchRepository
from src.infrastructure.persistence.call_sessions import CallSessionRecord, SqlCallSessionRepository
from src.infrastructure.persistence.chat_rounds import ChatRoundStore, FormalRoundMessage
from src.infrastructure.persistence.database.redis_buffer import RedisBuffer
from src.infrastructure.persistence.database.services.conversation_service import ConversationService
from src.infrastructure.persistence.database.services.credential_service import CredentialService
from src.infrastructure.persistence.database.services.dynamic_store import DynamicStore
from src.infrastructure.persistence.database.services.user_store import UserStore
from src.infrastructure.persistence.database.sql_database import (
    AgentMemoryRecord,
    Base,
    Conversation,
    DynamicComment,
    DynamicPost,
    MemoryEventBatch,
    MemoryUpdateRecord,
    User,
)
from src.infrastructure.persistence.database.sql_database import (
    CallMaintenanceBatch as CallMaintenanceBatchRow,
)
from src.infrastructure.persistence.database.sql_database import (
    CallSession as CallSessionRow,
)
from src.infrastructure.persistence.user_data_transfer import PendingRestore, UserDataRepository
from src.server_runtime import CallCapabilityStatus
from src.web.http import routes
from src.web.http.user_interface import UserInterface
from tests.integration.persistence.test_memory_v1_write import Embeddings, dynamic_input, round_input, song_input


class _Fence:
    def __init__(self):
        self.blocked = set()
        self.busy = False

    async def begin_user_data_reset(self, user_id):
        if self.busy:
            raise RuntimeError("USER_INTERACTION_BUSY")
        self.blocked.add(user_id)
        return object()

    async def end_user_data_reset(self, user_id, token):
        self.blocked.discard(user_id)


class _Media:
    def delete_owned_by(self, *, owner_user_id):
        return SimpleNamespace(deleted_count=1, failures=())


def _fixture(tmp_path):
    engine = create_engine(f"sqlite:///{tmp_path / 'reset.sqlite'}", connect_args={"check_same_thread": False})
    Base.metadata.create_all(engine)
    sessions = sessionmaker(bind=engine)
    redis = RedisBuffer()
    users = UserStore({}, sessions, redis)
    conversations = ConversationService(sql_session_factory=sessions, redis_buffer=redis, user_store=users)
    memories = open_chat_memory_store(
        {"index_directory": str(tmp_path / "memory"), "index": {"dimensions": 2, "vector_collection": "test-reset"}},
        Embeddings(),
        create=True,
    )
    memory = Memory(store=memories, character_ids=frozenset({"luotianyi"}))

    async def seed_memory():
        for user_id in ("owner", "other"):
            value = round_input()
            materials = tuple(
                replace(
                    row,
                    source_ref=MemorySourceRef("chat_message", user_id + row.source_ref.record_id),
                    speaker_id=user_id if row.speaker == "user" else row.speaker_id,
                )
                for row in value.materials
            )
            await memory.write(
                MemoryAccess("luotianyi", user_id),
                replace(
                    value,
                    source_ref=MemorySourceRef("chat_round", user_id),
                    subject_user_id=user_id,
                    materials=materials,
                ),
            )

        await memory.write(
            MemoryAccess("luotianyi", None), dynamic_input("public-post", "公开原帖", speaker="character")
        )
        for user_id in ("owner", "other"):
            await memory.write(
                MemoryAccess("luotianyi", user_id),
                dynamic_input(user_id + "-reply", "私有动态回复", post="public-post", user=user_id),
            )

    asyncio.run(seed_memory())
    calls = SqlCallSessionRepository(sessions)
    batches = SqlCallMaintenanceBatchRepository(sessions)
    now = datetime.now(timezone.utc)
    with sessions() as session:
        session.add_all(
            [
                User(uuid="owner", username="owner", password="hash", description="private profile"),
                User(uuid="other", username="other", password="hash", description="other profile"),
                Conversation(
                    uuid="owner-conv",
                    user_id="owner",
                    character_id="luotianyi",
                    source="user",
                    type="text",
                    content="private",
                ),
                Conversation(
                    uuid="other-conv",
                    user_id="other",
                    character_id="luotianyi",
                    source="user",
                    type="text",
                    content="other",
                ),
            ]
        )
        session.commit()
    for user_id in ("owner", "other"):
        record = CallSessionRecord(
            call_id=uuid4(),
            client_request_id=str(uuid4()),
            user_id=user_id,
            character_id="luotianyi",
            state=CallState.PREPARING,
            requested_at=now,
            created_at=now,
            updated_at=now,
        )
        calls.create_if_absent(record)
        batches.create_or_load(
            CallMaintenanceBatch(
                maintenance_id=str(uuid4()),
                call_id=record.call_id,
                user_id=user_id,
                character_id="luotianyi",
                previous_turn_seq=0,
                target_turn_seq=1,
                settlement_input_digest="a" * 64,
                candidates=(MaintenanceCandidate(MaintenanceMemoryType.INTERACTION_EVENT, "candidate"),),
                proposed_profile="profile",
                status="frozen",
            )
        )
    redis.setex("user_description:owner", 3600, "private profile")
    redis.setex("user_description:other", 3600, "other profile")
    return engine, sessions, redis, users, conversations, memories, calls, batches


def assert_memory_reset(memories):
    assert not asyncio.run(memories.export_personal_archive("owner"))["memories"]
    assert len(asyncio.run(memories.export_personal_archive("other"))["memories"]) == 2
    collection = memories._vector_index.collection
    assert not collection.get(where={"subject_user_id": "owner"}, include=[])["ids"]
    assert len(collection.get(where={"subject_user_id": "other"}, include=[])["ids"]) == 3
    assert collection.count() == 4


def test_reset_rejects_busy_user_then_deletes_owner_graph_and_is_retryable(tmp_path):
    engine, sessions, redis, users, conversations, memories, calls, batches = _fixture(tmp_path)
    fence = _Fence()
    service = UserResetService(
        interactions=fence,
        conversation_service=conversations,
        memory_store=memories,
        user_store=users,
        redis_buffer=redis,
        media_store=_Media(),
        call_sessions=calls,
        call_maintenance_batches=batches,
    )

    with sessions.begin() as db:
        for uid in ("owner", "other"):
            db.add(MemoryEventBatch(identity="old-" + uid, subject_user_id=uid, envelope="{}", candidates="[]"))
            db.add(MemoryUpdateRecord(user_id=uid, update_command="{}"))
            db.add(
                AgentMemoryRecord(
                    owner_character_id="luotianyi",
                    subject_user_id=uid,
                    memory_type="fact",
                    visibility="private",
                    source="chat",
                    content="个人材料",
                )
            )
        db.add(
            MemoryEventBatch(
                identity="data-transfer-commit:pending",
                subject_user_id="owner",
                envelope='{"kind":"data_transfer_commit","preview_id":"pending"}',
                candidates='{"success":false,"committed":true,"scope":"all","failed_phase":"index","backup_id":null}',
            )
        )

    async def scenario():
        fence.busy = True
        with pytest.raises(RuntimeError, match="USER_INTERACTION_BUSY"):
            await service.reset("owner")
        assert "owner" not in fence.blocked
        with sessions() as session:
            assert session.query(Conversation).filter_by(user_id="owner").count() == 1
        fence.busy = False
        with pytest.raises(PendingRestore):
            await service.reset("owner")
        with sessions.begin() as db:
            assert db.query(Conversation).filter_by(user_id="owner").count() == 1
            db.get(MemoryEventBatch, "data-transfer-commit:pending").candidates = '{"success":true,"committed":true}'
        return await service.reset("owner")

    first = asyncio.run(scenario())
    assert first.success
    repository = UserDataRepository(sessions)
    assert repository.snapshot("owner", "memory")["memory_maintenance"] == []
    assert repository.receipt("owner", "pending")["success"]
    assert repository.snapshot("other", "memory")["memory_maintenance"][0]["identity"] == "old-other"
    with sessions() as session:
        assert [row.user_id for row in session.query(MemoryUpdateRecord)] == ["other"]
        assert [row.subject_user_id for row in session.query(AgentMemoryRecord)] == ["other"]
        assert session.query(Conversation).filter_by(user_id="owner").count() == 0
        assert session.query(Conversation).filter_by(user_id="other").count() == 1
        assert session.query(User).filter_by(uuid="owner").one().description == ""
        assert session.query(User).filter_by(uuid="other").one().description == "other profile"
    assert_memory_reset(memories)
    assert calls.delete_by_user("owner") == 0
    assert len(batches.list_for_call(call_id=uuid4(), user_id="owner", character_id="luotianyi")) == 0
    assert redis.get("user_description:owner") is None
    assert redis.get("user_description:other") == "other profile"

    second = asyncio.run(service.reset("owner"))
    assert second.success
    engine.dispose()


def test_reset_reports_partial_failure_and_retry_converges(tmp_path, monkeypatch):
    engine, _, redis, users, conversations, memories, calls, batches = _fixture(tmp_path)
    fence = _Fence()
    delete = memories._vector_index.delete_personal

    def unavailable(*args):
        raise OSError("vector unavailable")

    monkeypatch.setattr(memories._vector_index, "delete_personal", unavailable)
    service = UserResetService(
        interactions=fence,
        conversation_service=conversations,
        memory_store=memories,
        user_store=users,
        redis_buffer=redis,
        media_store=_Media(),
        call_sessions=calls,
        call_maintenance_batches=batches,
    )
    first = asyncio.run(service.reset("owner"))
    assert first.failed_steps == ("canonical_memory",)
    assert asyncio.run(memories.export_personal_archive("owner"))["memories"]
    monkeypatch.setattr(memories._vector_index, "delete_personal", delete)
    second = asyncio.run(service.reset("owner"))
    assert second.success
    assert_memory_reset(memories)
    engine.dispose()


@pytest.mark.asyncio
async def test_reset_prevents_startup_recovery_for_only_the_reset_user(tmp_path):
    engine, sessions, redis, users, conversations, memories, calls, batches = await asyncio.to_thread(
        _fixture, tmp_path
    )
    character_id = "luotianyi"
    rounds = ChatRoundStore(sessions)
    dynamics = DynamicStore(config={}, sql_session_factory=sessions, redis_buffer=redis, user_store=users)
    now = datetime.now(timezone.utc)
    for user_id in ("owner", "other"):
        rounds.open_round(
            round_id=f"{user_id}-pending",
            character_id=character_id,
            user_id=user_id,
            kind="chat_round",
            user_messages=(FormalRoundMessage(f"{user_id}-message", "user", user_id, f"{user_id} 待写轮次", now),),
            occurred_at=now,
        )
        rounds.finalize_and_register_write(round_id=f"{user_id}-pending", status="interrupted")
        with sessions() as session:
            post = DynamicPost(
                id=f"{user_id}-post",
                author_type="agent",
                author_id=character_id,
                owner_user_id=user_id,
                visibility="private",
                content=f"{user_id} 待写动态",
                memory_policy="candidate",
                memory_status="pending",
            )
            session.add(post)
            session.flush()
            session.add(
                DynamicComment(
                    id=f"{user_id}-comment",
                    dynamic_id=post.id,
                    author_type="agent",
                    author_id=character_id,
                    owner_user_id=user_id,
                    content=f"{user_id} 待写评论",
                    memory_policy="candidate",
                    memory_status="pending",
                )
            )
            session.commit()
    service = UserResetService(
        interactions=_Fence(),
        conversation_service=conversations,
        memory_store=memories,
        user_store=users,
        redis_buffer=redis,
        media_store=_Media(),
        call_sessions=calls,
        call_maintenance_batches=batches,
    )
    assert (await service.reset("owner")).success

    memory = Memory(store=memories, character_ids=frozenset({character_id}), dynamic_permissions=dynamics)
    writer = MemoryWriteSkill(memory=memory, dynamic_store=dynamics)
    runtime = SimpleNamespace(
        _chat_memory=ChatMemoryPipeline(
            MemoryRetrievalSkill(memory=memory), writer, ChatRoundStore(sessions), 1, MemoryBudget(1, 100)
        ),
        database_manager=SimpleNamespace(dynamic_store=dynamics),
        character_ids=(character_id,),
        skills=SimpleNamespace(memory_write=writer),
    )
    await AgentRuntime.recover_pending_memory_writes(runtime)

    assert not (await memories.export_personal_archive("owner"))["memories"]
    other_archive = await memories.export_personal_archive("other")
    assert {"other 待写轮次", "other 待写动态", "other 待写评论"} <= {
        row["content"] for row in other_archive["memories"]
    }
    assert dynamics.read_memory_status("post", "owner-post") == "disabled"
    assert dynamics.read_memory_status("comment", "owner-comment") == "disabled"
    assert dynamics.read_memory_status("post", "other-post") == "written"
    assert dynamics.read_memory_status("comment", "other-comment") == "written"
    engine.dispose()


def test_authenticated_http_reset_preserves_credentials_and_isolates_other_owner(tmp_path, monkeypatch):
    """The public reset endpoint authenticates with the real credential service."""
    engine, sessions, redis, users, conversations, memories, calls, batches = _fixture(tmp_path)
    monkeypatch.setenv("JWT_SECRET", "http-reset-test-secret")
    credentials = CredentialService(
        sql_session_factory=sessions,
        redis_buffer=redis,
        jwt_secret="http-reset-test-secret",
        message_token_ttl_seconds=3600,
    )
    with sessions() as session:
        owner = session.query(User).filter_by(uuid="owner").one()
        owner.auth_token = "owner-session"
        owner_password = owner.password
        other = session.query(User).filter_by(uuid="other").one()
        other.auth_token = "other-session"
        session.commit()
    owner_token = credentials.generate_message_token("owner")
    other_token = credentials.generate_message_token("other")
    assert owner_token is not None
    assert other_token is not None

    fence = _Fence()
    reset_service = UserResetService(
        interactions=fence,
        conversation_service=conversations,
        memory_store=memories,
        user_store=users,
        redis_buffer=redis,
        media_store=_Media(),
        call_sessions=calls,
        call_maintenance_batches=batches,
    )
    database = SimpleNamespace(credential_service=credentials, conversation_service=conversations)

    class _Resolver:
        def ensure_dependencies(self):
            pass

    app = FastAPI()
    app.include_router(routes.router)
    runtime = SimpleNamespace(
        database_manager=database,
        user_reset_service=reset_service,
        user_interface=UserInterface(database, _Resolver()),
        call_capability_status=CallCapabilityStatus(False, False, False, False, False, False, False, ()),
        supports_call_character=lambda _character_id: False,
    )
    app.dependency_overrides[routes.get_runtime] = lambda: runtime
    with TestClient(app) as client:
        assert client.get("/call/capability?character_id=luotianyi").status_code == 401
        capability = client.get(
            "/call/capability?character_id=luotianyi&username=other",
            headers={"Authorization": f"Bearer {owner_token}"},
        )
        assert capability.status_code == 200
        assert capability.json() == {
            "available": False,
            "character_id": "luotianyi",
            "reason": "disabled",
        }
        unauthorized = client.post("/user/data/reset", json={"username": "owner"})
        assert unauthorized.status_code == 401
        mismatched = client.post(
            "/user/data/reset",
            json={"username": "other"},
            headers={"Authorization": f"Bearer {owner_token}"},
        )
        assert mismatched.status_code == 401
        fence.busy = True
        busy = client.post(
            "/user/data/reset",
            json={"username": "owner"},
            headers={"Authorization": f"Bearer {owner_token}"},
        )
        assert busy.status_code == 409
        assert busy.json()["detail"] == {"code": "USER_INTERACTION_BUSY", "retryable": True}
        with sessions() as session:
            assert session.query(Conversation).filter_by(user_id="owner").count() == 1
        fence.busy = False
        response = client.post(
            "/user/data/reset",
            json={"username": "owner"},
            headers={"Authorization": f"Bearer {owner_token}"},
        )
        assert response.status_code == 200
        assert response.json()["ok"] is True
        assert {step["name"] for step in response.json()["steps"]} >= {
            "conversations",
            "canonical_memory",
            "call_sessions",
        }
        repeated = client.post(
            "/user/data/reset",
            json={"username": "owner"},
            headers={"Authorization": f"Bearer {owner_token}"},
        )
        assert repeated.status_code == 200

    with sessions() as session:
        assert session.query(Conversation).filter_by(user_id="owner").count() == 0
        assert session.query(CallSessionRow).filter_by(user_id="owner").count() == 0
        assert session.query(CallMaintenanceBatchRow).filter_by(user_id="owner").count() == 0
        assert session.query(Conversation).filter_by(user_id="other").count() == 1
        assert session.query(CallSessionRow).filter_by(user_id="other").count() == 1
        assert session.query(CallMaintenanceBatchRow).filter_by(user_id="other").count() == 1
        assert session.query(User).filter_by(uuid="owner").one().password == owner_password
        assert session.query(User).filter_by(uuid="owner").one().auth_token == "owner-session"
    assert_memory_reset(memories)
    assert credentials.check_message_token("owner", owner_token) == (True, "owner")
    assert credentials.check_message_token("other", other_token) == (True, "other")
    engine.dispose()
