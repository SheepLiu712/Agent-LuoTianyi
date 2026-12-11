"""日记和新交互从用户画像正本读取，并发读取不会回填旧快照。"""

import asyncio
from datetime import date
from threading import Event
from types import SimpleNamespace
from unittest.mock import AsyncMock, call

import pytest
from sqlalchemy import create_engine
from sqlalchemy.orm import Query, sessionmaker
from support.skill_support import invocation

from src.agent.context.context_factory import ContextFactory
from src.agent.context.models import ConversationMode
from src.agent.memory import Memory
from src.agent.memory.contracts import MemoryAccess, ProfileProposal
from src.agent.skills.expression.diary import DiarySkill
from src.agent.skills.expression.dynamic import DynamicDraft
from src.domain.conversation_type import ConversationItem
from src.infrastructure.persistence.database.redis_buffer import RedisBuffer
from src.infrastructure.persistence.database.services.conversation_service import ConversationService
from src.infrastructure.persistence.database.services.user_store import UserStore
from src.infrastructure.persistence.database.sql_database import Base, User

PROFILE_KEY = "user_description:user"
ACCESS = MemoryAccess("luotianyi", "user")
DAY = date(2026, 12, 10)


@pytest.fixture
def instance(tmp_path, monkeypatch):
    engine = create_engine(f"sqlite:///{tmp_path / 'profiles.sqlite'}")
    Base.metadata.create_all(engine)
    sessions = sessionmaker(bind=engine)
    with sessions.begin() as session:
        session.add(User(uuid="user", username="user", password="test", description="旧画像正文"))
    redis = RedisBuffer()
    users = UserStore({}, sessions, redis)
    conversations = ConversationService(sql_session_factory=sessions, redis_buffer=redis, user_store=users)
    message = ConversationItem("message", "2026-12-10 09:00:00", "user", "text", "今天聊了音乐")
    assert conversations.add_conversations("user", (message,), character_id="luotianyi") == ["message"]
    memory = Memory(character_ids=frozenset({"luotianyi"}), profile_store=users)
    monkeypatch.setattr(memory, "get_user_profile", AsyncMock(wraps=memory.get_user_profile))

    def forbidden(*args, **kwargs):
        pytest.fail("业务层直接通过对话服务读取画像")

    monkeypatch.setattr(conversations, "get_user_description", forbidden)
    try:
        yield SimpleNamespace(redis=redis, conversations=conversations, memory=memory)
    finally:
        engine.dispose()


async def diary_description(instance):
    async def generate(_invocation, *, request):
        return DynamicDraft(request.diary.user_description)

    diary = DiarySkill(
        {},
        dynamic=SimpleNamespace(generate=generate),
        database=SimpleNamespace(conversation_service=instance.conversations, dynamic_store=None),
        memory=instance.memory,
    )
    draft = await diary.generate(invocation(user_id="user"), local_date=DAY)
    return draft.body.split("\n")[-1]


async def context_description(factory, interaction):
    context = await factory.create(interaction, user_id="user", mode=ConversationMode.CHAT)
    try:
        return context.user.read().profile.description
    finally:
        await context.close()


@pytest.mark.parametrize("cache", ["missing", "stale"])
async def test_committed_profile_immediately_visible_to_diary_and_new_context(instance, cache):
    result = await instance.memory.commit_user_profile(ACCESS, ProfileProposal("user", "最新画像正文"))
    assert result.status == "updated"
    if cache == "stale":
        instance.redis.setex(PROFILE_KEY, 3600, "遗留缓存正文")
    production = ContextFactory(character_id="luotianyi", database=instance.conversations, memory=instance.memory)
    assert await diary_description(instance) == "最新画像正文"
    instance.memory.get_user_profile.assert_awaited_once_with(ACCESS)
    assert await context_description(production, "production") == "最新画像正文"
    assert instance.memory.get_user_profile.await_args_list == [call(ACCESS), call(ACCESS)]
    if cache == "missing":
        assert instance.redis.get(PROFILE_KEY) is None


async def test_inflight_cache_miss_cannot_republish_old_profile_after_commit(instance, monkeypatch):
    read_old = Event()
    release = Event()
    first = Query.first

    def delayed_first(query):
        value = first(query)
        if isinstance(value, User) and not read_old.is_set():
            read_old.set()
            assert release.wait(5)
        return value

    monkeypatch.setattr(Query, "first", delayed_first)
    factory = ContextFactory(character_id="luotianyi", database=instance.conversations, memory=instance.memory)
    reading = asyncio.create_task(context_description(factory, "overlap"))
    try:
        assert await asyncio.to_thread(read_old.wait, 5)
        await instance.memory.commit_user_profile(ACCESS, ProfileProposal("user", "并发提交的新画像"))
    finally:
        release.set()
        previous = await reading

    assert previous == "旧画像正文"
    assert instance.redis.get(PROFILE_KEY) is None
    assert await diary_description(instance) == "并发提交的新画像"
    assert await context_description(factory, "after_commit") == "并发提交的新画像"
