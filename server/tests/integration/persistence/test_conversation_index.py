"""Conversation index: legacy backfill, monotonic allocation, and v1 reopen."""

import sqlite3

from sqlalchemy import create_engine
from sqlalchemy.orm import sessionmaker

from src.domain import ConversationItem
from src.infrastructure.persistence.database.redis_buffer import RedisBuffer
from src.infrastructure.persistence.database.services.conversation_service import ConversationService
from src.infrastructure.persistence.database.services.user_store import UserStore
from src.infrastructure.persistence.database.sql_database import (
    Base,
    User,
    _migrate_conversation_index_schema,
    init_sql_db,
)


def _service(tmp_path):
    engine = create_engine(f"sqlite:///{tmp_path / 'index.db'}")
    Base.metadata.create_all(engine)
    sessions = sessionmaker(bind=engine)
    with sessions() as session:
        session.add(User(uuid="user", username="user", password="unused"))
        session.commit()
    cache = RedisBuffer()
    service = ConversationService(
        sql_session_factory=sessions,
        redis_buffer=cache,
        user_store=UserStore({}, sessions, cache),
    )
    return service, engine


def _item(entry_id: str, timestamp: str = "2026-10-09 10:00:00") -> ConversationItem:
    return ConversationItem(uuid=entry_id, timestamp=timestamp, source="user", content=entry_id, type="text")


def test_legacy_rows_are_backfilled_in_previous_observable_order(tmp_path):
    database_path = tmp_path / "legacy.db"
    with sqlite3.connect(database_path) as connection:
        connection.executescript("""
            CREATE TABLE conversations (
                uuid VARCHAR PRIMARY KEY,
                user_id VARCHAR NOT NULL,
                character_id VARCHAR NOT NULL DEFAULT 'luotianyi',
                timestamp DATETIME,
                source VARCHAR NOT NULL,
                type VARCHAR NOT NULL,
                content TEXT NOT NULL,
                meta_data TEXT
            );
            INSERT INTO conversations VALUES
                ('b-second', 'user', 'luotianyi', '2026-10-09 10:00:00', 'user', 'text', 'b', '{}'),
                ('a-first', 'user', 'luotianyi', '2026-10-09 10:00:00', 'user', 'text', 'a', '{}'),
                ('other-role', 'user', 'another', '2026-10-09 09:00:00', 'user', 'text', 'o', '{}'),
                ('other-user', 'other', 'luotianyi', '2026-10-09 09:00:00', 'user', 'text', 'v', '{}');
            """)
    engine = create_engine(f"sqlite:///{database_path}")
    try:
        _migrate_conversation_index_schema(engine)
        _migrate_conversation_index_schema(engine)
        with sqlite3.connect(database_path) as connection:
            rows = connection.execute(
                'SELECT uuid, "index" FROM conversations ORDER BY user_id, character_id, "index"'
            ).fetchall()
            assert rows == [
                ("other-user", 1),
                ("other-role", 1),
                ("a-first", 1),
                ("b-second", 2),
            ]
            indexes = {row[1] for row in connection.execute("PRAGMA index_list(conversations)")}
            assert "uq_conversations_user_character_index" in indexes
            # 晚到的 NULL 行接在现有序列之后，不重排已有序号。
            connection.execute("""
                INSERT INTO conversations(uuid, user_id, character_id, timestamp, source, type, content, meta_data)
                VALUES ('c-late', 'user', 'luotianyi', '2026-10-09 09:30:00', 'user', 'text', 'c', '{}')
                """)
        _migrate_conversation_index_schema(engine)
        with sqlite3.connect(database_path) as connection:
            assert connection.execute("SELECT \"index\" FROM conversations WHERE uuid = 'c-late'").fetchone() == (3,)
    finally:
        engine.dispose()


def test_runtime_assigns_monotonic_index_per_user_and_character(tmp_path):
    service, engine = _service(tmp_path)
    try:
        # 缓存规格 A10：较早的展示时间不再改变已接纳顺序。
        assert service.add_conversations(
            "user",
            [
                _item("third", "2026-10-09 10:02:00"),
                _item("first", "2026-10-09 10:02:00"),
                _item("second", "2026-10-09 10:02:00"),
            ],
        ) == ["third", "first", "second"]
        assert [row.uuid for row in service.get_history_from_db("user", 0, 10)] == ["third", "first", "second"]
        service.add_conversations("user", [_item("earlier", "2026-10-09 10:00:00")])
        assert [row.uuid for row in service.get_history_from_db("user", 0, 10)] == [
            "third",
            "first",
            "second",
            "earlier",
        ]
        # 重复 UUID 保留原序号，不消耗新序号。
        service.add_conversations("user", [_item("first", "2026-10-09 10:02:00")])
        service.add_conversations("user", [_item("fourth", "2026-10-09 10:03:00")])
        assert [row.uuid for row in service.get_history_from_db("user", 0, 10)] == [
            "third",
            "first",
            "second",
            "earlier",
            "fourth",
        ]
        assert service.add_conversations("user", [_item("other-role")], character_id="another") == ["other-role"]
        assert [row.uuid for row in service.get_history_from_db("user", 0, 10, character_id="another")] == [
            "other-role"
        ]
    finally:
        engine.dispose()


def test_reopening_a_version_one_database_adds_and_backfills_the_index(tmp_path):
    database_path = tmp_path / "reopen.db"
    init_sql_db(str(tmp_path), database_path.name)
    with sqlite3.connect(database_path) as connection:
        connection.executescript("""
            DROP INDEX uq_conversations_user_character_index;
            ALTER TABLE conversations DROP COLUMN "index";
            INSERT INTO users(uuid, username, password) VALUES ('user', 'user', 'hash');
            INSERT INTO conversations(uuid, user_id, character_id, timestamp, source, type, content)
            VALUES
                ('b', 'user', 'luotianyi', '2026-10-09 10:00:00', 'user', 'text', 'b'),
                ('a', 'user', 'luotianyi', '2026-10-09 10:00:00', 'user', 'text', 'a');
            """)
    init_sql_db(str(tmp_path), database_path.name)
    with sqlite3.connect(database_path) as connection:
        assert {row[1] for row in connection.execute("PRAGMA table_info(conversations)")} >= {"index"}
        assert connection.execute("SELECT \"index\" FROM conversations WHERE uuid = 'a'").fetchone() == (1,)
        assert connection.execute("SELECT \"index\" FROM conversations WHERE uuid = 'b'").fetchone() == (2,)
        assert connection.execute("PRAGMA user_version").fetchone() == (1,)


async def test_slow_images_and_fast_text_keep_sql_and_context_in_order(tmp_path):
    """缓存规格 A06：先接纳图片，再完成理解，正式序号不随处理先后变化。"""
    import asyncio
    from dataclasses import replace
    from datetime import datetime, timedelta, timezone
    from types import SimpleNamespace

    from support.routing_support import request
    from unit.agent.test_chat_preprocessing import image_request

    from src.agent.context import ContextIdentity
    from src.agent.context._storage import _Storage
    from src.agent.handlers.stimulus.chat import ChatPreprocessingHandler

    service, engine = _service(tmp_path)
    storage = _Storage(service, ContextIdentity("luotianyi", "probe", "user"))
    gates = [asyncio.Event(), asyncio.Event()]

    class Conversation:
        async def append(self, entries):
            storage.append(entries)

    class Terms:
        def recognize(self, text):
            return ()

    class Vision:
        async def understand(self, media_ref, *, owner_user_id, call):
            index = int(media_ref.media_id)
            await gates[index].wait()
            return SimpleNamespace(mime_type="image/png"), f"image{index}"

    handler = ChatPreprocessingHandler(Terms(), Vision())
    plans = SimpleNamespace(
        context=SimpleNamespace(
            conversation=Conversation(),
            identity=SimpleNamespace(user_id="user", character_id="luotianyi", interaction_id="i"),
        )
    )
    stamp = datetime(2026, 10, 9, 10, tzinfo=timezone.utc)
    tasks = []
    try:
        for index in range(2):
            incoming = image_request(str(index))
            receipt = service.history.accept(
                "user",
                "luotianyi",
                f"image-{index}",
                ConversationItem("", "2026-10-09 10:00:00", "user", "image", "", {"media_id": str(index)}),
            )
            accepted_stimulus = replace(
                incoming.stimulus,
                user_id="user",
                message_uuid=receipt.message_uuid,
                history_epoch=receipt.history_epoch,
            )
            incoming = replace(
                incoming,
                stimulus=accepted_stimulus,
                interaction=replace(
                    incoming.interaction,
                    pending_stimuli=(accepted_stimulus,),
                    user_id="user",
                    now=stamp + timedelta(seconds=index),
                    interaction_revision=index + 1,
                ),
            )
            tasks.append(asyncio.create_task(handler.handle(incoming, plans)))
        await asyncio.sleep(0)
        text = request()
        receipt = service.history.accept(
            "user", "luotianyi", "text", ConversationItem("", "2026-10-09 10:00:02", "user", "text", "你好")
        )
        accepted_stimulus = replace(
            text.stimulus, message_uuid=receipt.message_uuid, history_epoch=receipt.history_epoch
        )
        text = replace(
            text,
            stimulus=accepted_stimulus,
            interaction=replace(
                text.interaction,
                pending_stimuli=(accepted_stimulus,),
                user_id="user",
                now=stamp + timedelta(seconds=2),
                interaction_revision=3,
            ),
        )
        await handler.handle(text, plans)
        storage.load_conversation()
        for index, task in enumerate(tasks):
            gates[index].set()
            await task
            storage.load_conversation()
        expected = ["[图片理解]: image0", "[图片理解]: image1", "你好"]
        assert [row.content for row in service.get_history_from_db("user", 0, 20)] == expected
        snapshot, count = storage.load_conversation()
        assert [entry.content.text for entry in snapshot.entries] == expected
        assert count == 3
    finally:
        for gate in gates:
            gate.set()
        await asyncio.gather(*tasks, return_exceptions=True)
        engine.dispose()


def test_older_display_times_preserve_committed_order_in_cached_context(tmp_path):
    service, engine = _service(tmp_path)
    try:
        service.add_conversations("user", [_item("last", "2026-10-09 10:03:00")])
        service.get_conversation_context_state("user")
        service.add_conversations(
            "user",
            [
                _item("middle", "2026-10-09 10:02:00"),
                _item("first", "2026-10-09 10:01:00"),
            ],
        )
        state = service.get_conversation_context_state("user")
        assert [row["uuid"] for row in state["conversations"]] == ["last", "middle", "first"]
        assert [row["index"] for row in state["conversations"]] == [1, 2, 3]
    finally:
        engine.dispose()


def test_existing_index_gaps_do_not_move_new_messages_before_history(tmp_path):
    """序号允许缺口；新消息仍应排在已有历史之后，而非按记录数插入。"""
    from sqlalchemy import text

    service, engine = _service(tmp_path)
    try:
        # 模拟升级前已存在的稀疏序号，由迁移保存原顺序和编号。
        with engine.begin() as connection:
            connection.execute(text("""INSERT INTO conversations
                (uuid, user_id, character_id, timestamp, "index", source, type, content)
                VALUES ('first', 'user', 'luotianyi', '2026-10-09 10:01:00', 11, 'user', 'text', 'first'),
                       ('second', 'user', 'luotianyi', '2026-10-09 10:02:00', 12, 'user', 'text', 'second')"""))
            connection.execute(text("UPDATE users SET context_memory_count=2, all_memory_count=2"))
        service._redis.clear_user("user")
        service.get_conversation_context_state("user")
        service.add_conversations("user", [_item("third", "2026-10-09 10:03:00")])
        state = service.get_conversation_context_state("user")
        assert [row["uuid"] for row in state["conversations"]] == ["first", "second", "third"]
        assert [row["index"] for row in state["conversations"]] == [11, 12, 13]
    finally:
        engine.dispose()
