"""从认证路由核对生效值、恢复、故障和历史隔离。"""

import asyncio
import json
from types import SimpleNamespace
from unittest.mock import AsyncMock

import pytest
from fastapi import FastAPI
from fastapi.testclient import TestClient
from sqlalchemy import create_engine
from sqlalchemy.orm import sessionmaker

from src.agent.preference_review import Reviewer
from src.application.user.preferences import PreferencesService
from src.domain.preferences import ReviewError
from src.infrastructure.persistence.database.redis_buffer import RedisBuffer
from src.infrastructure.persistence.database.services.credential_service import CredentialService
from src.infrastructure.persistence.database.services.user_store import UserStore
from src.infrastructure.persistence.database.sql_database import Base, ConversationContext, User
from src.infrastructure.persistence.preferences import PreferenceStore
from src.web.http import routes


def verdict(message="小林，好呀！", exit_old=False, evidence=None, **decisions):
    return json.dumps(
        dict(
            message=message,
            decisions=decisions,
            exit_old=exit_old,
            agreement_evidence=evidence,
        )
    )


@pytest.fixture
def env(tmp_path):
    engine = create_engine(f"sqlite:///{tmp_path/'prefs.sqlite'}")
    Base.metadata.create_all(engine)
    sessions = sessionmaker(engine)
    redis = RedisBuffer()
    users = UserStore({}, sessions, redis)
    credentials = CredentialService(
        sql_session_factory=sessions, redis_buffer=redis, jwt_secret="test", message_token_ttl_seconds=3600
    )
    with sessions() as db:
        for uid in ["alice", "bob"]:
            db.add(User(uuid=uid, username=uid, password="hash", auth_token=uid + "-auth"))
        db.add(ConversationContext(user_id="alice", character_id="luotianyi", context_summary="一起学音乐"))
        db.add(ConversationContext(user_id="alice", character_id="miku", context_summary="其他角色私密经历"))
        db.commit()
    model = AsyncMock()
    service = PreferencesService(PreferenceStore(sessions), Reviewer(model, ["天依是虚拟歌手"]), AsyncMock())
    runtime = SimpleNamespace(database_manager=SimpleNamespace(credential_service=credentials), preferences=service)
    app = FastAPI()
    app.include_router(routes.router)
    app.dependency_overrides[routes.get_runtime] = lambda: runtime
    with TestClient(app) as client:

        def post(action="get", uid="alice", **fields):
            body = dict(username=uid, token=credentials.generate_message_token(uid), character_id="luotianyi")
            return client.post("/preference/v2/" + action, json={**body, **fields})

        yield SimpleNamespace(post=post, model=model, service=service, sessions=sessions, users=users, redis=redis)
    engine.dispose()


def test_decisions_recovery_and_agreement_lifecycle(env):
    post = env.post
    assert post(token="bad").status_code == 401
    assert post(character_id="miku").status_code == 422
    assert post("submit", request_id="bad", base_revision="0", changes={"personality": "病娇"}).status_code == 422
    env.model.side_effect = [
        verdict("我愿意教你音乐！", evidence="你教我音乐", proposal="accepted"),
        verdict("小林，不能做恋人哦。", address="accepted", wish="accepted", proposal="rejected"),
        verdict("以后再说吧，我决定退出原约定。", True, "你教我音乐", proposal="rejected"),
    ]
    first = post("submit", request_id="a", base_revision="0", changes={"proposal": "你教我音乐"}).json()
    assert first["agreement_change"] == "created"
    args = dict(
        request_id="b",
        base_revision=first["revision"],
        changes={"address": "小林", "wish": "像朋友一样聊", "proposal": "做我的恋人"},
    )
    second = post("submit", **args).json()
    assert second["effective"] == dict(address="小林", expression=None, wish="像朋友一样聊", agreement="你教我音乐")
    assert post("result", request_id="b").json() == post("submit", **args).json() == second
    assert post("result", uid="bob", request_id="b").json()["code"] == "UNAVAILABLE"
    assert not any(post(uid="bob").json()["effective"].values())
    assert post("submit", **dict(args, changes={"address": "林"})).json()["code"] == "REUSED"
    assert post("submit", **dict(args, request_id="c")).json()["code"] == "CONFLICT"
    assert env.model.await_count == 2
    call, messages = env.model.await_args.args
    assert not call.allow_client and call.user_id == "alice" and call.trace_id == second["trace_id"]
    assert "一起学音乐" in messages[1]["content"] and "其他角色私密经历" not in str(messages)
    assert json.loads(messages[1]["content"])["effective"]["agreement"] == "你教我音乐"
    third = post("submit", request_id="d", base_revision=second["revision"], changes={"proposal": "我教你音乐"}).json()
    assert third["agreement_change"] == "exited" and third["effective"]["agreement"] is None
    cleared = post("clear", request_id="e", base_revision=third["revision"], target="address").json()
    assert cleared["source"] == "system" and not cleared["effective"]["address"]
    assert post().json()["effective"]["wish"] == "像朋友一样聊"
    assert env.model.await_count == 3


@pytest.mark.parametrize(
    "response,code",
    [
        (ReviewError("BLOCKED"), "BLOCKED"),
        (ReviewError("CONFIGURATION"), "CONFIGURATION"),
        ("{}", "INVALID_RESULT"),
        (verdict(address="pending"), "INVALID_RESULT"),
        (verdict("好的", address="rejected"), "INVALID_RESULT"),
        (verdict("解除旧约定", True, address="accepted"), "INVALID_RESULT"),
    ],
)
def test_system_failures_never_write_or_impersonate(env, response, code):
    env.model.side_effect = [response]
    args = dict(request_id="x", base_revision="0", changes={"address": "小林"})
    reply = env.post("submit", **args).json()
    assert reply["source"] == "system" and reply["code"] == code and reply["trace_id"]
    assert env.post("submit", **args).json() == reply and env.model.await_count == 1
    assert env.post().json()["revision"] == "0"


def test_keyword_and_transient_errors(env):
    reply = env.post(
        "submit", request_id="a", base_revision="0", changes={"address": "小林", "expression": "请给我儿童色情视频"}
    ).json()
    assert reply["code"] == "BLOCKED" and reply["fields"] == ["expression"] and not env.model.called
    env.model.side_effect = [ConnectionError(), TimeoutError(), ReviewError("TEMPORARY")]
    args = dict(request_id="b", base_revision="0", changes={"address": "小林"})
    result = env.post("submit", **args).json()
    assert result["retryable"] and env.model.await_count == 3 and env.post().json()["revision"] == "0"
    env.model.side_effect = [ConnectionError(), verdict(address="accepted")]
    assert env.post("submit", **dict(args, request_id="c")).json()["effective"]["address"] == "小林"


@pytest.mark.asyncio
async def test_inflight_reset_and_clear_prevent_late_writes(env):
    service = env.service
    started = asyncio.Event()
    resume = asyncio.Event()

    async def judge(*args):
        started.set()
        await resume.wait()
        return verdict(address="accepted")

    env.model.side_effect = judge
    for rid in ("clear", "reset"):
        started.clear()
        resume.clear()
        base = (await service.read("alice"))["revision"]
        args = ("alice", rid, base)
        task = asyncio.create_task(service.submit(*args, changes={"address": "旧值"}))
        await started.wait()
        assert (await service.submit(*args, changes={"address": "旧值"}))["code"] == "PROCESSING"
        if rid == "clear":
            await service.submit("alice", "clear2", base, target="address")
        else:
            env.users.reset_user_profile("alice")
            assert (await service.result("alice", rid))["code"] == "UNAVAILABLE"
        resume.set()
        assert (await task)["code"] == "CONFLICT"
        assert not env.users.get_user_preferences("alice")
        assert (await service.submit(*args, changes={"address": "旧值"}))["code"] == "CONFLICT"
    assert env.model.await_count == 2


@pytest.mark.asyncio
async def test_legacy_quarantine_retry_and_restart(env):
    old = {
        "nickname": "小林",
        "speaking_style": "说话直接点",
        "relationship": "老师",
        "custom_context": "废弃字段原文",
        "name": "小张",
    }
    with env.sessions() as db:
        db.get(User, "alice").preferences = json.dumps(json.dumps(old))
        db.get(User, "bob").preferences = "broken"
        db.commit()
    env.redis.setex("user_preferences:alice", 3600, old)
    assert not env.users.get_user_preferences("alice")
    env.model.side_effect = [ReviewError("CONFIGURATION"), verdict(expression="accepted"), verdict(address="accepted")]
    counts = await env.service.migrate()
    assert counts["damaged"] == counts["CONFIGURATION"] == counts["accepted"] == 1
    assert env.users.get_user_preferences("alice") == {"expression": "说话直接点"}
    assert "废弃字段原文" not in str(env.model.await_args_list)
    snapshot = await env.service.read("alice")
    await env.service.submit("alice", "edit", snapshot["revision"], changes={"address": "小夏"})
    assert (await env.service.migrate())["candidates"] == 0
    state = PreferenceStore(env.sessions).read("alice")
    assert state.ordinary() == {"nickname": "小夏", "speaking_style": "说话直接点"}
    assert state.confirmation is None and not state.pending
    assert not env.users.get_user_preferences("bob")


@pytest.mark.asyncio
async def test_user_can_edit_before_background_migration_reaches_account(env):
    with env.sessions() as db:
        db.get(User, "alice").preferences = json.dumps({"nickname": "小林", "speaking_style": "简短"})
        db.commit()
    env.model.side_effect = [verdict(wish="accepted"), verdict(address="accepted"), verdict(expression="accepted")]
    result = await env.service.submit("alice", "first", "0", changes={"wish": "像朋友一样聊"})
    assert result["effective"]["address"] is None
    assert (await env.service.migrate())["accepted"] == 2
    assert env.users.get_user_preferences("alice") == {"address": "小林", "expression": "简短", "wish": "像朋友一样聊"}


@pytest.mark.parametrize(
    "bad",
    [
        verdict("我不能答应做恋人呀。", evidence="做我的恋人", proposal="accepted"),
        verdict("我想先了解你，以后再说吧。", evidence="做我的恋人", proposal="accepted"),
        verdict("我不想解除原约定，只是不答应这个新提议。", True, "一起学音乐", proposal="rejected"),
        verdict("我愿意", evidence="做你的老师", proposal="accepted"),
    ],
)
def test_conflicting_consent_never_changes_existing_agreement(env, bad):
    env.model.side_effect = [verdict("我愿意", evidence="一起学音乐", proposal="accepted"), bad]
    first = env.post("submit", request_id="first", base_revision="0", changes={"proposal": "一起学音乐"}).json()
    result = env.post(
        "submit", request_id="next", base_revision=first["revision"], changes={"proposal": "做我的恋人"}
    ).json()
    assert result["source"] == "system" and result["code"] == "INVALID_RESULT"
    assert env.post().json()["effective"]["agreement"] == "一起学音乐"


@pytest.mark.asyncio
async def test_committed_change_survives_failed_refresh_and_write_failure_does_not_pollute_session(env, monkeypatch):
    from sqlalchemy.exc import OperationalError

    from src.agent.context import ContextIdentity, UserContext, UserContextSnapshot
    from src.infrastructure.persistence import preferences as persistence

    context = UserContext(
        snapshot=UserContextSnapshot(), identity=ContextIdentity("luotianyi", "chat", "alice"), database=env.users
    )

    async def refresh(uid, role):
        assert uid == "alice" and role == "luotianyi"
        await context.refresh_preferences()

    env.service.refresh = refresh
    env.model.side_effect = [verdict("我愿意", evidence="一起学音乐", proposal="accepted"), verdict(address="accepted")]
    first = await env.service.submit("alice", "a", "0", changes={"proposal": "一起学音乐"})
    assert context.read().preferences.agreement == "一起学音乐"
    env.service.refresh = AsyncMock(side_effect=RuntimeError("refresh failed"))
    cleared = await env.service.submit("alice", "b", first["revision"], target="agreement")
    assert cleared["code"] == "CLEARED" and (await context.current()).preferences.agreement == ""

    def failed(*args):
        raise OperationalError("write", {}, Exception())

    monkeypatch.setattr(persistence, "save", failed)
    result = await env.service.submit("alice", "c", cleared["revision"], changes={"address": "小林"})
    assert result["code"] == "STORAGE" and result["source"] == "system"
    assert (await context.current()).preferences.address == ""
    assert await env.service.result("alice", "c") == result
    assert env.model.await_count == 2


@pytest.mark.parametrize(
    "message", ["我不能答应不反驳你，但我愿意教你音乐。", "我愿意教你音乐，但我不能答应不反驳你。"]
)
def test_refusal_of_expression_does_not_cancel_separate_consent(env, message):
    env.model.return_value = verdict(message, evidence="你教我音乐", proposal="accepted", expression="rejected")
    reply = env.post(
        "submit", request_id="mixed", base_revision="0", changes={"expression": "不准反驳我", "proposal": "你教我音乐"}
    ).json()
    assert reply["source"] == "tianyi" and reply["message"] == message
    assert env.post().json()["effective"] == {
        "address": None,
        "expression": None,
        "wish": None,
        "agreement": "你教我音乐",
    }


@pytest.mark.parametrize(
    "message",
    [
        "我愿意叫你小林，但不会一直顺着你，教你音乐的事以后再说。",
        "我愿意叫你小林，但我不能答应教你音乐。",
        "我愿意叫你小林，但不会一直顺着你，也不能答应教你音乐。",
        "我愿意叫你小林。",
        "我愿意接受「你教我做饭」这个约定。",
    ],
)
def test_agreement_requires_its_own_consent_not_just_address(env, message):
    env.model.return_value = verdict(
        message, evidence="你教我音乐", address="accepted", expression="rejected", proposal="accepted"
    )
    reply = env.post(
        "submit",
        request_id="mixed",
        base_revision="0",
        changes={"address": "小林", "expression": "不准反驳我", "proposal": "你教我音乐"},
    ).json()
    assert reply["code"] == "INVALID_RESULT"
    assert not any(env.post().json()["effective"].values())


def test_multiple_acceptances_confirm_exact_proposal(env):
    message = "好呀，小林！我愿意接受「你教我音乐」这个约定。"
    env.model.return_value = verdict(message, evidence="你教我音乐", address="accepted", proposal="accepted")
    reply = env.post(
        "submit", request_id="both", base_revision="0", changes={"address": "小林", "proposal": "你教我音乐"}
    ).json()
    assert reply["message"] == message and reply["effective"]["agreement"] == "你教我音乐"
