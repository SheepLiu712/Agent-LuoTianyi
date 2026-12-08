"""通过实际 SQLite 数据库验证聊天轮次的持久状态和写入恢复。"""

from concurrent.futures import ThreadPoolExecutor
from dataclasses import replace
from datetime import datetime, timedelta, timezone

import pytest
from sqlalchemy import text
from sqlalchemy.exc import IntegrityError

from src.infrastructure.persistence.chat_rounds import FormalRoundMessage, FrozenRoundWrite
from src.infrastructure.persistence.database.database_service import DatabaseManager

WHEN = datetime(2026, 12, 8, 13, 5, 10, 123456, tzinfo=timezone(timedelta(hours=8)))
QUESTION = FormalRoundMessage("u1", "user", "listener", "周五答辩。", WHEN)
FOLLOWUP = replace(QUESTION, message_id="u2", text="帮我检查讲稿。")
REPLY = FormalRoundMessage("c1", "character", "luotianyi", "好。", WHEN + timedelta(seconds=1))
SECOND_REPLY = replace(REPLY, message_id="c2", text="到时候一起检查。")


@pytest.fixture
def make_manager(tmp_path, monkeypatch):
    monkeypatch.setenv("JWT_SECRET", "test-secret")
    engines = []

    def make():
        manager = DatabaseManager({"sql_db_folder": str(tmp_path), "sql_db_file": "chat_rounds.db"})
        with manager.open_sql_session() as db:
            engines.append(db.get_bind())
        return manager

    yield make
    for engine in engines:
        engine.dispose()


@pytest.fixture
def store(make_manager):
    return make_manager().chat_rounds


def open_chat(store, round_id="round", *, messages=(QUESTION,), occurred_at=WHEN, user_id="listener"):
    store.open_round(
        round_id=round_id,
        character_id="luotianyi",
        user_id=user_id,
        kind="chat_round",
        user_messages=messages,
        occurred_at=occurred_at,
    )


def open_proactive(store, round_id="proactive", *, character_id="luotianyi", occurred_at=WHEN):
    store.open_round(
        round_id=round_id,
        character_id=character_id,
        user_id="listener",
        kind="proactive",
        user_messages=(),
        occurred_at=occurred_at,
    )


def test_chat_lifecycle_freezes_both_sides_in_order(store):
    open_chat(store, messages=(QUESTION, FOLLOWUP))
    opened = store.get_round("round")
    assert (opened.status, opened.memory_write_state, opened.materials) == ("open", "none", (QUESTION, FOLLOWUP))
    with pytest.raises(ValueError, match="no registered memory write"):
        store.mark_written(round_id="round")
    store.append_formal_reply(round_id="round", messages=(REPLY,))
    open_chat(store, messages=(QUESTION, FOLLOWUP))
    store.append_formal_reply(round_id="round", messages=(REPLY, SECOND_REPLY, SECOND_REPLY))
    expected = FrozenRoundWrite(
        "round", "luotianyi", "listener", "chat_round", "completed", WHEN, (QUESTION, FOLLOWUP, REPLY, SECOND_REPLY)
    )
    assert store.finalize_and_register_write(round_id="round", status="completed") == expected
    assert store.get_round("round").memory_write_state == "pending"
    with pytest.raises(ValueError, match="finalized"):
        store.append_formal_reply(round_id="round", messages=(SECOND_REPLY,))
    with pytest.raises(ValueError, match="finalized"):
        open_chat(store, messages=(QUESTION, FOLLOWUP))
    store.mark_written(round_id="round")
    store.mark_written(round_id="round")
    assert store.finalize_and_register_write(round_id="round", status="interrupted") == expected
    assert store.get_round("round").memory_write_state == "written"
    assert store.recover_pending_writes(character_id="luotianyi") == ()


@pytest.mark.parametrize("replies", [(), (REPLY, SECOND_REPLY)], ids=["user-only", "two-formal-replies"])
def test_interruption_freezes_only_formal_messages(store, replies):
    open_chat(store, messages=(QUESTION, FOLLOWUP))
    if replies:
        store.append_formal_reply(round_id="round", messages=replies)
    # 生成中的第三句没有被达成正式保存，因此没有登记到轮次。
    write = store.finalize_and_register_write(round_id="round", status="interrupted")
    assert write.status == "interrupted"
    assert write.materials == (QUESTION, FOLLOWUP) + replies
    assert store.get_round("round").memory_write_state == "pending"


@pytest.mark.parametrize("replies", [(), (REPLY,), (REPLY, SECOND_REPLY)], ids=["empty", "single", "multiple"])
@pytest.mark.parametrize("status", ["completed", "interrupted"])
def test_proactive_round_uses_only_its_own_replies(store, replies, status):
    open_chat(store)
    store.finalize_and_register_write(round_id="round", status="completed")
    open_proactive(store)
    if replies:
        store.append_formal_reply(round_id="proactive", messages=replies)
    write = store.finalize_and_register_write(round_id="proactive", status=status)
    if replies:
        assert write == FrozenRoundWrite("proactive", "luotianyi", "listener", "proactive", status, WHEN, replies)
        assert store.get_round("proactive").memory_write_state == "pending"
    else:
        assert write is None
        assert store.get_round("proactive").memory_write_state == "skipped"
        with pytest.raises(ValueError, match="no registered memory write"):
            store.mark_written(round_id="proactive")
    assert store.finalize_and_register_write(round_id="proactive", status=status) == write
    pending = store.recover_pending_writes(character_id="luotianyi")
    assert tuple(item.round_id for item in pending if item.kind == "proactive") == (("proactive",) if replies else ())


def test_conflicting_retries_fail_without_partially_appending_messages(store):
    open_chat(store)
    store.append_formal_reply(round_id="round", messages=(REPLY,))
    with pytest.raises(ValueError, match="conflicting payload"):
        open_chat(store, messages=(FOLLOWUP,))
    with pytest.raises(ValueError, match="Conflicting message"):
        store.append_formal_reply(round_id="round", messages=(SECOND_REPLY, replace(REPLY, text="冲突正文")))
    with pytest.raises(ValueError, match="Expected character messages"):
        store.append_formal_reply(round_id="round", messages=(FOLLOWUP,))
    assert store.get_round("round").materials == (QUESTION, REPLY)


@pytest.mark.parametrize("messages", [(), (REPLY,)])
def test_chat_requires_formal_user_messages(store, messages):
    with pytest.raises(ValueError):
        open_chat(store, messages=messages)
    assert store.get_round("round") is None


def test_proactive_rejects_user_messages(store):
    with pytest.raises(ValueError):
        store.open_round(
            round_id="round",
            character_id="luotianyi",
            user_id="listener",
            kind="proactive",
            user_messages=(QUESTION,),
            occurred_at=WHEN,
        )
    assert store.get_round("round") is None


def test_restart_recovers_open_and_pending_rounds_with_stable_materials(make_manager):
    manager = make_manager()
    initial = manager.chat_rounds
    open_chat(initial, "b")
    initial.append_formal_reply(round_id="b", messages=(REPLY, SECOND_REPLY))
    open_chat(initial, "a", occurred_at=WHEN.astimezone(timezone.utc))
    open_chat(initial, "older", occurred_at=WHEN - timedelta(seconds=1))
    previous = initial.finalize_and_register_write(round_id="older", status="completed")
    open_proactive(initial, "empty")
    open_proactive(initial, "other-character", character_id="other")
    open_chat(initial, "other-user", user_id="other", messages=(replace(QUESTION, speaker_id="other"),))
    with manager.open_sql_session() as db:
        previous_engine = db.get_bind()
    previous_engine.dispose()

    restarted = make_manager()
    with restarted.open_sql_session() as db:
        assert db.get_bind() is not previous_engine
    recovered = restarted.chat_rounds
    expected = (
        previous,
        FrozenRoundWrite("a", "luotianyi", "listener", "chat_round", "interrupted", WHEN, (QUESTION,)),
        FrozenRoundWrite(
            "b", "luotianyi", "listener", "chat_round", "interrupted", WHEN, (QUESTION, REPLY, SECOND_REPLY)
        ),
    )
    assert recovered.recover_pending_writes(character_id="luotianyi", user_id="listener") == expected
    assert recovered.get_round("empty").status == "interrupted"
    assert recovered.get_round("empty").memory_write_state == "skipped"
    assert recovered.get_round("other-user").status == "open"
    assert recovered.get_round("other-character").status == "open"
    assert recovered.recover_pending_writes(character_id="luotianyi", user_id="listener") == expected
    recovered.mark_written(round_id="b")
    reopened = make_manager().chat_rounds
    assert reopened.get_round("b").memory_write_state == "written"
    assert reopened.recover_pending_writes(character_id="luotianyi", user_id="listener") == expected[:2]
    assert {item.round_id for item in reopened.recover_pending_writes(character_id="luotianyi")} == {
        "older",
        "a",
        "other-user",
    }


def test_recovery_rolls_back_all_rounds_when_registration_fails(make_manager):
    manager = make_manager()
    store = manager.chat_rounds
    open_chat(store, "a")
    open_chat(store, "b")
    with manager.open_sql_session() as db, db.begin():
        db.execute(text("""
                CREATE TRIGGER fail_registration BEFORE UPDATE ON chat_rounds
                WHEN NEW.round_id = 'b' AND NEW.memory_write_state = 'pending'
                BEGIN
                    SELECT RAISE(ABORT, 'registration failed');
                END
            """))
    with pytest.raises(IntegrityError, match="registration failed"):
        store.recover_pending_writes(character_id="luotianyi")
    for round_id in ("a", "b"):
        unchanged = store.get_round(round_id)
        assert (unchanged.status, unchanged.memory_write_state, unchanged.materials) == ("open", "none", (QUESTION,))
    with manager.open_sql_session() as db, db.begin():
        db.execute(text("DROP TRIGGER fail_registration"))
    assert tuple(item.round_id for item in store.recover_pending_writes(character_id="luotianyi")) == ("a", "b")


def test_concurrent_append_retries_preserve_each_formal_reply_once(store):
    open_chat(store)
    with ThreadPoolExecutor(max_workers=4) as workers:
        list(workers.map(lambda reply: store.append_formal_reply(round_id="round", messages=(reply,)), [REPLY] * 4))
    frozen = store.finalize_and_register_write(round_id="round", status="completed")
    assert frozen.materials == (QUESTION, REPLY)


def test_startup_adds_round_table_to_existing_database(make_manager):
    manager = make_manager()
    with manager.open_sql_session() as db, db.begin():
        db.execute(text("DROP TABLE chat_rounds"))
    upgraded = make_manager().chat_rounds
    open_proactive(upgraded)
    assert upgraded.get_round("proactive").status == "open"
