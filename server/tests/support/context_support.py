"""交互上下文测试共用的 SQLite fixture 与领域样例。"""

from datetime import datetime, timedelta

import pytest
from sqlalchemy import create_engine
from sqlalchemy.orm import sessionmaker

from src.agent.context import ContextFactory, ConversationEntry, TextContent
from src.agent.memory import Memory
from src.infrastructure.persistence.database.redis_buffer import RedisBuffer
from src.infrastructure.persistence.database.services.conversation_service import ConversationService
from src.infrastructure.persistence.database.services.user_store import UserStore
from src.infrastructure.persistence.database.sql_database import Base, User


@pytest.fixture
def database(tmp_path):
    engine = create_engine(f"sqlite:///{tmp_path / 'context.db'}")
    Base.metadata.create_all(engine)
    sessions = sessionmaker(bind=engine)
    with sessions() as session:
        session.add(User(uuid="u", username="user", password="unused", description="画像"))
        session.commit()
    cache = RedisBuffer()
    store = UserStore({}, sessions, cache)
    service = ConversationService(sql_session_factory=sessions, redis_buffer=cache, user_store=store)
    yield service
    engine.dispose()


def make_context_factory(*, character_id, database):
    store = database.user_store if isinstance(database, ConversationService) else database
    memory = Memory(character_ids=frozenset({character_id}), profile_store=store)
    return ContextFactory(character_id=character_id, database=database, memory=memory)


def factory(database):
    return make_context_factory(character_id="luotianyi", database=database)


def entry(number, content=None):
    return ConversationEntry(
        str(number),
        datetime(2026, 9, 7) + timedelta(seconds=number),
        "user",
        content or TextContent(f"消息{number}", ("关键词",)),
    )
