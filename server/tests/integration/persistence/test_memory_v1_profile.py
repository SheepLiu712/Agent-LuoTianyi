"""A24：画像正本、提交语义和上下文加载使用真实 SQLite。"""

import asyncio
import subprocess
import sys
from importlib.util import module_from_spec, spec_from_file_location
from pathlib import Path
from threading import Barrier
from types import SimpleNamespace
from unittest.mock import AsyncMock

import pytest
from sqlalchemy import create_engine
from sqlalchemy.orm import sessionmaker
from sqlalchemy.pool import NullPool

from src.agent.context import ContextFactory, ConversationMode
from src.agent.memory import Memory
from src.agent.memory._profile import UserProfileUpdater
from src.agent.memory.contracts import (
    MemoryAccess,
    ProfileCommitResult,
    ProfileHistory,
    ProfileProposal,
    UserProfileSnapshot,
)
from src.domain.model_call import ModelCall
from src.infrastructure.persistence.database.redis_buffer import RedisBuffer
from src.infrastructure.persistence.database.services.conversation_service import ConversationService
from src.infrastructure.persistence.database.services.user_store import UserStore
from src.infrastructure.persistence.database.sql_database import Base, Conversation, User

OWNER = MemoryAccess("luotianyi", "u")
OTHER_ROLE = MemoryAccess("miku", "u")
CACHE_KEY = "user_description:u"
BATCH_PROFILE_SCRIPT = Path(__file__).resolve().parents[3] / "scripts/database/batch_update_user_profiles.py"


@pytest.fixture
def profiles(tmp_path):
    engine = create_engine(f"sqlite:///{tmp_path / 'profile.sqlite'}", poolclass=NullPool)
    Base.metadata.create_all(engine)
    sessions = sessionmaker(bind=engine)
    with sessions.begin() as db:
        db.add_all(
            (
                User(uuid="u", username="owner", password="unused", description="P1"),
                User(uuid="other", username="other", password="unused"),
            )
        )
    cache = RedisBuffer()
    store = UserStore({}, sessions, cache)
    model = AsyncMock(return_value='{"add":[],"correct":[{"old":"P1","new":"P2","quote":"P1 已改为 P2"}]}')
    llm = type("ProfileModel", (), {"generate_response": model})()
    memory = Memory(
        character_ids=frozenset({"luotianyi", "miku"}),
        profile_store=store,
        profile_updaters={"luotianyi": UserProfileUpdater(llm)},
    )
    yield memory, store, model
    engine.dispose()


@pytest.mark.asyncio
async def test_a24_profile_commit_compares_sqlite_and_context_refresh_is_memory_only(profiles):
    memory, store, model = profiles
    database = ConversationService(
        sql_session_factory=store.sql_session_factory, redis_buffer=store.redis, user_store=store
    )
    factory = ContextFactory(character_id=OWNER.character_id, database=database, memory=memory)
    store.redis.setex(CACHE_KEY, 3600, "Redis 旧值")
    context = await factory.create("before", user_id="u", mode=ConversationMode.CHAT)
    try:
        assert context.user.read().profile.description == "P1"
        await context.user.refresh_profile(UserProfileSnapshot("u", "交互旧值"))
        for value, status in (("P1", "unchanged"), ("P2", "updated"), ("P2", "unchanged"), ("P1", "updated")):
            committed = await memory.commit_user_profile(OWNER, ProfileProposal("u", f" {value} "))
            assert committed == ProfileCommitResult(status, UserProfileSnapshot("u", value))
            assert await memory.get_user_profile(OTHER_ROLE) == committed.profile
        assert context.user.read().profile.description == "交互旧值"
        await context.user.refresh_profile(committed.profile)
        assert context.user.read().profile.description == "P1"
        model.assert_not_awaited()
    finally:
        await context.close()

    store.redis.setex(CACHE_KEY, 3600, "另一个缓存值")
    reopened = await factory.create("after", user_id="u", mode=ConversationMode.CHAT)
    try:
        assert reopened.user.read().profile.description == "P1"
    finally:
        await reopened.close()


@pytest.mark.asyncio
async def test_a24_concurrent_connections_commit_same_proposal_once(profiles):
    _, store, _ = profiles
    admitted = Barrier(2)

    def connected_session():
        db = store.sql_session_factory()
        db.connection()
        admitted.wait(timeout=5)
        return db

    memory = Memory(
        character_ids=frozenset({OWNER.character_id, OTHER_ROLE.character_id}),
        profile_store=UserStore({}, connected_session, store.redis),
    )
    proposal = ProfileProposal("u", "P2")
    results = await asyncio.gather(*(memory.commit_user_profile(access, proposal) for access in (OWNER, OTHER_ROLE)))
    assert sorted(item.status for item in results) == ["unchanged", "updated"]
    assert {item.profile for item in results} == {UserProfileSnapshot("u", "P2")}
    assert store.read_profile_description("u") == "P2"


@pytest.mark.asyncio
async def test_a24_profile_access_and_model_proposal(profiles):
    memory, store, model = profiles
    history = ProfileHistory("先前的对话", ("用户：P1 已改为 P2，近期的对话",))
    with pytest.raises(ValueError):
        await memory.commit_user_profile(OWNER, ProfileProposal("u", " \n "))
    with pytest.raises(ValueError):
        await memory.get_user_profile(MemoryAccess(OWNER.character_id, " "))
    with pytest.raises(PermissionError):
        await memory.get_user_profile(MemoryAccess("unknown", "u"))
    with pytest.raises(PermissionError):
        await memory.commit_user_profile(OWNER, ProfileProposal("other", "越权"))
    with pytest.raises(PermissionError):
        await memory.propose_user_profile(
            OWNER, history, UserProfileSnapshot("other", "越权"), call=ModelCall.server("r", "u")
        )
    model.assert_not_awaited()
    current = await memory.get_user_profile(OWNER)
    assert await memory.propose_user_profile(
        OWNER, history, current, call=ModelCall.server("r", "u")
    ) == ProfileProposal("u", "P2")
    assert "近期的对话" in model.call_args.kwargs["history"]
    assert store.read_profile_description("u") == "P1"
    model.return_value = "无需更新"
    assert await memory.propose_user_profile(OWNER, history, current, call=ModelCall.server("r", "u")) is None


def test_batch_profile_script_help_runs_from_outside_server(tmp_path):
    result = subprocess.run(
        [sys.executable, str(BATCH_PROFILE_SCRIPT), "--help"],
        cwd=tmp_path,
        capture_output=True,
        text=True,
        timeout=20,
    )
    assert result.returncode == 0, result.stderr
    assert "--username" in result.stdout and "--batch-size" in result.stdout
    assert result.stderr == ""


@pytest.mark.asyncio
async def test_batch_profile_script_updates_only_requested_user_and_preserves_empty_proposal(profiles, monkeypatch):
    spec = spec_from_file_location("batch_update_user_profiles", BATCH_PROFILE_SCRIPT)
    script = module_from_spec(spec)
    spec.loader.exec_module(script)
    _, store, model = profiles
    with store.sql_session_factory.begin() as db:
        db.add_all(
            (
                Conversation(uuid="1", user_id="u", source="user", type="text", content="P1 已改为 P2，先前的消息"),
                Conversation(uuid="2", user_id="u", source="user", type="text", content="稍后的消息"),
                Conversation(uuid="3", user_id="other", source="user", type="text", content="另一位用户的消息"),
            )
        )
    model.side_effect = [
        '{"add":[],"correct":[{"old":"P1","new":"P2","quote":"P1 已改为 P2"}]}',
        '{"add":[],"correct":[]}',
    ]
    monkeypatch.setattr(script, "load_config", lambda *args, **kwargs: {})
    monkeypatch.setattr(script, "init_sql_db", lambda *args: store.sql_session_factory)
    monkeypatch.setattr(
        script,
        "LLMService",
        lambda config: SimpleNamespace(register_llm_module=lambda *args: SimpleNamespace(generate_response=model)),
    )

    await script.main(["--username", "owner", "--batch-size", "1"])

    first, second = [call.kwargs for call in model.await_args_list]
    assert first["call"] == second["call"] and first["call"].user_id == "u" and not first["call"].allow_client
    assert "先前的消息" in first["history"] and first["current_profile"] == "P1"
    assert "稍后的消息" in second["history"] and second["current_profile"] == "P2"
    assert store.read_profile_description("u") == "P2"
    assert store.read_profile_description("other") == ""
