import asyncio
import json
from dataclasses import replace
from datetime import datetime, timedelta, timezone
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import AsyncMock
from zoneinfo import ZoneInfo

import pytest
from support.dynamic_skill import make_dynamic
from support.retrieval import song_material
from support.users import seed_authenticated_user

import src.domain.agent as d
from src.agent.handlers.action.dynamic import PublishDynamicHandler
from src.agent.handlers.stimulus.citywalk import CitywalkObservationHandler
from src.agent.handlers.stimulus.dynamic_observed import DynamicObservedHandler
from src.agent.handlers.stimulus.song_learned import SongLearnedHandler
from src.agent.memory import Memory
from src.agent.memory.contracts import MemoryAccess, MemoryConflictError, MemoryQuery
from src.agent.processing.plan_emitter import ActionPlanDraft, PlanEmitter
from src.agent.skills.contracts import CharacterNarrative
from src.agent.skills.expression._dynamic_operations import DynamicOperations
from src.agent.skills.expression.dynamic import DynamicSkill
from src.agent.skills.expression.song_learning import SongLearningTasks
from src.infrastructure.persistence.database.database_service import DatabaseManager
from src.infrastructure.persistence.database.sql_database import DynamicComment, DynamicPost
from src.world.citywalk.report_generator import CitywalkReportGenerator
from src.world.citywalk.task import CitywalkTask
from src.world.citywalk.types import POI, CitywalkEvent, CitywalkSessionResult, RouteResult
from src.world.dynamic_interaction.task import DynamicInteractionTask
from src.world.learn_sing_songs.task import LearnSingSongsTask
from src.world.world_settlements import WorldSettlementRouter
from tests.integration.agent.test_song_knowledge_acceptance import writer as song_writer
from tests.integration.persistence.test_memory_v1_write import songs_backend  # noqa: F401


class PlanSink:
    """记录交付计划并返回确认回执。"""

    def __init__(self):
        self.plans = []

    async def emit(self, plan):
        self.plans.append(plan)
        return d.PlanReceipt(plan_id=plan.plan_id, status=d.PlanAcceptanceStatus.ACCEPTED)


NARRATIVES = {"luotianyi": CharacterNarrative(name="洛天依", persona="", speaking_style="")}


def _publishing(dynamic_operations):
    return make_dynamic(dynamic_operations, NARRATIVES)


def _emitter(request, sink):
    context = SimpleNamespace(identity=SimpleNamespace(character_id="luotianyi", user_id=None, interaction_id="wi"))
    return PlanEmitter(character_id="luotianyi", request=request, sink=sink, context=context)


class FakeFactSink:
    """记录世界事实并一律受理。"""

    def __init__(self):
        self.facts = []

    async def submit(self, fact):
        self.facts.append(fact)
        return True


@pytest.fixture(scope="function")
def db_manager(tmp_path, monkeypatch):
    monkeypatch.setenv("JWT_SECRET", "test-secret")
    manager = DatabaseManager(
        {
            "sql_db_folder": str(tmp_path / "db"),
            "sql_db_file": "test.db",
        }
    )
    try:
        yield manager
    finally:
        asyncio.run(manager.shutdown())


def citywalk_request(fact):
    return d.HandleStimulusRequest(
        request_id=f"req-{fact.stimulus_id}",
        stimulus=fact,
        interaction=d.WorldInteractionSnapshot(
            interaction_id="wi",
            interaction_revision=1,
            user_id=None,
            pending_stimuli=(fact,),
            now=fact.occurred_at,
            timezone=ZoneInfo("UTC"),
            supported_outputs=frozenset(),
            world_id="default",
            world_revision=fact.world_revision,
            activity_id=None,
            activity_revision=None,
            planning_cycle_id=None,
            schedule_revision=0,
        ),
        cancellation=d.CancellationToken(),
    )


def citywalk_stop(name, activity, when):
    return CitywalkEvent(
        when, POI(name, name, ""), RouteResult(True, 5, 15), {}, "步行", activity, 9, 7, 8, 9, 8, 8, 1, 2
    )


def citywalk_session():
    when = datetime.fromisoformat("2026-07-04T12:00:00+08:00")
    return CitywalkSessionResult(
        "上海",
        "",
        "",
        10,
        6,
        5,
        [citywalk_stop("武康路", "看到了梧桐落叶", when)],
        created_at=when,
        diary_text="今天慢慢走了很多路，也看了不少风景。",
        event_id="walk",
    )


async def citywalk_experience(memory, when):
    found = await memory.search(
        MemoryAccess("luotianyi", None),
        MemoryQuery("", when, "Asia/Shanghai", ("character",), event_id="walk"),
        max_candidates=10,
        association="none",
    )
    return [(item.content_kind, item.materials[0]) for item in found.items]


@pytest.mark.parametrize("publish_fails", (False, True))
def test_citywalk_completion_accepts_experience_before_dynamic(
    db_manager, tmp_path, songs_backend, monkeypatch, publish_fails
):
    """观察事实接纳后生成非空文案，动态发布失败仍可按活动标识读取原始见闻。"""
    user = seed_authenticated_user(db_manager, "cityuser")
    dynamic_operations = DynamicOperations()
    dynamic_operations.wire_dependencies(database_manager=db_manager)
    memory, _, _, _ = songs_backend
    writer = song_writer(memory)
    session = citywalk_session()
    generator = CitywalkReportGenerator(history_file=str(tmp_path / "history.json"))
    report_path = Path(generator.save(session, str(tmp_path)))
    observation = "武康路\n步行\n看到了梧桐落叶"
    dynamic_text = "今天在上海的武康路散步，风很舒服。"

    async def fake_generate_world_dynamic_content(**kwargs):
        materials = await citywalk_experience(memory, session.created_at)
        assert ("observation", observation) in [(kind, item.text) for kind, item in materials]
        return dynamic_text

    dynamic_operations.generate_world_dynamic_content = fake_generate_world_dynamic_content
    publishing = _publishing(dynamic_operations)
    if publish_fails:
        monkeypatch.setattr(db_manager.dynamic_store, "create_dynamic", lambda **kwargs: (False, "failed", None))

    class FakeCitywalkService:
        def run_once(self) -> str:
            return str(report_path)

    class FakeEventStore:
        async def add_event(self, payload):
            return payload

    class FakeFactSink:
        def __init__(self):
            self.facts = []

        async def submit(self, fact):
            self.facts.append(fact)
            return True

    sink = FakeFactSink()

    async def get_world_stage(character_id=None, world_id=None):
        return SimpleNamespace(fact_sink=sink)

    router = WorldSettlementRouter()
    task = CitywalkTask({"daily_run_probability": 1.0}, settlements=router)
    task.server_runtime = SimpleNamespace(
        agent_runtime=SimpleNamespace(default_character_id="luotianyi"),
        get_world_stage=get_world_stage,
    )
    task.database_manager = db_manager
    task.event_store = FakeEventStore()
    task.citywalk_service = FakeCitywalkService()

    result = asyncio.run(task.run_once())
    assert result.ok is True
    assert result.data["observation_submitted"] is True

    fact = sink.facts[0]
    request = citywalk_request(fact)
    plan_sink = PlanSink()
    handler = CitywalkObservationHandler(publishing, writer)
    handling = asyncio.run(handler.handle(request, _emitter(request, plan_sink)))
    assert handling.request_status is d.HandlingRequestStatus.COMPLETED
    plan = plan_sink.plans[0]

    action_result = asyncio.run(
        PublishDynamicHandler("luotianyi", publishing).realize(
            plan.actions[0],
            d.ExecutionContext(
                origin_request_id="request",
                execution_id="e",
                interaction_id="wi",
                current_interaction_revision=1,
                cancellation=d.CancellationToken(),
            ),
            None,
        )
    )
    accepted = asyncio.run(citywalk_experience(memory, fact.occurred_at))
    assert [(kind, item.text) for kind, item in accepted] == [
        ("observation", observation),
        ("summary", session.diary_text),
    ]
    if publish_fails:
        assert action_result.status is d.ActionExecutionStatus.FAILED
        assert action_result.effect_ref is None
        assert db_manager.dynamic_store.list_dynamics_for_user(user["user_uuid"])["items"] == []
        assert "dynamic_id" not in json.loads(report_path.read_text(encoding="utf-8"))
        return
    assert action_result.effect_ref.kind is d.EffectKind.DYNAMIC_POST

    feed = db_manager.dynamic_store.list_dynamics_for_user(user["user_uuid"])
    assert feed["items"][0]["source_type"] == "citywalk"
    assert feed["items"][0]["content"]  # 内容不为空

    router.on_handling_settled(request, handling)
    router.on_execution_finished(
        plan,
        d.ExecutionReport(
            execution_id="e",
            plan_id=plan.plan_id,
            status=d.ExecutionStatus.COMPLETED,
            action_results=(action_result,),
            output_started=False,
            error_code=None,
            retryable=False,
        ),
    )
    report = json.loads(report_path.read_text(encoding="utf-8"))
    assert report["dynamic_id"] == action_result.effect_ref.effect_id
    assert report["dynamic_content"] == "今天在上海的武康路散步，风很舒服。"
    assert report["summary"] == session.diary_text
    assert asyncio.run(task.run_once()).data["observation_submitted"]
    retry = sink.facts[-1]
    assert retry.occurred_at == fact.occurred_at and retry.fact == fact.fact
    retry_request = replace(request, stimulus=retry, interaction=replace(request.interaction, pending_stimuli=(retry,)))
    assert asyncio.run(handler.handle(retry_request, _emitter(retry_request, PlanSink()))).request_status is (
        d.HandlingRequestStatus.COMPLETED
    )
    assert asyncio.run(citywalk_experience(memory, fact.occurred_at)) == accepted


async def test_same_event_reports_reuse_frozen_summary_and_rollback_different_summary(tmp_path, songs_backend):
    memory, _, _, _ = songs_backend

    async def generate(**kwargs):
        return "在上海散步很开心。"

    operations = SimpleNamespace(generate_world_dynamic_content=generate)
    handler = CitywalkObservationHandler(_publishing(operations), song_writer(memory))
    generator = CitywalkReportGenerator(history_file=str(tmp_path / "history.json"))
    first = citywalk_session()
    later = first.created_at + timedelta(hours=1)
    second = replace(first, report_id="second", created_at=later, events=[citywalk_stop("春晓花店", "买了桂花", later)])
    conflicting = replace(
        first,
        report_id="conflict",
        created_at=later,
        diary_text="途中突然下雨。",
        events=[citywalk_stop("新华书店", "买了绘本", later)],
    )

    async def deliver(session):
        path = Path(generator.save(session, str(tmp_path)))
        task = CitywalkTask()
        fact = task._build_observation("luotianyi", path, task._load_citywalk_report(path))
        request = citywalk_request(fact)
        return await handler.handle(request, _emitter(request, PlanSink()))

    await deliver(first)
    await deliver(second)
    accepted = await citywalk_experience(memory, first.created_at)
    summaries = [item for kind, item in accepted if kind == "summary"]
    assert [(item.text, item.occurred_at) for item in summaries] == [(first.diary_text, first.created_at)]
    assert {item.text for kind, item in accepted if kind == "observation"} == {
        "武康路\n步行\n看到了梧桐落叶",
        "春晓花店\n步行\n买了桂花",
    }
    with pytest.raises(MemoryConflictError):
        await deliver(conflicting)
    assert await citywalk_experience(memory, first.created_at) == accepted


def test_learn_song_task_publishes_global_dynamic(db_manager: DatabaseManager, songs_backend, monkeypatch):
    """学会新歌后由 Agent 侧写经验并发布动态，world 只投递学会事实。"""
    user = seed_authenticated_user(db_manager, "songuser")

    dynamic_operations = DynamicOperations()
    dynamic_operations.wire_dependencies(database_manager=db_manager)

    async def fake_generate_world_dynamic_content(**kwargs):
        return "今天学会了《告死鸟》，下次可以唱给你听。"

    dynamic_operations.generate_world_dynamic_content = fake_generate_world_dynamic_content
    publishing = _publishing(dynamic_operations)

    class FakeLearner:
        def check_qq_credential(self):
            return True

        def try_learn_pending(self):
            return SimpleNamespace(learned=["告死鸟", "纸飞机"], abandoned=[], awaiting=[])

    class FakeEventStore:
        async def add_event(self, payload):
            return payload

    class FakeSinging:
        def add_wished_song(self, song_name: str):
            return True

        def reload_songs(self, character_id: str):
            return character_id

        async def tag_song_emotions(self, character_id: str, song_name: str):
            return []

        def can_i_sing_song(self, song_name: str):
            return song_name, ["主歌"]

        def get_full_lyrics(self, song_name: str):
            return "第一句歌词"

        def get_segment_lyrics(self, song_name: str, segment_description: str):
            return "第一句歌词"

    sink = FakeFactSink()

    async def get_world_stage(character_id=None, world_id=None):
        return SimpleNamespace(fact_sink=sink)

    task = LearnSingSongsTask({}, character_id="luotianyi", singing_manager=None)
    task.server_runtime = SimpleNamespace(
        agent_runtime=SimpleNamespace(
            default_character_id="luotianyi",
            skills=SimpleNamespace(singing=SimpleNamespace(backend=FakeSinging())),
        ),
        get_world_stage=get_world_stage,
    )
    task.event_store = FakeEventStore()
    task.auto_song_learner = FakeLearner()

    result = asyncio.run(task.run_once())
    assert result.ok is True
    assert result.data["submitted_count"] == 2
    assert {fact.song_id for fact in sink.facts} == {"告死鸟", "纸飞机"}
    assert len({fact.learning_job_id for fact in sink.facts}) == 1
    memory, _, _, _ = songs_backend
    handler = SongLearnedHandler("luotianyi", song_writer(memory), publishing, song_material(FakeSinging()))
    publish = publishing.publish

    async def publish_one(invocation, *, draft, publication):
        from src.agent.skills.expression.dynamic import DynamicPublicationError

        if publication.source.source_id == "纸飞机":
            raise DynamicPublicationError("动态落库失败")
        return await publish(invocation, draft=draft, publication=publication)

    monkeypatch.setattr(publishing, "publish", publish_one)

    for _ in range(2):
        for fact in sink.facts:
            request = _song_learned_request(fact)
            plan_sink = PlanSink()
            handling = asyncio.run(handler.handle(request, _emitter(request, plan_sink)))
            assert handling.request_status is d.HandlingRequestStatus.COMPLETED
            plan = plan_sink.plans[0]
            action_result = asyncio.run(
                PublishDynamicHandler("luotianyi", publishing).realize(
                    plan.actions[0],
                    d.ExecutionContext(
                        origin_request_id="request",
                        execution_id="e",
                        interaction_id="wi",
                        current_interaction_revision=1,
                        cancellation=d.CancellationToken(),
                    ),
                    None,
                )
            )
            if fact.song_id == "纸飞机":
                assert action_result.status is d.ActionExecutionStatus.FAILED
                assert action_result.error_code is d.ExecutionErrorCode.DEPENDENCY_UNAVAILABLE
            else:
                assert action_result.effect_ref.kind is d.EffectKind.DYNAMIC_POST

    query = MemoryQuery("学会了新歌", sink.facts[0].completed_at, "UTC", ("character",), kinds=("fact",))
    captured = asyncio.run(memory.search(MemoryAccess("luotianyi", None), query, max_candidates=10))
    assert len(captured.items) == 2
    actual = {(item.materials[0].text, item.materials[0].occurred_at) for item in captured.items}
    assert actual == {
        (f"学会了新歌《{fact.song_id}》（学习任务 {fact.learning_job_id}）", fact.completed_at) for fact in sink.facts
    }
    assert not asyncio.run(memory.search(MemoryAccess("other", None), query, max_candidates=10)).items
    feed = db_manager.dynamic_store.list_dynamics_for_user(user["user_uuid"])
    assert feed["items"][0]["source_type"] == "song_learned"
    assert feed["items"][0]["content"]
    assert [item["source_id"] for item in feed["items"]] == ["告死鸟"]


def _song_learned_request(fact: d.SongLearned) -> d.HandleStimulusRequest:
    return d.HandleStimulusRequest(
        request_id="req",
        stimulus=fact,
        interaction=d.WorldInteractionSnapshot(
            interaction_id="wi",
            interaction_revision=1,
            user_id=None,
            pending_stimuli=(fact,),
            now=fact.occurred_at,
            timezone=ZoneInfo("UTC"),
            supported_outputs=frozenset(),
            world_id="default",
            world_revision=1,
            activity_id=None,
            activity_revision=None,
            planning_cycle_id=None,
            schedule_revision=0,
        ),
        cancellation=d.CancellationToken(),
    )


def test_learned_song_dynamic_is_idempotent_by_character_and_song(
    db_manager: DatabaseManager,
):
    user = seed_authenticated_user(db_manager, "songuser2")
    dynamic_operations = DynamicOperations()
    dynamic_operations.wire_dependencies(database_manager=db_manager)
    from support.skill_support import invocation

    from src.agent.skills.expression.dynamic import DynamicDraft, DynamicPublication

    publishing = _publishing(dynamic_operations)
    publication = DynamicPublication(
        d.DynamicSource(source_type="song_learned", source_id="告死鸟"), d.Visibility.GLOBAL, None
    )
    first = asyncio.run(
        publishing.publish(invocation(user_id=None), draft=DynamicDraft("学会了《告死鸟》"), publication=publication)
    )
    second = asyncio.run(
        publishing.publish(invocation(user_id=None), draft=DynamicDraft("相同来源的新草稿"), publication=publication)
    )
    assert first.identifier == second.identifier
    assert first.created is True
    assert second.created is False
    feed = db_manager.dynamic_store.list_dynamics_for_user(user["user_uuid"])
    learned_items = [
        item for item in feed["items"] if item["source_type"] == "song_learned" and item["source_id"] == "告死鸟"
    ]
    assert len(learned_items) == 1


def _build_dynamic_task(
    db_manager: DatabaseManager,
    sink: "FakeFactSink",
    *,
    router: WorldSettlementRouter | None = None,
    config: dict | None = None,
) -> DynamicInteractionTask:
    """构造只依赖 server_runtime/database 的动态互动任务，不提供 CharacterRuntime。"""

    async def get_world_stage(character_id=None, world_id=None):
        return SimpleNamespace(fact_sink=sink)

    task = DynamicInteractionTask(config or {}, settlements=router or WorldSettlementRouter())
    task.initialize(
        SimpleNamespace(
            database_manager=db_manager,
            agent_runtime=SimpleNamespace(default_character_id="luotianyi"),
            get_world_stage=get_world_stage,
        )
    )
    return task


def _dynamic_observation_request(fact: d.DynamicObserved) -> d.HandleStimulusRequest:
    """按事实构造一次处理请求，供结算回调使用。"""
    return d.HandleStimulusRequest(
        request_id="req",
        stimulus=fact,
        interaction=d.WorldInteractionSnapshot(
            interaction_id="wi",
            interaction_revision=1,
            user_id=None,
            pending_stimuli=(fact,),
            now=fact.occurred_at,
            timezone=ZoneInfo("UTC"),
            supported_outputs=frozenset(),
            world_id="default",
            world_revision=fact.revision,
            activity_id=None,
            activity_revision=None,
            planning_cycle_id=None,
            schedule_revision=0,
        ),
        cancellation=d.CancellationToken(),
    )


def _handling_report(
    fact: d.DynamicObserved,
    *,
    status: d.HandlingRequestStatus = d.HandlingRequestStatus.COMPLETED,
    plan_ids: tuple[str, ...] = (),
    error_code: d.HandlingErrorCode | None = None,
) -> d.HandlingReport:
    """构造处理结算：无计划且被消费即「明确忽略」。"""
    consumed = (fact.stimulus_id,) if status is not d.HandlingRequestStatus.FAILED else ()
    return d.HandlingReport(
        request_id="req",
        trigger_stimulus_id=fact.stimulus_id,
        basis_interaction_revision=1,
        request_status=status,
        considered_pending_stimulus_ids=(fact.stimulus_id,),
        consumed_pending_stimulus_ids=consumed,
        retained_pending_stimulus_ids=(() if consumed else (fact.stimulus_id,)),
        emitted_plan_ids=plan_ids,
        error_code=error_code,
        retryable=False,
    )


def _create_user_post(db_manager: DatabaseManager, auth: dict, content: str) -> str:
    ok, _, created = db_manager.dynamic_store.create_dynamic(
        author_type="user",
        author_id=auth["user_uuid"],
        owner_user_id=auth["user_uuid"],
        visibility="private",
        content=content,
        source_type="user_post",
    )
    assert ok is True
    return created["id"]


def test_dynamic_interaction_submits_one_observation_per_pending_target(
    db_manager: DatabaseManager,
):
    """world 只投递结构化事实：同一目标一轮只投递一次，且不依赖 CharacterRuntime。"""
    auth = seed_authenticated_user(db_manager, "replyuser")
    dynamic_id = _create_user_post(db_manager, auth, "今天其实有点紧张，不过也算坚持下来了。")

    sink = FakeFactSink()
    task = _build_dynamic_task(db_manager, sink)

    result = asyncio.run(task.run_once())

    assert result.ok is True
    assert result.data["reply_processed"] == 1
    assert result.data["memory_processed"] == 1
    assert not hasattr(task, "character_runtime")
    assert len(sink.facts) == 1  # 回复与记忆两方面共享同一条事实

    fact = sink.facts[0]
    assert fact.dynamic_id == dynamic_id
    assert fact.target_message_id == dynamic_id
    assert fact.target_kind is d.DynamicTargetKind.POST
    assert fact.user_id == auth["user_uuid"]
    assert fact.messages[0].message_id == dynamic_id
    assert fact.messages[0].parent_message_id is None
    assert fact.messages[0].author_ref.actor_id == auth["user_uuid"]
    assert fact.revision == len(fact.messages)


def test_dynamic_interaction_keeps_pending_until_settlement(db_manager: DatabaseManager):
    """未收到结算时世界侧不猜测状态：目标保持 pending，并计入本轮的未结算数。"""
    auth = seed_authenticated_user(db_manager, "replyuser")
    dynamic_id = _create_user_post(db_manager, auth, "刚刚把这段话写下来了。")

    sink = FakeFactSink()
    task = _build_dynamic_task(db_manager, sink)
    result = asyncio.run(task.run_once())

    assert result.data["reply_pending"] == 1
    assert result.data["memory_pending"] == 1
    feed = db_manager.dynamic_store.list_dynamics_for_user(auth["user_uuid"])
    target = next(item for item in feed["items"] if item["id"] == dynamic_id)
    assert target["reply_status"] == "pending"
    assert target["memory_status"] == "pending"


def test_dynamic_interaction_writes_status_from_settlement_only(db_manager: DatabaseManager):
    """只有实际提交的评论效果才写 replied，单独的处理回执不写记忆状态。"""
    auth = seed_authenticated_user(db_manager, "replyuser")
    dynamic_id = _create_user_post(db_manager, auth, "今天把该做的事都做完了。")

    sink = FakeFactSink()
    router = WorldSettlementRouter()
    task = _build_dynamic_task(db_manager, sink, router=router)
    asyncio.run(task.run_once())
    fact = sink.facts[0]

    request = _dynamic_observation_request(fact)
    plan_sink = PlanSink()
    action = d.ReplyDynamic(
        action_id="a1",
        body="我看到你坚持下来了，辛苦啦。",
        target=d.DynamicReplyTarget(dynamic_id=dynamic_id, parent_comment_id=None),
        owner_user_id=auth["user_uuid"],
    )
    receipt = asyncio.run(
        PlanEmitter(character_id="luotianyi", request=request, sink=plan_sink).emit(
            ActionPlanDraft(source_stimulus_ids=(fact.stimulus_id,), actions=(action,)),
        )
    )
    router.on_handling_settled(request, _handling_report(fact, plan_ids=(receipt.plan_id,)))
    router.on_execution_finished(
        plan_sink.plans[0],
        d.ExecutionReport(
            execution_id="e",
            plan_id=receipt.plan_id,
            status=d.ExecutionStatus.COMPLETED,
            action_results=(
                d.ActionResult(
                    action_id="a1",
                    status=d.ActionExecutionStatus.COMPLETED,
                    error_code=None,
                    irreversible_effect_committed=True,
                    effect_ref=d.EffectRef(kind=d.EffectKind.DYNAMIC_COMMENT, effect_id="comment-1"),
                ),
            ),
            output_started=False,
            error_code=None,
            retryable=False,
        ),
    )

    feed = db_manager.dynamic_store.list_dynamics_for_user(auth["user_uuid"])
    target = next(item for item in feed["items"] if item["id"] == dynamic_id)
    assert target["reply_status"] == "replied"
    assert target["memory_status"] == "pending"


def test_dynamic_interaction_records_explicit_ignore(db_manager: DatabaseManager):
    """明确不回复时由处理结算写 ignored，而不是把「计划被接受」当发布成功。"""
    auth = seed_authenticated_user(db_manager, "replyuser")
    dynamic_id = _create_user_post(db_manager, auth, "今天想在评论区安静一会儿。")

    sink = FakeFactSink()
    router = WorldSettlementRouter()
    task = _build_dynamic_task(db_manager, sink, router=router)
    asyncio.run(task.run_once())
    fact = sink.facts[0]

    router.on_handling_settled(_dynamic_observation_request(fact), _handling_report(fact))

    feed = db_manager.dynamic_store.list_dynamics_for_user(auth["user_uuid"])
    target = next(item for item in feed["items"] if item["id"] == dynamic_id)
    assert target["reply_status"] == "ignored"
    assert target["memory_status"] == "pending"


def test_dynamic_interaction_failure_keeps_memory_pending(db_manager: DatabaseManager):
    """处理失败后业务记录仍可重新投递记忆写入。"""
    auth = seed_authenticated_user(db_manager, "replyuser")
    dynamic_id = _create_user_post(db_manager, auth, "今天有点累。")

    sink = FakeFactSink()
    router = WorldSettlementRouter()
    task = _build_dynamic_task(db_manager, sink, router=router)
    asyncio.run(task.run_once())
    fact = sink.facts[0]

    router.on_handling_settled(
        _dynamic_observation_request(fact),
        _handling_report(
            fact,
            status=d.HandlingRequestStatus.FAILED,
            error_code=d.HandlingErrorCode.DEPENDENCY_UNAVAILABLE,
        ),
    )

    feed = db_manager.dynamic_store.list_dynamics_for_user(auth["user_uuid"])
    target = next(item for item in feed["items"] if item["id"] == dynamic_id)
    assert target["reply_status"] == "failed"
    assert target["memory_status"] == "pending"


def test_dynamic_interaction_dispatches_memory_only_target(db_manager: DatabaseManager):
    """已回复的目标只投递记忆。处理回执不能替代真实记忆写入。"""
    auth = seed_authenticated_user(db_manager, "memoryuser")
    dynamic_id = _create_user_post(db_manager, auth, "我最近开始重新练吉他了。")
    assert (
        db_manager.dynamic_store.update_dynamic_post_reply_state(
            dynamic_id,
            status="replied",
            error=None,
        )
        is True
    )

    sink = FakeFactSink()
    router = WorldSettlementRouter()
    task = _build_dynamic_task(db_manager, sink, router=router)

    result = asyncio.run(task.run_once())

    assert result.data["reply_processed"] == 0
    assert result.data["memory_processed"] == 1
    assert len(sink.facts) == 1

    assert sink.facts[0].remember_target
    assert not sink.facts[0].consider_reply
    router.on_handling_settled(_dynamic_observation_request(sink.facts[0]), _handling_report(sink.facts[0]))

    feed = db_manager.dynamic_store.list_dynamics_for_user(auth["user_uuid"])
    target = next(item for item in feed["items"] if item["id"] == dynamic_id)
    assert target["reply_status"] == "replied"
    assert target["memory_status"] == "pending"


def test_dynamic_interaction_limits_targets_per_pass(db_manager: DatabaseManager):
    """批量上限仍然由 world 决定：正文与评论各自按配置取件。"""
    auth = seed_authenticated_user(db_manager, "limituser")
    for index in range(3):
        _create_user_post(db_manager, auth, f"第 {index} 条动态正文。")

    sink = FakeFactSink()
    task = _build_dynamic_task(
        db_manager,
        sink,
        config={"reply_post_limit": 2, "memory_post_limit": 2},
    )
    result = asyncio.run(task.run_once())

    assert result.data["reply_processed"] == 2
    assert result.data["memory_processed"] == 2
    assert len(sink.facts) == 2


def test_memory_only_dynamic_comment_observation_keeps_original_parent_and_thread_user(db_manager):
    owner = seed_authenticated_user(db_manager, "thread-owner")
    listener = seed_authenticated_user(db_manager, "thread-listener")
    store = db_manager.dynamic_store
    ok, _, post = store.create_dynamic(
        author_type="user",
        author_id=owner["user_uuid"],
        owner_user_id=owner["user_uuid"],
        visibility="global",
        content="周末看展",
        memory_status="written",
        reply_status="ignored",
    )
    assert ok
    user_id = listener["user_uuid"]
    ok, _, parent = store.create_dynamic_comment(
        dynamic_id=post["id"],
        author_type="user",
        author_id=user_id,
        owner_user_id=user_id,
        content="原来的评论",
        memory_status="written",
        reply_status="ignored",
    )
    assert ok
    ok, _, comment = store.create_dynamic_comment(
        dynamic_id=post["id"],
        author_type="user",
        author_id=user_id,
        owner_user_id=user_id,
        parent_comment_id=parent["id"],
        content="追问展览安排",
        reply_status="ignored",
    )
    assert ok
    sink = FakeFactSink()
    task = _build_dynamic_task(db_manager, sink)
    asyncio.run(task.run_once())
    (fact,) = sink.facts
    assert fact.user_id == user_id
    assert fact.remember_target and not fact.consider_reply
    assert [(item.message_id, item.parent_message_id) for item in fact.messages] == [
        (post["id"], None),
        (parent["id"], post["id"]),
        (comment["id"], parent["id"]),
    ]
    assert fact.occurred_at == datetime.fromisoformat(comment["cursor"].split("|", 1)[0]).astimezone(timezone.utc)
    with db_manager.open_sql_session() as db:
        db.get(DynamicComment, parent["id"]).status = "deleted"
        db.commit()
    asyncio.run(task.run_once())
    assert len(sink.facts) == 1
    assert store.read_memory_status("comment", comment["id"]) == "pending"


@pytest.mark.parametrize("change", ["deleted", "other_user", "other_character"])
def test_dynamic_reply_uses_current_thread_even_after_enqueue(db_manager, change):
    user = seed_authenticated_user(db_manager, "queued-owner")["user_uuid"]
    other = seed_authenticated_user(db_manager, "revoked-owner")["user_uuid"]
    store = db_manager.dynamic_store
    ok, _, post = store.create_dynamic(
        author_type="agent",
        author_id="other" if change == "other_character" else "luotianyi",
        content="撤权后不可送入模型的正文",
        visibility="global",
        memory_status="written",
    )
    assert ok
    ok, _, comment = store.create_dynamic_comment(
        dynamic_id=post["id"],
        owner_user_id=user,
        author_type="user",
        author_id=user,
        content="撤权后不可送入模型的评论",
        memory_status="written",
    )
    assert ok
    sink = FakeFactSink()
    task = _build_dynamic_task(db_manager, sink)
    asyncio.run(task.run_once())
    (fact,) = sink.facts
    assert fact.consider_reply and not fact.remember_target

    with db_manager.open_sql_session() as db:
        saved = db.get(DynamicPost, post["id"])
        if change == "deleted":
            saved.status = "deleted"
        else:
            saved.visibility = "private"
            saved.owner_user_id = other if change == "other_user" else user
        db.get(DynamicComment, comment["id"]).memory_status = "pending"
        db.commit()
    later = asyncio.run(task.run_once())
    assert later.data["reply_processed"] == later.data["memory_processed"] == 0
    assert len(sink.facts) == 1

    memory = Memory(character_ids=frozenset({"luotianyi"}), profile_store=db_manager.user_store)
    skill = DynamicSkill({}, llm_service=None, database=db_manager, narratives={}, memory=memory)
    skill.generate_reply = AsyncMock()
    handler = DynamicObservedHandler("luotianyi", skill, None)
    request = _dynamic_observation_request(fact)
    plans = PlanSink()
    context = SimpleNamespace(identity=SimpleNamespace(character_id="luotianyi", user_id=None, interaction_id="wi"))
    outcome = asyncio.run(handler.handle(request, PlanEmitter("luotianyi", request, plans, context=context)))
    assert outcome.emitted_plan_ids == ()
    skill.generate_reply.assert_not_awaited()
    assert plans.plans == []
