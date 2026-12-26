"""Issue #484 聊天范围验收，使用正式对话、轮次、SQLite、Chroma 和 BM25。"""

import asyncio
import json
from dataclasses import replace
from datetime import date, datetime, timedelta, timezone
from types import SimpleNamespace
from unittest.mock import AsyncMock
from uuid import NAMESPACE_URL, uuid4, uuid5
from zoneinfo import ZoneInfo

import pytest
from sqlalchemy import URL, create_engine, delete, update
from support.model_service import make_call_summary
from support.reply_skill import make_reply_skill
from support.routing_support import Sink, request
from support.stage_support import cleanup, stimulus
from support.stage_support import setup as setup_stage

import src.domain.agent as d
from src.agent import Agent
from src.agent.context import (
    ContextFactory,
    ConversationMode,
    SongContent,
    UserContextSnapshot,
)
from src.agent.context.models import ConversationEntry, TextContent
from src.agent.handlers.action.call_memory import LookupCallMemoryHandler
from src.agent.handlers.action.call_settlement import FinalizeCallHandler
from src.agent.handlers.action.dynamic_reply import ReplyDynamicHandler
from src.agent.handlers.action.router import ActionRouter
from src.agent.handlers.chat_memory import ChatMemoryPipeline, PreprocessedMemoryBuffer, build_chat_search_text
from src.agent.handlers.reply_skills import ReplySkills
from src.agent.handlers.stimulus.chat import ChatPreprocessingHandler, ChatReplyHandler
from src.agent.handlers.stimulus.interaction import InteractionEndingHandler
from src.agent.handlers.stimulus.proactive_speech import ProactiveSpeechHandler
from src.agent.handlers.stimulus.router import StimulusRouter
from src.agent.memory import serialize_candidates
from src.agent.memory.contracts import (
    MemoryAccess,
    MemoryBudget,
    MemoryCandidates,
    MemoryConflictError,
    MemoryIndexNotReadyError,
    MemorySelectionContext,
)
from src.agent.processing.plan_emitter import PlanEmitter, _DeliveryCancelled
from src.agent.skills.cognitive import ExplicitMemoryIntentSkill, JargonRecognitionSkill
from src.agent.skills.cognitive.reply import ReplyPromptCapacityError
from src.agent.skills.cognitive.singing_decision import SingingIntentDecision
from src.agent.skills.cognitive_maintenance import CognitiveMaintenanceSkill, MaintenanceRequest
from src.agent.skills.expression.dynamic import DynamicReplyDecision, DynamicSkill
from src.agent.skills.invocation import handling_invocation
from src.agent.skills.memory_retrieval import MemoryRetrievalSkill
from src.agent.skills.memory_write import MemoryWriteSkill
from src.agent_runtime import AgentRuntime
from src.agent_runtime.chat_memory import _reply_counter, build_chat_memory
from src.domain.call import (
    CallEndReason,
    CallFinalSnapshot,
    CallFinalTurn,
    CallOutcome,
    CallReplyStatus,
    CallState,
    CallTerminalFacts,
)
from src.domain.model_call import ModelCall
from src.infrastructure.models.embedding.module import EmbeddingModule
from src.infrastructure.models.llm.prompts import PromptTemplate
from src.infrastructure.models.rerank import RerankHit, RerankModule
from src.infrastructure.persistence.call_sessions import CallSessionRecord
from src.infrastructure.persistence.chat_rounds import ChatRoundStore, FormalRoundMessage
from src.infrastructure.persistence.database.database_service import DatabaseManager
from src.infrastructure.persistence.database.sql_database import (
    AgentMemoryRecord,
    ChatRound,
    Conversation,
    DynamicComment,
    DynamicPost,
    User,
)
from src.infrastructure.persistence.memory.schema import chunks, contents, objects
from src.stage.call._call_history import CallHistory
from src.stage.world_stage import WorldStage
from src.utils.enum_type import ConversationSource
from src.world.dynamic_interaction.task import DynamicInteractionTask
from src.world.world_settlements import WorldSettlementRouter
from tests.integration.agent.test_streaming_reply import generator
from tests.integration.persistence.test_memory_v1_search import fact, query, texts
from tests.integration.persistence.test_memory_v1_write import citywalk_input, records, walk_material
from tests.integration.stage.test_chat_reply_settlement import _Execute, until

CHARACTER = "luotianyi"
USER = "user-1"
ANSWER = "[开心]好\n[开心]到时候一起检查"
SAY = ("好", "到时候一起检查")
QUESTION = ("周五答辩", "帮我检查讲稿")


async def rank(_query, documents):
    return tuple(RerankHit(index, 1 / (index + 1)) for index in range(len(documents)))


class Embeddings:
    model = "test-model"
    failure = None

    async def aembed_documents(self, texts):
        if self.failure is not None:
            raise self.failure
        return [self.vector(text) for text in texts]

    @staticmethod
    def vector(text):
        # 查询首行是当前输入。已索引的角色侧以“好”起句。
        if not text.startswith("好") and "\n" in text:
            text = text.split("\n", 1)[0]
        if "补充材料" in text:
            return [-1.0, 0.5]
        return [0.0, 1.0] if SAY[-1] in text else [1.0, 0.0]


class ReplyModel:
    stream = True
    default_parameters = {}

    def __init__(self, text):
        self.text = text
        self.prompts = []
        self.before_reply = lambda: None

    async def generate_response(self, *, on_delta=None, **prompt):
        self.prompts.append(prompt)
        self.before_reply()
        if on_delta is not None:
            await on_delta(self.text)
        return self.text


class Pipeline:
    def __init__(self, database, directory, embeddings, *, model_text=ANSWER, limits=None, budget=None, maximum=40):
        self.database = database
        self.rounds = database.chat_rounds
        self.rerank = AsyncMock(side_effect=rank)
        self.profile_model = AsyncMock(return_value="no_update")
        llm = SimpleNamespace(
            register_llm_module=lambda name, config: SimpleNamespace(generate_response=self.profile_model),
            register_embedding_module=lambda name, config: EmbeddingModule(name, embeddings),
            register_rerank_module=lambda name, config: RerankModule(name, SimpleNamespace(rerank=self.rerank)),
        )
        self.memory = build_chat_memory(
            {
                "index_directory": str(directory),
                "public_aliases_file": "config/public_term_aliases.json",
                "song_database": {"db_folder": str(directory), "db_file": "songs.sqlite"},
                "index": {"dimensions": 2, "vector_collection": "chat-memory-v1"},
                "max_candidates": maximum,
                "search": limits or {},
            },
            llm_service=llm,
            database=database,
            character_ids=frozenset({CHARACTER}),
            profile_config={"llm_module": {}},
        )
        writer = MemoryWriteSkill(memory=self.memory, dynamic_store=database.dynamic_store)
        self.retrieval = MemoryRetrievalSkill(memory=self.memory)
        self.select = AsyncMock(wraps=self.retrieval.select_memory)
        self.search = AsyncMock(wraps=self.retrieval.search_memory)
        self.write = AsyncMock(wraps=self.memory.write)
        self.retrieval.select_memory = self.select
        self.retrieval.search_memory = self.search
        self.memory.write = self.write
        self.workflow = ChatMemoryPipeline(
            self.retrieval, writer, self.rounds, maximum, budget or MemoryBudget(10, 20_000)
        )
        self.model = ReplyModel(model_text)
        resource = generator(self.model)
        self.model.prompt_template = resource.llm.prompt_template
        resource.llm = self.model
        skills = ReplySkills(
            SimpleNamespace(decide=AsyncMock(return_value=SingingIntentDecision(False, False))),
            SimpleNamespace(),
            make_reply_skill({CHARACTER: resource}),
            SimpleNamespace(),
            self.workflow,
        )
        buffer = PreprocessedMemoryBuffer()
        self.prepare = ChatPreprocessingHandler(JargonRecognitionSkill({}), memory=self.workflow, buffer=buffer)
        self.chat = ChatReplyHandler(skills, buffer=buffer)
        self.proactive = ProactiveSpeechHandler(
            skills=skills,
            events=SimpleNamespace(list_due=lambda **kwargs: ()),
        )

    async def context(self, user_id=USER):
        factory = ContextFactory(
            character_id=CHARACTER, database=self.database.conversation_service, memory=self.memory
        )
        return await factory.create(str(uuid4()), user_id=user_id, mode=ConversationMode.CHAT)

    async def batch(self, context, *messages):
        req = base_request(context)
        inputs = []
        stimuli = []
        for revision, text in enumerate(messages, 1):
            stimulus = replace(
                req.stimulus, text=text, stimulus_id=str(uuid4()), message_uuid=str(uuid4()), client_msg_id=str(uuid4())
            )
            stimuli.append(stimulus)
            snapshot = replace(req.interaction, pending_stimuli=(stimulus,), interaction_revision=revision)
            prepared = replace(req, request_id=str(uuid4()), stimulus=stimulus, interaction=snapshot)
            report = await self.prepare.handle(prepared, plans(prepared, context))
            inputs.append(report.preprocessed_input)
        deadline = d.InteractionDeadline(**stimulus_fields(req))
        return replace(
            req,
            stimulus=deadline,
            prepared_inputs=tuple(inputs),
            interaction=replace(req.interaction, pending_stimuli=tuple(stimuli)),
        )

    async def deliver(self, req, context, callback=None):
        return await self.chat.handle(req, plans(req, context, callback))

    def proactive_request(self, context):
        req = base_request(context)
        return replace(
            req,
            stimulus=d.ProactiveSpeechDue(**stimulus_fields(req), generation=1),
            interaction=replace(req.interaction, pending_stimuli=()),
        )


def base_request(context):
    req = request()
    user_id = context.identity.user_id
    stimulus = replace(req.stimulus, user_id=user_id)
    return replace(
        req,
        request_id=str(uuid4()),
        stimulus=stimulus,
        interaction=replace(
            req.interaction,
            user_id=user_id,
            interaction_id=context.identity.interaction_id,
            pending_stimuli=(stimulus,),
        ),
    )


def stimulus_fields(req):
    return dict(
        stimulus_id=str(uuid4()),
        schema_version=1,
        occurred_at=req.interaction.now,
        source=d.StimulusSource.AGENT,
        target_character_ids=(CHARACTER,),
        user_id=req.interaction.user_id,
        ephemeral=True,
    )


def plans(req, context, callback=None):
    return PlanEmitter(CHARACTER, req, Sink(callback), context=context)


def acknowledge(plan):
    return d.PlanReceipt(plan_id=plan.plan_id, status=d.PlanAcceptanceStatus.ACCEPTED)


@pytest.fixture
def setup(tmp_path, monkeypatch):
    monkeypatch.setenv("JWT_SECRET", "test-secret")
    engines = []
    embeddings = Embeddings()

    def configure(**kwargs):
        manager = DatabaseManager({"sql_db_folder": str(tmp_path), "sql_db_file": "chat.sqlite"})
        with manager.open_sql_session() as session:
            engines.append(session.get_bind())
            if session.get(User, USER) is None:
                session.add(User(uuid=USER, username=USER, password="test"))
                session.commit()
        directory = tmp_path / "index"
        pipeline = Pipeline(manager, directory, embeddings, **kwargs)
        engine = create_engine(URL.create("sqlite", database=str(directory / "memory.sqlite")))
        engines.append(engine)
        return pipeline, engine

    yield configure, embeddings
    for engine in engines:
        engine.dispose()


async def write_round(env, messages=QUESTION):
    ctx = await env.context()
    req = await env.batch(ctx, *messages)
    await env.deliver(req, ctx)
    return ctx, req


@pytest.mark.parametrize("write_fails", [False, True])
async def test_followup_search_waits_for_inflight_round_indexing(setup, monkeypatch, write_fails):
    configure, embeddings = setup
    env, _ = configure()
    ctx = await env.context()
    request = await env.batch(ctx, *QUESTION)
    indexing, release, searching = asyncio.Event(), asyncio.Event(), asyncio.Event()
    embed = embeddings.aembed_documents
    pipeline_search = ChatMemoryPipeline.search

    async def block_indexing(texts):
        if tuple(texts) == ("\n".join(QUESTION), "\n".join(SAY)):
            indexing.set()
            await release.wait()
            if write_fails:
                raise RuntimeError("indexing failed")
        return await embed(texts)

    async def observe_search(self, *args):
        searching.set()
        return await pipeline_search(self, *args)

    monkeypatch.setattr(embeddings, "aembed_documents", block_indexing)
    monkeypatch.setattr(ChatMemoryPipeline, "search", observe_search)
    delivery = asyncio.create_task(env.deliver(request, ctx))
    followup = None
    try:
        await asyncio.wait_for(indexing.wait(), 3)
        assert [entry.content.text for entry in ctx.conversation.read().entries][-2:] == list(SAY)
        env.search.reset_mock()
        followup = asyncio.create_task(env.batch(ctx, "那天要带什么"))
        await asyncio.wait_for(searching.wait(), 3)
        env.search.assert_not_awaited()
        release.set()
        if write_fails:
            with pytest.raises(RuntimeError, match="indexing failed"):
                await delivery
            with pytest.raises(MemoryIndexNotReadyError, match="content index pending"):
                await followup
        else:
            await delivery
            next_request = await followup
            assert next_request.prepared_inputs[0].text == "那天要带什么"
            env.search.assert_awaited_once()
    finally:
        release.set()
        await asyncio.gather(*(task for task in (delivery, followup) if task is not None), return_exceptions=True)


async def open_stage(env):
    router = StimulusRouter(
        (
            (d.StimulusKind.TEXT_MESSAGE, env.prepare),
            (d.StimulusKind.INTERACTION_DEADLINE, env.chat),
            (d.StimulusKind.INTERACTION_ENDING, InteractionEndingHandler()),
        )
    )
    agent = Agent(
        character_id=CHARACTER,
        stimulus_router=router,
        action_router=ActionRouter([(d.ActionKind.SAY, _Execute()), (d.ActionKind.COGNITIVE_MAINTENANCE, _Execute())]),
    )
    factory = ContextFactory(character_id=CHARACTER, database=env.database.conversation_service, memory=env.memory)
    stage, _, adapter, _, _ = await setup_stage(agent, user_id=USER, context_factory=factory)
    return stage, adapter


def stage_rounds(env):
    with env.database.open_sql_session() as db:
        return [env.rounds.get_round(round_id) for (round_id,) in db.query(ChatRound.round_id).all()]


async def test_stage_superseded_unreplied_attempt_merges_both_messages_into_the_only_round(setup, monkeypatch):
    configure, _ = setup
    env, engine = configure()
    entered = asyncio.Event()
    original_generate = env.model.generate_response

    async def block_first(**kwargs):
        if not entered.is_set():
            entered.set()
            await asyncio.Event().wait()
        return await original_generate(**kwargs)

    monkeypatch.setattr(env.model, "generate_response", block_first)
    stage, adapter = await open_stage(env)
    try:
        first, second = [stimulus(user_id=USER, text=text, message_uuid=str(uuid4())) for text in QUESTION]
        stage.stimulus_input_sink.submit(first)
        await asyncio.wait_for(entered.wait(), 3)
        [opened] = stage_rounds(env)
        assert opened.status == "open"
        stage.stimulus_input_sink.submit(second)
        await until(lambda: len(env.model.prompts) == 1 and not stage._pending)
        [completed] = stage_rounds(env)
        assert completed.round_id != opened.round_id
        assert completed.status == "completed"
        assert [m.message_id for m in completed.materials if m.speaker == "user"] == [
            first.message_uuid,
            second.message_uuid,
        ]
        env.write.assert_awaited_once()
        assert len(records(engine, objects)) == 1
    finally:
        await cleanup(stage, adapter)


@pytest.mark.parametrize(
    ("failure", "overlap"),
    [
        pytest.param("mark_written", False, id="mark_written"),
        pytest.param("maintenance", False, id="maintenance"),
        pytest.param("mark_written", True, id="mark_written-new-input-before-settlement"),
    ],
)
async def test_stage_retries_failed_settlement_with_new_input_without_duplicate_round(
    setup, monkeypatch, failure, overlap
):
    configure, _ = setup
    env, engine = configure()
    stage, adapter = await open_stage(env)
    failed = False
    mark_written, enqueue_plan = env.rounds.mark_written, stage._enqueue_plan
    handle = stage._handle
    replies = asyncio.Queue()
    finish_first_reply = asyncio.Event()

    async def observe_reply(request):
        report = await handle(request)
        if isinstance(request.stimulus, d.InteractionDeadline):
            replies.put_nowait(report)
            if overlap:
                await finish_first_reply.wait()
        return report

    def fail_first_marker(*, round_id):
        nonlocal failed
        if failure == "mark_written" and not failed:
            failed = True
            raise RuntimeError("marker failed after memory write")
        mark_written(round_id=round_id)

    def fail_first_maintenance(plan, token):
        nonlocal failed
        if failure == "maintenance" and not failed and any(isinstance(a, d.CognitiveMaintenance) for a in plan.actions):
            failed = True
            raise RuntimeError("maintenance plan rejected")
        enqueue_plan(plan, token)

    monkeypatch.setattr(env.rounds, "mark_written", fail_first_marker)
    monkeypatch.setattr(stage, "_enqueue_plan", fail_first_maintenance)
    monkeypatch.setattr(stage, "_handle", observe_reply)
    try:
        first, second = [stimulus(user_id=USER, text=text, message_uuid=str(uuid4())) for text in QUESTION]
        assert stage.stimulus_input_sink.submit(first)
        first_report = await asyncio.wait_for(replies.get(), 10)
        assert first_report.request_status is d.HandlingRequestStatus.FAILED
        assert failed
        [original] = stage_rounds(env)
        assert original.memory_write_state == ("pending" if failure == "mark_written" else "written")
        if overlap:
            # 新输入在失败报告返回给 Stage 结算前入队，固定生产竞态的事件顺序。
            assert stage._reply is not None
        else:
            assert stage._reply is None
        assert stage.stimulus_input_sink.submit(second)
        finish_first_reply.set()
        second_report = await asyncio.wait_for(replies.get(), 10)
        assert second_report.request_status is d.HandlingRequestStatus.COMPLETED
        assert len(env.model.prompts) == 2 and not stage._pending
        rounds = stage_rounds(env)
        ids = [m.message_id for round_state in rounds for m in round_state.materials if m.speaker == "user"]
        assert sorted(ids) == sorted([first.message_uuid, second.message_uuid])
        assert all(round_state.memory_write_state == "written" for round_state in rounds)
        assert env.model.prompts[-1]["reply_topic"] == second.text
        assert len(records(engine, objects)) == 2
        prior_writes = [
            call.args[1] for call in env.write.await_args_list if call.args[1].source_ref.record_id == original.round_id
        ]
        assert prior_writes == [prior_writes[0]] * (2 if failure == "mark_written" else 1)
    finally:
        finish_first_reply.set()
        await cleanup(stage, adapter)


def last_selection(env):
    return env.select.call_args.args[1:]


def selected_prompt(env):
    extra = env.model.prompts[-1]["extra_knowledge"]
    line = next((line for line in extra.splitlines() if line.startswith('{"items":')), "")
    return json.loads(line)["items"] if line else []


async def search(env, ctx, text, maximum, association="context"):
    return await env.retrieval.search_memory(
        handling_invocation(base_request(ctx), ctx),
        query=query(text),
        max_candidates=maximum,
        association=association,
    )


async def test_configured_agent_runtime_recovers_formal_round_before_handling_input(setup, runtime_dependencies):
    configure, embeddings = setup
    original, engine = configure()
    ctx = await original.context()
    req = await original.batch(ctx, "周五答辩")
    embeddings.failure = RuntimeError("embedding unavailable")
    with pytest.raises(RuntimeError, match="embedding unavailable"):
        await original.deliver(req, ctx)
    embeddings.failure = None
    ok, _, published = original.database.dynamic_store.create_dynamic(
        author_type="agent",
        author_id=CHARACTER,
        visibility="global",
        content="周末要去看展",
        source_type="citywalk",
        source_id="startup-recovery-post",
    )
    assert ok and published["memory_status"] == "pending"
    invalid = _seed_unavailable_pending_dynamics(original.database)
    valid_reply, created = original.database.dynamic_store.create_agent_reply(
        identity="startup-valid-reply",
        character_id=CHARACTER,
        dynamic_id=published["id"],
        owner_user_id=USER,
        parent_comment_id=None,
        content="启动时待恢复的有效角色回复",
    )
    assert created
    published_count = _published_dynamic_count(original.database)

    kwargs = runtime_dependencies
    kwargs["database_manager"] = original.database
    kwargs["config"]["chat_memory"] = {
        "index_directory": str(original.memory._store._vector_index.directory),
        "public_aliases_file": "config/public_term_aliases.json",
        "song_database": {"db_folder": str(original.memory._store._vector_index.directory), "db_file": "songs.sqlite"},
        "index": {"dimensions": 2, "vector_collection": "chat-memory-v1"},
        "max_candidates": 5,
        "search": {},
        "budget": {"max_items": 3, "max_tokens": 4000},
    }
    llm = kwargs["llm_service"]
    llm.register_embedding_module = lambda name, config: EmbeddingModule(name, embeddings)
    llm.register_rerank_module = lambda name, config: RerankModule(name, SimpleNamespace(rerank=rank))
    runtime = AgentRuntime(**kwargs)
    try:
        await runtime.recover_pending_memory_writes()
        assert original.rounds.get_round(req.request_id).memory_write_state == "written"
        assert original.database.dynamic_store.read_memory_status("post", published["id"]) == "written"
        assert all(original.database.dynamic_store.read_memory_status("comment", key) == "ignored" for key in invalid)
        assert original.database.dynamic_store.read_memory_status("comment", valid_reply) == "written"
        assert _published_dynamic_count(original.database) == published_count
        assert len(records(engine, objects)) == 2
        assert len(records(engine, contents)) == 4
        router = runtime.get_agent(CHARACTER)._stimulus_router
        prepare = router.resolve(d.StimulusKind.TEXT_MESSAGE)
        reply = router.resolve(d.StimulusKind.INTERACTION_DEADLINE)
        proactive = router.resolve(d.StimulusKind.PROACTIVE_SPEECH_DUE)
        assert prepare._memory is reply._skills.memory is proactive._skills.memory
        assert prepare._buffer is reply._buffer
        assert prepare._memory.retrieval is runtime.skills.memory_retrieval
        await _observe_pending_reply_from_world(runtime, published["id"], engine, embeddings)
    finally:
        await runtime.shutdown()


def _published_dynamic_count(database):
    with database.open_sql_session() as db:
        return sum(db.query(model).filter_by(status="published").count() for model in (DynamicPost, DynamicComment))


def _seed_unavailable_pending_dynamics(database):
    store = database.dynamic_store
    invalid = []
    for issue in ("deleted_root", "missing_parent", "revoked_root"):
        ok, _, root = store.create_dynamic(
            author_type="agent", author_id=CHARACTER, visibility="global", content=issue, memory_status="disabled"
        )
        assert ok
        ok, _, parent = store.create_dynamic_comment(
            dynamic_id=root["id"],
            owner_user_id=USER,
            author_type="user",
            author_id=USER,
            content="旧父项",
            reply_status="ignored",
        )
        assert ok
        reply_id, created = store.create_agent_reply(
            identity=issue,
            character_id=CHARACTER,
            dynamic_id=root["id"],
            owner_user_id=USER,
            parent_comment_id=parent["id"],
            content="待恢复角色回复",
        )
        assert created and store.read_memory_status("comment", reply_id) == "pending"
        with database.open_sql_session() as db:
            if issue == "deleted_root":
                db.get(DynamicPost, root["id"]).status = "deleted"
            elif issue == "missing_parent":
                db.get(DynamicComment, parent["id"]).status = "deleted"
            else:
                post = db.get(DynamicPost, root["id"])
                post.visibility, post.owner_user_id, post.author_id = "private", USER, "other"
            db.commit()
        invalid.append(reply_id)
    return invalid


async def _observe_pending_reply_from_world(runtime, post_id, engine, embeddings):
    store = runtime.database_manager.dynamic_store
    ok, _, comment = store.create_dynamic_comment(
        dynamic_id=post_id,
        owner_user_id=USER,
        author_type="user",
        author_id=USER,
        content="世界任务投递的正式评论",
        reply_status="ignored",
    )
    assert ok
    settlements = WorldSettlementRouter()
    stage = await WorldStage.create(
        character_id=CHARACTER,
        world_id="default",
        agent=runtime.get_agent(CHARACTER),
        context_factory=runtime.context_factories[CHARACTER],
        on_handling_settled=settlements.on_handling_settled,
        on_execution_finished=settlements.on_execution_finished,
    )

    async def get_world_stage(character_id):
        assert character_id == CHARACTER
        return stage

    task = DynamicInteractionTask(character_id=CHARACTER, settlements=settlements)
    task.initialize(SimpleNamespace(database_manager=runtime.database_manager, get_world_stage=get_world_stage))
    try:
        result = await task.run_once()
        assert result.data["memory_processed"] == 1
        await stage.wait_idle()
        assert store.read_memory_status("comment", comment["id"]) == "written"
        indexed = next(node for node in records(engine, contents) if node["content"] == comment["content"])
        assert indexed["material_map"][0]["speaker_id"] == USER
        assert (
            indexed["occurred_at"]
            == datetime.fromisoformat(comment["cursor"].split("|", 1)[0]).astimezone(timezone.utc).isoformat()
        )
        await _assert_reply_survives_memory_failure(task, stage, runtime, post_id, embeddings)
    finally:
        await stage.close()


async def _assert_reply_survives_memory_failure(task, stage, runtime, post_id, embeddings):
    store = runtime.database_manager.dynamic_store
    ok, _, comment = store.create_dynamic_comment(
        dynamic_id=post_id, owner_user_id=USER, author_type="user", author_id=USER, content="索引故障时仍处理这条回复"
    )
    assert ok
    reply = AsyncMock(return_value=DynamicReplyDecision(None, "no_reply_intent"))
    runtime.skills.dynamic.generate_reply = reply
    embeddings.failure = RuntimeError("dynamic embedding unavailable")
    try:
        await task.run_once()
        await stage.wait_idle()
        reply.assert_awaited_once()
        assert reply.call_args.kwargs["target_id"] == comment["id"]
        assert store.read_memory_status("comment", comment["id"]) == "pending"
        with runtime.database_manager.open_sql_session() as db:
            assert db.get(DynamicComment, comment["id"]).reply_status == "ignored"
    finally:
        embeddings.failure = None
    await task.run_once()
    await stage.wait_idle()
    assert store.read_memory_status("comment", comment["id"]) == "written"
    reply.assert_awaited_once()


async def test_a01_a23_multi_input_round_and_cross_session_select_once(setup):
    configure, _ = setup
    original, engine = configure(maximum=1)
    _, first = await write_round(original)
    assert len(records(engine, objects)) == 1
    nodes = sorted(records(engine, contents), key=lambda row: row["position"])
    assert [node["content"] for node in nodes] == ["\n".join(QUESTION), "\n".join(SAY)]
    original.write.assert_awaited_once()

    reopened, _ = configure(maximum=1)
    ctx = await reopened.context()
    for text, side in (("周五答辩", "user_turn"), ("到时候一起检查", "character_turn")):
        direct = await search(reopened, ctx, text, 1, "none")
        assert [item.content_kind for item in direct.items] == [side]
    reopened.search.reset_mock()
    req = await reopened.batch(ctx, "周五答辩", "到时候一起检查")
    snapshot = ctx.conversation.read()
    ctx.conversation._snapshot = replace(snapshot, entries=snapshot.entries[-2:])
    reopened.rerank.assert_not_awaited()
    reopened.select.assert_not_awaited()
    assert [call.kwargs["query"].text.splitlines()[0] for call in reopened.search.call_args_list] == [
        "周五答辩",
        "到时候一起检查",
    ]
    # 每次只取直接命中的一侧，整理后在回复中保留整轮。
    await reopened.deliver(req, ctx)
    reopened.select.assert_awaited_once()
    reopened.rerank.assert_awaited_once()
    batches, _, _ = last_selection(reopened)
    assert all(tuple(texts(batch)) in (QUESTION, SAY) for batch in batches)
    [item] = selected_prompt(reopened)
    frozen = original.rounds.get_round(first.request_id)
    assert [entry["text"] for entry in item["materials"]] == list(QUESTION + SAY)
    assert [entry["speaker_id"] for entry in item["materials"]] == [USER, USER, CHARACTER, CHARACTER]
    assert [datetime.fromisoformat(entry["occurred_at"]) for entry in item["materials"]] == [
        m.occurred_at for m in frozen.materials
    ]


async def test_a23_batch_combines_same_round_and_material_found_by_only_one_input(setup):
    configure, _ = setup
    env, _ = configure(maximum=2)
    ctx, _ = await write_round(env)
    access = env.write.call_args.args[0]
    extra = "到时候一起检查补充材料：带上打印稿"
    await env.memory.write(access, fact("extra", extra))
    env.select.reset_mock()
    req = await env.batch(ctx, "周五答辩", f"{SAY[-1]} 补充材料带上打印稿")
    snapshot = ctx.conversation.read()
    ctx.conversation._snapshot = replace(snapshot, entries=snapshot.entries[-2:])
    env.rerank.assert_not_awaited()
    env.select.assert_not_awaited()
    await env.deliver(req, ctx)
    env.select.assert_awaited_once()
    env.rerank.assert_awaited_once()
    (first, second), _, _ = last_selection(env)
    assert extra not in texts(first) and extra in texts(second)
    materials = [[entry["text"] for entry in item["materials"]] for item in selected_prompt(env)]
    assert materials == [list(QUESTION + SAY), [extra]]


@pytest.mark.parametrize("keep", [(0, 1, 2, 3), (0, 1), (0,)])
async def test_a06_a32_recent_messages_deduplicate_individually_and_keep_order(setup, keep):
    configure, _ = setup
    env, _ = configure()
    ctx, _ = await write_round(env)
    recent = ctx.conversation.read().entries
    req = await env.batch(ctx, "再谈一下答辩")
    newest = ctx.conversation.read().entries[-1]
    ctx.conversation._snapshot = replace(ctx.conversation.read(), entries=tuple(recent[i] for i in keep) + (newest,))
    await env.deliver(req, ctx)
    expected = [entry for index, entry in enumerate(recent) if index not in keep]
    actual = [material for item in selected_prompt(env) for material in item["materials"]]
    assert [material["text"] for material in actual] == [entry.content.text for entry in expected]
    assert [datetime.fromisoformat(material["occurred_at"]) for material in actual] == [
        entry.timestamp.astimezone() for entry in expected
    ]
    assert [material["speaker"] for material in actual] == [
        "user" if entry.source == "user" else "character" for entry in expected
    ]
    assert all(set(material) == {"content_ref", "text", "speaker", "speaker_id", "occurred_at"} for material in actual)


async def test_a03_remember_phrase_is_plain_chat_and_frozen_retry_is_idempotent(setup, monkeypatch):
    configure, _ = setup
    env, engine = configure()
    detect = AsyncMock(side_effect=AssertionError("A03 禁止显式意图调用"))
    monkeypatch.setattr(ExplicitMemoryIntentSkill, "detect", detect)
    monkeypatch.setattr(
        env.workflow.writer, "commit_fact", AsyncMock(side_effect=AssertionError("A03 禁止写入独立事实"))
    )
    text = "请记住我周五答辩"
    ctx, req = await write_round(env, (text,))
    assert env.model.prompts[0]["reply_topic"] == text
    assert ctx.conversation.read().entries[0].content.text == text
    detect.assert_not_called()
    assert [row["kind"] for row in records(engine, objects)] == ["chat_round"]
    frozen = env.rounds.finalize_and_register_write(round_id=req.request_id, status="completed")
    invocation = handling_invocation(req, ctx)
    again = await env.workflow.writer.write_round(invocation, frozen)
    assert again.status == "unchanged"
    with pytest.raises(MemoryConflictError):
        altered = replace(
            frozen, materials=(replace(frozen.materials[0], text="请记住我周四答辩"), *frozen.materials[1:])
        )
        await env.workflow.writer.write_round(invocation, altered)
    assert len(records(engine, objects)) == 1


@pytest.mark.parametrize("formal_replies", [0, 2])
async def test_a04_cancel_writes_only_formal_materials_after_delivery(setup, formal_replies):
    configure, _ = setup
    env, engine = configure(model_text=ANSWER + "\n[开心]未保存草稿")
    ctx = await env.context()
    req = await env.batch(ctx, *QUESTION)
    env.write.assert_not_awaited()
    delivered = []

    async def observe(plan):
        env.write.assert_not_awaited()
        delivered.extend(action.content for action in plan.actions if isinstance(action, d.Say))
        if len(delivered) == formal_replies:
            reason = d.CancellationReason.SUPERSEDED if formal_replies else d.CancellationReason.NO_LONGER_NEEDED
            req.cancellation.cancel(reason)
        return acknowledge(plan)

    with pytest.raises(_DeliveryCancelled):
        await env.deliver(req, ctx, observe)
    state = env.rounds.get_round(req.request_id)
    assert (state.status, state.memory_write_state) == ("interrupted", "written")
    assert [message.text for message in state.materials] == list(QUESTION + SAY[:formal_replies])
    assert [entry.content.text for entry in ctx.conversation.read().entries] == list(QUESTION + SAY[:formal_replies])
    env.write.assert_awaited_once()
    assert [m.text for m in env.write.call_args.args[1].materials] == list(QUESTION + SAY[:formal_replies])
    assert len(records(engine, contents)) == (2 if formal_replies else 1)


async def test_a04_write_failure_and_restart_replay_frozen_and_close_open_round(setup):
    configure, embeddings = setup
    env, _ = configure()
    ctx = await env.context()
    req = await env.batch(ctx, *QUESTION)
    embeddings.failure = RuntimeError("embedding unavailable")
    with pytest.raises(RuntimeError, match="embedding unavailable"):
        await env.deliver(req, ctx)
    attempted = env.write.call_args.args[1]
    pending = env.rounds.get_round(req.request_id)
    assert (pending.status, pending.memory_write_state) == ("completed", "pending")
    crashed = str(uuid4())
    env.rounds.open_round(
        round_id=crashed,
        character_id=CHARACTER,
        user_id=USER,
        kind="chat_round",
        user_messages=(FormalRoundMessage(str(uuid4()), "user", USER, "重启之前", req.interaction.now),),
        occurred_at=req.interaction.now,
    )
    embeddings.failure = None
    restarted, engine = configure()
    await restarted.workflow.recover_pending_memory_writes(CHARACTER)
    writes = {call.args[1].source_ref.record_id: call.args[1] for call in restarted.write.call_args_list}
    assert writes[req.request_id] == attempted
    assert (restarted.rounds.get_round(crashed).status, restarted.rounds.get_round(crashed).memory_write_state) == (
        "interrupted",
        "written",
    )
    assert len(records(engine, objects)) == 2
    assert len(records(engine, contents)) == 3
    assert not restarted.model.prompts
    await restarted.workflow.recover_pending_memory_writes(CHARACTER)
    assert restarted.write.await_count == 2


async def test_a04_round_registration_failure_rolls_back_the_formal_reply(setup, monkeypatch):
    configure, _ = setup
    env, _ = configure()
    ctx = await env.context()
    req = await env.batch(ctx, *QUESTION)

    def fail(*_args, **_kwargs):
        raise RuntimeError("round registration failed")

    monkeypatch.setattr(ChatRoundStore, "append_formal_reply_in_transaction", staticmethod(fail))
    with pytest.raises(RuntimeError, match="round registration failed"):
        await env.deliver(req, ctx)
    saved = (await env.context()).conversation.read().entries
    state = env.rounds.get_round(req.request_id)
    assert [entry.content.text for entry in saved] == list(QUESTION)
    assert [message.text for message in state.materials] == list(QUESTION)
    assert state.status == "interrupted"


async def test_a04_task_cancel_during_selection_closes_rerank_before_writing_user_side(setup):
    configure, _ = setup
    original, _ = configure(maximum=1)
    await write_round(original)
    env, _ = configure(maximum=1)
    ctx = await env.context()
    req = await env.batch(ctx, "再聊周五答辩")
    snapshot = ctx.conversation.read()
    ctx.conversation._snapshot = replace(snapshot, entries=snapshot.entries[-1:])
    entered, closed = asyncio.Event(), asyncio.Event()

    async def blocked(*_args):
        entered.set()
        try:
            await asyncio.Event().wait()
        finally:
            closed.set()

    env.rerank.side_effect = blocked
    task = asyncio.create_task(env.deliver(req, ctx))
    await asyncio.wait_for(entered.wait(), 2)
    env.write.assert_not_awaited()
    task.cancel()
    with pytest.raises(asyncio.CancelledError):
        await task
    assert closed.is_set()
    assert not env.model.prompts
    state = env.rounds.get_round(req.request_id)
    assert (state.status, state.memory_write_state) == ("interrupted", "written")
    assert [message.text for message in state.materials] == ["再聊周五答辩"]


@pytest.mark.parametrize("scenario", ["formal", "empty", "cancel_before_save", "cancel_after_save", "retry"])
async def test_a02_proactive_uses_own_event_and_only_formal_messages(setup, scenario):
    configure, embeddings = setup
    env, engine = configure(model_text="[开心]" if scenario == "empty" else "[开心]今天路过一家花店")
    ctx = await env.context()
    await env.batch(ctx, "论文的数据正在整理")
    event = SimpleNamespace(
        reason="travel",
        character_id=CHARACTER,
        is_notified=False,
        is_personal=False,
        title="花店",
        description="路过一家花店",
        event_id="event",
        trigger_key="day_of_event",
    )
    env.proactive._events = SimpleNamespace(list_due=lambda **kwargs: (event,))
    req = env.proactive_request(ctx)

    def cancel():
        req.cancellation.cancel(d.CancellationReason.SUPERSEDED)

    if scenario == "cancel_before_save":
        env.model.before_reply = cancel

    async def observe(plan):
        env.write.assert_not_awaited()
        if scenario == "cancel_after_save":
            cancel()
        return acknowledge(plan)

    if scenario == "retry":
        embeddings.failure = RuntimeError("embedding unavailable")
        with pytest.raises(RuntimeError, match="embedding unavailable"):
            await env.proactive.handle(req, plans(req, ctx, observe))
        attempted = env.write.call_args.args[1]
        embeddings.failure = None
        restarted, _ = configure()
        await restarted.workflow.recover_pending_memory_writes(CHARACTER)
        assert restarted.write.call_args.args[1] == attempted
        assert not restarted.model.prompts
    elif scenario == "cancel_after_save":
        with pytest.raises(_DeliveryCancelled):
            await env.proactive.handle(req, plans(req, ctx, observe))
    else:
        await env.proactive.handle(req, plans(req, ctx, observe))

    assert env.search.call_args.kwargs["query"].text == "花店：路过一家花店"
    assert "论文" in env.model.prompts[0]["conversation_history"]
    state = env.rounds.get_round(req.request_id)
    assert state.status == ("interrupted" if scenario.startswith("cancel") else "completed")
    if scenario in {"empty", "cancel_before_save"}:
        env.write.assert_not_awaited()
        assert state.memory_write_state == "skipped"
        assert not records(engine, objects)
    else:
        env.write.assert_awaited_once()
        assert state.memory_write_state == "written"
        assert [entry.text for entry in state.materials] == ["今天路过一家花店"]
        assert env.write.call_args.args[1].source_ref is None
        assert [entry["kind"] for entry in records(engine, objects)] == ["proactive"]
        assert texts(await search(env, ctx, "花店", 5)) == ["今天路过一家花店"]


@pytest.mark.parametrize("limit", ["node", "single_node", "tiny_remaining", "empty", "tiny_selection"])
async def test_a09_search_and_selection_preserve_truncation_in_reply_prompt(setup, limit):
    configure, _ = setup
    original, _ = configure(maximum=1)
    prefix = "周五答辩"
    long_text = prefix + "不能在截断后恢复的讲稿材料" * 25
    ctx, _ = await write_round(original, (long_text,))
    full = await search(original, ctx, prefix, 1)
    user = full.items[0]
    clipped = replace(user, materials=(replace(user.materials[0], text=prefix),), truncated=True)
    counter = original.memory._search_config.count_tokens
    clipped_size = counter(serialize_candidates(MemoryCandidates((clipped,), True, ("token_limit",))))
    first_size = counter(serialize_candidates(MemoryCandidates((user,), True, ("token_limit",))))
    empty_size = counter(serialize_candidates(MemoryCandidates((), True, ("token_limit", "node_limit"))))
    limits = {
        "node": {"max_returned_nodes": 1},
        "single_node": {"max_returned_tokens": clipped_size},
        "tiny_remaining": {"max_returned_tokens": first_size + 1},
        "empty": {"max_returned_tokens": empty_size},
        "tiny_selection": {"max_returned_nodes": 1},
    }
    budget = MemoryBudget(10, 1) if limit == "tiny_selection" else None
    env, _ = configure(maximum=2, limits=limits[limit], budget=budget)
    ctx = await env.context()
    req = await env.batch(ctx, prefix)
    snapshot = ctx.conversation.read()
    ctx.conversation._snapshot = replace(snapshot, entries=snapshot.entries[-1:])
    await env.deliver(req, ctx)
    (batch,), _, _ = last_selection(env)
    assert batch.truncated
    assert batch.truncation_reasons == (("node_limit",) if limit in {"node", "tiny_selection"} else ("token_limit",))
    assert "不要声称内容完整" in env.model.prompts[-1]["extra_knowledge"]
    items = selected_prompt(env)
    if limit in {"empty", "tiny_selection"}:
        assert items == []
    else:
        [item] = items
        material, *peers = item["materials"]
        assert [m["text"] for m in peers] == list(SAY)
        if limit == "single_node":
            assert material["text"].startswith(prefix) and long_text.startswith(material["text"])
        else:
            assert material["text"] == long_text
        assert item["source_truncated"] == (limit == "single_node")
    if limit == "single_node":
        assert "不能在截断后恢复" not in env.model.prompts[-1]["extra_knowledge"]


async def test_budget_only_empty_selection_reaches_the_model_as_a_scope_notice(setup):
    configure, _ = setup
    original, _ = configure(maximum=1)
    await write_round(original)
    env, _ = configure(maximum=1, budget=MemoryBudget(10, 1))
    ctx = await env.context()
    req = await env.batch(ctx, "再聊周五答辩")
    snapshot = ctx.conversation.read()
    ctx.conversation._snapshot = replace(snapshot, entries=snapshot.entries[-1:])
    await env.deliver(req, ctx)
    (batch,), _, _ = last_selection(env)
    assert not batch.truncated
    assert selected_prompt(env) == []
    assert "回复记忆预算省略了部分相关材料" in env.model.prompts[-1]["extra_knowledge"]


async def test_default_counter_applies_chinese_character_limit(setup):
    configure, _ = setup
    original, _ = configure(maximum=1)
    chinese = "周五答辩需要带讲稿和学生证。" * 15
    await original.memory.write(MemoryAccess(CHARACTER, USER), fact("chinese", chinese))
    result = await search(original, await original.context(), chinese, 1)
    encoded = serialize_candidates(result)
    counter = _reply_counter({})
    count = len(encoded)
    assert counter(chinese) == len(chinese) < len(chinese.encode("utf-8"))
    assert counter(encoded) == count
    fitting, _ = configure(maximum=1, limits={"max_returned_tokens": count})
    assert texts(await search(fitting, await fitting.context(), chinese, 1)) == [chinese]
    narrow, _ = configure(maximum=1, limits={"max_returned_tokens": count - 1})
    assert (await search(narrow, await narrow.context(), chinese, 1)).truncated


def test_reply_counter_loads_configured_local_tokenizer(tmp_path):
    from tokenizers import Tokenizer
    from tokenizers.models import WordLevel
    from tokenizers.pre_tokenizers import WhitespaceSplit

    tokenizer = Tokenizer(WordLevel({"[UNK]": 0, "周五答辩": 1}, unk_token="[UNK]"))
    tokenizer.pre_tokenizer = WhitespaceSplit()
    tokenizer.enable_truncation(max_length=4)
    tokenizer.enable_padding(length=4)
    path = tmp_path / "tokenizer.json"
    tokenizer.save(str(path))

    counter = _reply_counter({"reply_tokenizer_file": str(path)})
    assert counter("周五答辩 周五答辩") == 2
    assert counter("周五答辩 " * 5) == 5


@pytest.mark.parametrize("configured", [False, True])
async def test_production_reply_and_planner_capacity_use_runtime_tokenizer(
    setup, runtime_dependencies, tmp_path, configured
):
    from support.skill_support import invocation
    from tokenizers import Tokenizer
    from tokenizers.models import WordLevel
    from tokenizers.pre_tokenizers import WhitespaceSplit

    configure, embeddings = setup
    env, _ = configure()
    directory = env.memory._store._vector_index.directory
    kwargs = runtime_dependencies
    kwargs["database_manager"] = env.database
    kwargs["config"]["chat_memory"] = {
        "index_directory": str(directory),
        "public_aliases_file": "config/public_term_aliases.json",
        "song_database": {"db_folder": str(directory), "db_file": "songs.sqlite"},
        "index": {"dimensions": 2, "vector_collection": "chat-memory-v1"},
        "max_candidates": 5,
        "search": {},
        "budget": {"max_items": 3, "max_tokens": 4000},
    }
    if configured:
        tokenizer = Tokenizer(WordLevel({"[UNK]": 0, "周五答辩": 1}, unk_token="[UNK]"))
        tokenizer.pre_tokenizer = WhitespaceSplit()
        tokenizer.enable_truncation(max_length=4)
        tokenizer.enable_padding(length=4)
        path = tmp_path / "reply-tokenizer.json"
        tokenizer.save(str(path))
        kwargs["config"]["chat_memory"]["reply_tokenizer_file"] = str(path)
    kwargs["config"]["skills"]["reply"]["model_context_window"] = 13 if configured else 12
    kwargs["config"]["skills"]["reply"]["reply_output_reserve"] = 9
    kwargs["config"]["skills"]["singing_selection"]["model_context_window"] = 260 if configured else 259
    llm = kwargs["llm_service"]
    llm.register_embedding_module = lambda name, config: EmbeddingModule(name, embeddings)
    llm.register_rerank_module = lambda name, config: RerankModule(name, SimpleNamespace(rerank=rank))
    model = ReplyModel(ANSWER)
    model.prompt_template = PromptTemplate("{{ reply_topic }}")
    model.llm_client = SimpleNamespace(get_interface_info=lambda: {"model": "offline"})
    flash = SimpleNamespace(
        prompt_template=PromptTemplate("{{ planning_context }}"),
        params={},
        generate_response=AsyncMock(return_value='{"kind":"no_match"}'),
    )
    register = llm.register_llm_module

    def register_models(name, *args, **options):
        if name.startswith("skill.reply.generate."):
            return model
        if name == "skill.singing_selection":
            return flash
        return register(name, *args, **options)

    llm.register_llm_module = register_models

    runtime = AgentRuntime(**kwargs)
    try:

        async def generate(topic):
            return [
                draft.content
                async for draft in runtime.skills.reply.generate(
                    CHARACTER, reply_topic=topic, user_context=UserContextSnapshot(), call=ModelCall.chat("r", "u")
                )
            ]

        prompt = " ".join(["周五答辩"] * 5)
        limit = 4 if configured else 3
        measured = 5 if configured else len(prompt)
        with pytest.raises(ReplyPromptCapacityError, match=f"measured={measured} limit={limit}"):
            await generate(prompt)
        assert model.prompts == []
        if configured:
            assert await generate("周五答辩 周五答辩") == list(SAY)
        else:
            with pytest.raises(ReplyPromptCapacityError, match="measured=9"):
                await generate("周五答辩 周五答辩")
            assert model.prompts == []
            assert await generate("好呀") == list(SAY)
        assert len(model.prompts) == 1
        planner = runtime.skills.singing_planner

        async def plan(text):
            return await planner.plan(
                invocation(),
                reply_topic=text,
                conversation_history="",
                memory_hits=[],
                recent_sung_segments=(),
            )

        expected = "measured=5 limit=4" if configured else "选歌规划提示超限"
        with pytest.raises(ValueError, match=expected):
            await plan(prompt)
        flash.generate_response.assert_not_awaited()
        if configured:
            assert (await plan("周五答辩 周五答辩")).kind == "no_match"
            flash.generate_response.assert_awaited_once()
        else:
            with pytest.raises(ValueError, match="选歌规划提示超限"):
                await plan("好呀")
            flash.generate_response.assert_not_awaited()
    finally:
        await runtime.shutdown()


async def test_chat_followup_query_preserves_current_input_with_bounded_recent_dialogue(setup):
    configure, _ = setup
    env, _ = configure()
    ctx = await env.context()
    followup = "那天要带什么"
    await env.batch(ctx, "过早的其他话题", *("填充文本",) * 3, "很早的详情" * 110 + "周五答辩", followup)
    current, recent = env.search.call_args.kwargs["query"].text.split("\n", 1)
    assert current == followup
    assert recent.endswith("周五答辩")
    assert len(recent) <= 400
    assert "过早的其他话题" not in recent


async def _write_dated_chat_fact(env, key, text, when):
    item = fact(key, text)
    dated = replace(item, occurred_at=when, materials=(replace(item.materials[0], occurred_at=when),))
    await env.memory.write(MemoryAccess(CHARACTER, USER), dated)


@pytest.mark.parametrize(
    "question",
    (
        "复查是哪天",
        "周五答辩要带什么",
        "我之前说的复查医院叫什么",
        "那家复查医院叫什么",
        "你起个头，复查是哪天？",
        "你起个头（复查是哪天）",
    ),
)
async def test_independent_chat_question_recalls_long_term_fact_without_recent_topics(setup, question):
    configure, _ = setup
    env, _ = configure(maximum=1)
    earlier = datetime(2026, 8, 1, tzinfo=timezone.utc)
    stored = "复查医院叫市中心医院，复查是11月26号。周五答辩要带打印稿。"
    await _write_dated_chat_fact(env, "review", stored, earlier)
    await _write_dated_chat_fact(env, "weather", "昨晚下雨了，适合泡茶听音乐。", earlier)
    ctx = await env.context()
    try:
        await env.batch(ctx, "音乐会结束后我们去喝茶", "周六下雨还去跑步吗")
        request = await env.batch(ctx, question)
        assert env.search.call_args.kwargs["query"].text == question

        await env.deliver(request, ctx)
        assert stored in env.model.prompts[-1]["extra_knowledge"]
    finally:
        await ctx.close()


@pytest.mark.parametrize(
    ("question", "topic_ending"),
    (
        (" 你起个头！ ", "周五答辩"),
        ("那就这个吧", "周五答辩"),
        ("那件事后来怎么样了？", "周五答辩"),
        ("你起个头，我负责听 (￣▽￣)", "讲一个武侠故事"),
        ("你起个头，我负责听 (・ω・)", "讲一个武侠故事"),
    ),
)
@pytest.mark.parametrize("source", (ConversationSource.USER, ConversationSource.AGENT))
async def test_chat_followup_uses_latest_user_or_character_text(setup, question, topic_ending, source):
    configure, _ = setup
    env, _ = configure()
    topic = "很早的细节" * 30 + topic_ending
    ctx = await env.context()
    try:
        now = base_request(ctx).interaction.now.astimezone().replace(tzinfo=None)
        await ctx.conversation.append(
            (
                ConversationEntry("unrelated", now - timedelta(minutes=2), source.value, TextContent("无关话题")),
                ConversationEntry("topic", now - timedelta(minutes=1), source.value, TextContent(topic)),
            )
        )
        await env.batch(ctx, question)
        assert env.search.call_args.kwargs["query"].text == f"{question}\n{topic[-120:]}"
    finally:
        await ctx.close()


def test_pure_continuation_pairs_only_adjacent_user_history_questions():
    older = ("user", "昨天聊过什么数学题")
    first = ("user", "昨天我们聊过什么" + "论文细节" * 35)
    second = ("user", "今天早上见到了什么" + "路边植物" * 35)
    reply = ("character", "早上见到了浅黄色的桂花。")
    question = "那后来呢？"

    assert (
        build_chat_search_text(question, [older, first, second]) == f"{question}\n{first[1][-120:]}\n{second[1][-120:]}"
    )
    assert build_chat_search_text(question, [first, reply, second]) == f"{question}\n{second[1][-120:]}"
    assert build_chat_search_text(question, [first, ("user", "明天打算去哪里")]) == f"{question}\n明天打算去哪里"
    assert build_chat_search_text(question, []) == question


async def test_a28_a31_candidate_capacity_association_and_independent_selection_limit(setup):
    configure, _ = setup
    env, _ = configure(limits={"max_returned_tokens": 30_000})
    ctx, _ = await write_round(env)
    invocation = handling_invocation(base_request(ctx), ctx)
    access = env.write.call_args.args[0]
    for index in range(40):
        await env.memory.write(access, fact(f"fact-{index}", f"公开汇报材料 {index}"))
    env.rerank.reset_mock()
    direct = await search(env, ctx, "周五答辩", 1, "none")
    extended = await search(env, ctx, "周五答辩", 1)
    assert [item.content_kind for item in direct.items] == ["user_turn"]
    assert [item.content_kind for item in extended.items] == ["user_turn", "character_turn"]
    five = await search(env, ctx, "周五答辩", 5, "none")
    forty = await search(env, ctx, "周五答辩", 40, "none")
    assert len(five.items) == 5
    assert len(forty.items) == 40
    assert five.items == forty.items[:5]
    for direct_batch in (five, forty):
        context_batch = await search(env, ctx, "周五答辩", len(direct_batch.items))
        assert context_batch.items[: len(direct_batch.items)] == direct_batch.items
        assert [item.content_kind for item in context_batch.items[len(direct_batch.items) :]] == ["character_turn"]
    env.rerank.assert_not_awaited()
    req = await env.batch(ctx, "还有哪些答辩准备需要做")
    await env.deliver(req, ctx)
    _, context, _ = last_selection(env)
    selected = await env.retrieval.select_memory(invocation, (forty,), context, MemoryBudget(2, 20_000))
    assert len(selected.items) == 2
    assert any(item.reason == "budget" for item in selected.excluded)
    for invalid in (None, 0, -1, 101, True, "5"):
        with pytest.raises(ValueError, match="max_candidates"):
            await search(env, ctx, "周五答辩", invalid)


@pytest.mark.parametrize("remove", [True, False])
@pytest.mark.parametrize("maximum", [1, 2])
async def test_a33_invalidated_direct_hit_keeps_only_independently_recalled_side(setup, remove, maximum):
    configure, _ = setup
    env, engine = configure(maximum=maximum)
    await write_round(env)
    ctx = await env.context()
    req = await env.batch(ctx, "周五答辩")
    snapshot = ctx.conversation.read()
    ctx.conversation._snapshot = replace(snapshot, entries=snapshot.entries[-1:])
    user_node = next(row for row in records(engine, contents) if row["content_kind"] == "user_turn")
    with engine.begin() as db:
        if remove:
            db.execute(delete(chunks).where(chunks.c.content_id == user_node["id"]))
            db.execute(delete(contents).where(contents.c.id == user_node["id"]))
        else:
            db.execute(update(contents).where(contents.c.id == user_node["id"]).values(subject_user_id="other-user"))
    await env.deliver(req, ctx)
    (batch,), _, _ = last_selection(env)
    if maximum == 1:
        assert [entry.content_kind for entry in batch.items] == ["user_turn"]
        assert selected_prompt(env) == []
        return
    assert [entry.content_kind for entry in batch.items] == ["user_turn", "character_turn"]
    [item] = selected_prompt(env)
    assert [material["text"] for material in item["materials"]] == list(SAY)
    assert not item["source_truncated"]


async def test_a33_omitted_association_marks_result_but_keeps_intact_item(setup):
    configure, _ = setup
    original, _ = configure(maximum=1)
    await write_round(original)
    limited, _ = configure(maximum=1, limits={"max_returned_nodes": 1})
    batch = await search(limited, await limited.context(), "周五答辩", 1)
    assert batch.truncated
    [item] = batch.items
    assert not item.truncated
    assert [material.text for material in item.materials] == list(QUESTION)


def _call_execution(context):
    return d.ExecutionContext(
        origin_request_id="request",
        execution_id=str(uuid4()),
        interaction_id=context.identity.interaction_id,
        current_interaction_revision=0,
        cancellation=d.CancellationToken(),
        interaction_context=context,
    )


async def _finish_call(env, maintenance, context, call_id, *, transcript, summary):
    terminal = CallTerminalFacts(
        call_id, CallOutcome.CONNECTED, CallEndReason.USER_HANGUP, 1000, datetime.now(timezone.utc)
    )
    snapshot = CallFinalSnapshot(terminal, (CallFinalTurn(1, transcript, CallReplyStatus.NOT_STARTED, None),), 0)
    calls = env.database.call_sessions
    now = terminal.ended_at
    calls.create_if_absent(
        CallSessionRecord(
            call_id,
            "call-request",
            USER,
            CHARACTER,
            CallState.ENDED,
            now,
            now,
            now,
            outcome=terminal.outcome,
            end_reason=terminal.end_reason,
            active_duration_ms=1000,
            ended_at=now,
        )
    )
    model = SimpleNamespace(generate_response=AsyncMock(return_value=summary))
    finalizer = FinalizeCallHandler(CHARACTER, maintenance, make_call_summary({CHARACTER: model}))
    result = await finalizer.realize(
        d.FinalizeCall(action_id="ending", user_id=USER, final_snapshot=snapshot), _call_execution(context), None
    )
    assert result.value.maintenance_succeeded and result.value.maintenance_turn_seq == 1
    assert transcript in "\n".join(model.generate_response.call_args.kwargs["completed_turns"])
    history = CallHistory(call_sessions=calls, conversation_service=env.database.conversation_service)
    await history.save(snapshot, result=result.value)


async def test_a12_a17_call_only_reads_rounds_and_maintenance_progress_does_not_drive_index(setup):
    configure, embeddings = setup
    env, engine = configure()
    chat, _ = await write_round(env)
    other_id = "user-2"
    with env.database.open_sql_session() as sql:
        sql.add(User(uuid=other_id, username=other_id, password="test"))
        sql.commit()
    factory = ContextFactory(character_id=CHARACTER, database=env.database.conversation_service, memory=env.memory)
    call_id, other_call = uuid4(), uuid4()
    owner = await factory.create(str(call_id), user_id=USER, mode=ConversationMode.CALL, requested_at=datetime.now())
    other = await factory.create(
        str(other_call), user_id=other_id, mode=ConversationMode.CALL, requested_at=datetime.now()
    )
    lookup = LookupCallMemoryHandler(env.retrieval)
    action = d.LookupCallMemory(action_id="lookup", response_id="r", tool_call_id="tool", query=QUESTION[0])
    maintenance = CognitiveMaintenanceSkill(
        {}, llm_service=None, memory=env.memory, batches=env.database.call_maintenance_batches
    )
    transcript, summary = "只在通话中说过的紫色灯塔约定", "通话概要提到琥珀交通卡"
    try:
        result = await lookup.realize(action, _call_execution(owner), None)
        assert {hit.content for hit in result.value.hits} == {"\n".join(QUESTION), "\n".join(SAY)}
        result = await lookup.realize(action, _call_execution(other), None)
        assert not result.value.hits
        await _finish_call(env, maintenance, owner, call_id, transcript=transcript, summary=summary)
    finally:
        await owner.close()
        await other.close()
        await chat.close()

    with env.database.open_sql_session() as sql:
        row = sql.query(Conversation).filter_by(user_id=USER, type="call").one()
        assert json.loads(row.meta_data)["summary"] == summary
        assert sql.query(AgentMemoryRecord).count() == 0
    assert len(records(engine, contents)) == 2

    pending_chat = await factory.create(str(uuid4()), user_id=USER, mode=ConversationMode.CHAT)
    try:
        request = await env.batch(pending_chat, "待恢复的聊天轮次")
        embeddings.failure = RuntimeError("index temporarily unavailable")
        with pytest.raises(RuntimeError, match="index temporarily unavailable"):
            await env.deliver(request, pending_chat)
        assert env.rounds.get_round(request.request_id).memory_write_state == "pending"
        report = await maintenance.maintain(
            handling_invocation(base_request(pending_chat), pending_chat),
            request=MaintenanceRequest(d.MaintenanceReason.INTERACTION_ENDING, pending_chat),
        )
        assert report.status is d.MaintenanceStatus.COMPLETED
        assert env.rounds.get_round(request.request_id).memory_write_state == "pending"
    finally:
        embeddings.failure = None
        await pending_chat.close()
    reopened, engine = configure()
    await reopened.workflow.recover_pending_memory_writes(CHARACTER)
    assert reopened.rounds.get_round(request.request_id).memory_write_state == "written"
    assert len(records(engine, contents)) == 4
    check = await reopened.context()
    try:
        for value in (transcript, summary):
            assert value not in repr(records(engine, contents))
            assert all(value not in hit for hit in texts(await search(reopened, check, value, 10)))
    finally:
        await check.close()


@pytest.fixture
def recall_clock(monkeypatch):
    original = base_request
    now = datetime(2026, 11, 26, 16, 30, tzinfo=timezone.utc)

    def fixed_request(context):
        req = original(context)
        return replace(req, interaction=replace(req.interaction, now=now, timezone=ZoneInfo("Asia/Shanghai")))

    monkeypatch.setitem(globals(), "base_request", fixed_request)
    return now


@pytest.mark.parametrize(
    ("question", "stored"),
    (
        ("今天下午排到我去档案室待半天", "档案室的钥匙在门卫处。"),
        ("明天打算去花店", "花店周五下午营业。"),
        ("复查是11月26号吧", "复查预约在11月26号。"),
        ("你记得复查是11月26号吗", "复查预约在11月26号。"),
        ("昨天之前聊过什么复查安排？", "复查要带上检查报告。"),
        ("昨天以前聊过什么复查安排？", "复查要带上检查报告。"),
        ("昨天前聊过什么复查安排？", "复查要带上检查报告。"),
        ("截至昨天我们聊过哪些复查安排？", "复查要带上检查报告。"),
        ("我昨天收到了复查通知，现在要带哪些材料？", "复查要带检查报告和转诊单。"),
        ("我昨天收到了复查通知，帮我回忆一下复查要带的材料。", "复查要带检查报告和转诊单。"),
        ("昨天是复查日，之前聊过什么复查安排", "复查要带上检查报告。"),
        ("昨天和今天聊过什么复查安排", "复查要带上检查报告。"),
        ("11月31号聊过哪些档案室钥匙的事？", "档案室的钥匙在门卫处。"),
        ("2026年11月28日发生了什么", "档案室的钥匙在门卫处。"),
    ),
)
async def test_unqualified_dates_leave_older_history_available(setup, recall_clock, question, stored):
    configure, _ = setup
    env, _ = configure()
    await _write_dated_chat_fact(env, "older-history", stored, recall_clock - timedelta(days=3))
    ctx = await env.context()
    try:
        request = await env.batch(ctx, question)
        query = env.search.call_args.kwargs["query"]
        assert query.text == question and query.date_from is None and query.date_to is None

        await env.deliver(request, ctx)
        assert stored in env.model.prompts[-1]["extra_knowledge"]
    finally:
        await ctx.close()


@pytest.mark.parametrize(
    ("question", "day"),
    (
        ("昨天我们聊过什么复查安排", date(2026, 11, 26)),
        ("昨天，我们聊了什么？", date(2026, 11, 26)),
        ("昨天聊过的复查安排是什么", date(2026, 11, 26)),
        ("昨天你跟我聊了什么复查安排？", date(2026, 11, 26)),
        ("昨天你都跟我聊了些什么？", date(2026, 11, 26)),
        ("昨天你又跟我说过什么？", date(2026, 11, 26)),
        ("2026.11.26发生了什么", date(2026, 11, 26)),
        ("今天记得什么？", date(2026, 11, 27)),
    ),
)
async def test_explicit_history_question_recalls_only_the_requested_local_day(setup, recall_clock, question, day):
    configure, _ = setup
    env, _ = configure()
    hospital = "聊过复查安排，记得去中心医院。"
    report = "聊过复查安排，记得带纸质报告。"
    await _write_dated_chat_fact(env, "hospital", hospital, recall_clock - timedelta(hours=1))
    await _write_dated_chat_fact(env, "report", report, recall_clock)
    ctx = await env.context()
    try:
        request = await env.batch(ctx, question)
        query = env.search.call_args.kwargs["query"]
        assert query.date_from == query.date_to == day

        await env.deliver(request, ctx)
        materials = env.model.prompts[-1]["extra_knowledge"]
        expected, excluded = (report, hospital) if day.day == 27 else (hospital, report)
        assert expected in materials and excluded not in materials
    finally:
        await ctx.close()


async def test_pure_continuation_keeps_two_natural_history_questions_without_inheriting_their_dates(
    setup, recall_clock
):
    configure, _ = setup
    env, _ = configure()
    first = "昨天你跟我聊了什么复查安排？"
    second = "昨天你都跟我聊了些什么？"
    followup = "那后来呢"
    ctx = await env.context()
    try:
        await env.batch(ctx, "更早的用户问题", first, second, followup)
        queries = tuple(call.kwargs["query"] for call in env.search.await_args_list[-3:])
        assert tuple(query.text for query in queries) == (first, second, f"{followup}\n{first}\n{second}")
        assert tuple((query.date_from, query.date_to) for query in queries) == (
            (date(2026, 11, 26),) * 2,
            (date(2026, 11, 26),) * 2,
            (None, None),
        )
    finally:
        await ctx.close()


@pytest.mark.parametrize("switch", ["昨天书店买了什么？", "前天在那里停了多久？", "新华书店买了什么？"])
async def test_followup_can_reselect_duration_until_topic_changes_but_not_after_reconnect(setup, recall_clock, switch):
    configure, _ = setup
    env, _ = configure()
    when = recall_clock - timedelta(hours=1)
    visit = walk_material("flower", "春晓花店\n停留54分钟，买了桂花", when)
    await env.memory.write(MemoryAccess(CHARACTER, USER), citywalk_input("flower", "flower", visit, when=when))
    ctx = await env.context()
    try:
        await env.deliver(await env.batch(ctx, "昨天花店买了什么？"), ctx)
        assert "停留54分钟" in env.model.prompts[-1]["extra_knowledge"]
        env.search.return_value = MemoryCandidates(())
        # 切换地点的请求在交付前被打断，不能清掉已完成回复的记忆。
        interrupted = await env.batch(ctx, "昨天书店买了什么？")

        async def cancel_at_reply(plan):
            if any(isinstance(action, d.Say) for action in plan.actions):
                interrupted.cancellation.cancel(d.CancellationReason.SUPERSEDED)
            return acknowledge(plan)

        with pytest.raises(_DeliveryCancelled):
            await env.deliver(interrupted, ctx, cancel_at_reply)
        for followup in ("在那里停了多久？", "在那里买了什么？"):
            await env.deliver(await env.batch(ctx, followup), ctx)
            assert env.model.prompts[-1]["extra_knowledge"].count("停留54分钟") == 1

        other = await env.context()
        try:
            await env.deliver(await env.batch(other, "在那里停了多久？"), other)
            assert "停留54分钟" not in env.model.prompts[-1]["extra_knowledge"]
        finally:
            await other.close()
        await env.deliver(await env.batch(ctx, switch), ctx)
        assert "停留54分钟" not in env.model.prompts[-1]["extra_knowledge"]
        await env.deliver(await env.batch(ctx, "在那里停了多久？"), ctx)
        assert "停留54分钟" not in env.model.prompts[-1]["extra_knowledge"]
    finally:
        await ctx.close()


@pytest.mark.parametrize("question", ("花店昨天买了什么？", "在花店，昨天买了什么？", "花店，昨天买了什么？"))
async def test_citywalk_detail_with_place_before_date_isolates_the_matching_walk(setup, recall_clock, question):
    configure, _ = setup
    env, _ = configure()
    when = recall_clock - timedelta(hours=1)
    access = MemoryAccess(CHARACTER, USER)
    flower_text, book_text = "春晓花店\n买了浅黄桂花", "新华书店\n买了绘本"
    flower = await env.memory.write(
        access, citywalk_input("flower", "flower", walk_material("flower", flower_text, when), when=when)
    )
    await env.memory.write(access, citywalk_input("book", "book", walk_material("book", book_text, when), when=when))
    ctx = await env.context()
    try:
        request = await env.batch(ctx, question)
        query = env.search.call_args.kwargs["query"]
        assert query.text == question and query.date_from == query.date_to == date(2026, 11, 26)
        assert query.object_ref == flower.object_ref

        await env.deliver(request, ctx)
        materials = env.model.prompts[-1]["extra_knowledge"]
        assert "买了浅黄桂花" in materials and "买了绘本" not in materials
    finally:
        await ctx.close()


@pytest.mark.parametrize("question", ("明天打算去花店买花", "今天打算去花店买花", "今天打算聊聊花店买了什么"))
async def test_flower_shop_plan_does_not_locate_a_citywalk(setup, recall_clock, question):
    configure, _ = setup
    env, _ = configure()
    when = recall_clock - timedelta(days=2)
    observation = "花店\n买了浅黄桂花"
    access = MemoryAccess(CHARACTER, USER)
    await env.memory.write(
        access, citywalk_input("flower", "flower", walk_material("flower", observation, when), when=when)
    )
    locate = env.retrieval.locate_citywalk = AsyncMock(wraps=env.retrieval.locate_citywalk)
    ctx = await env.context()
    try:
        request = await env.batch(ctx, question)
        query = env.search.call_args.kwargs["query"]
        assert query.text == question and query.date_from is None and query.date_to is None

        await env.deliver(request, ctx)
        locate.assert_not_awaited()
        assert "买了浅黄桂花" in env.model.prompts[-1]["extra_knowledge"]
    finally:
        await ctx.close()


async def test_a08_chat_date_is_current_only_and_complete_experience_uses_one_batch(setup, monkeypatch):
    configure, _ = setup
    env, _ = configure()
    original = base_request
    now = datetime(2026, 9, 6, 16, 30, tzinfo=timezone.utc)

    def fixed_request(context):
        req = original(context)
        return replace(req, interaction=replace(req.interaction, now=now, timezone=ZoneInfo("Asia/Shanghai")))

    monkeypatch.setitem(globals(), "base_request", fixed_request)
    yesterday = datetime(2026, 9, 6, 1, tzinfo=timezone.utc)
    access = MemoryAccess(CHARACTER, USER)
    flower_text = "花店\n买了浅黄桂花"
    next_stop = "咖啡馆\n喝了拿铁"
    flower = await env.memory.write(
        access,
        citywalk_input(
            "flower",
            "flower",
            walk_material("flower", flower_text, yesterday),
            walk_material("coffee", next_stop, yesterday.replace(hour=2)),
            when=yesterday,
        ),
    )
    await env.memory.write(
        access,
        citywalk_input(
            "book",
            "book",
            walk_material("book", "书店\n买了绘本", yesterday),
            when=yesterday,
        ),
    )
    await env.memory.write(
        access,
        citywalk_input(
            "today",
            "today",
            walk_material("today", "面包房\n买了面包", now),
            when=now,
        ),
    )
    ctx = await env.context()
    question = await env.batch(ctx, "昨天花店买了什么")
    await env.deliver(question, ctx)
    reply_materials = env.model.prompts[-1]["extra_knowledge"]
    assert "买了浅黄桂花" in reply_materials
    assert "买了绘本" not in reply_materials

    await env.batch(ctx, "今天早上见到了什么", "2026年9月5日发生了什么", "那后来呢")
    queries = [call.kwargs["query"] for call in env.search.await_args_list]
    assert [(item.date_from, item.date_to) for item in queries] == [
        (date(2026, 9, 6),) * 2,
        (date(2026, 9, 7),) * 2,
        (date(2026, 9, 5),) * 2,
        (None, None),
    ]
    assert queries[0].text == "昨天花店买了什么"
    assert "今天早上见到了什么" in queries[-1].text
    assert "2026年9月5日发生了什么" in queries[-1].text
    env.search.reset_mock()
    env.select.reset_mock()
    req = await env.batch(ctx, "昨天还有什么", "请从头到尾讲讲昨天花店那次漫步的完整经历")
    await env.deliver(req, ctx)
    reads = [call.kwargs for call in env.search.await_args_list if call.kwargs["association"] == "complete_object"]
    assert len(reads) == 1
    assert reads[0]["query"].object_ref == flower.object_ref
    assert reads[0]["max_candidates"] is None
    assert reads[0]["query"].text == "" and reads[0]["query"].date_from is None
    env.select.assert_awaited_once()
    batches = env.select.call_args.args[1]
    assert len(batches) == 1
    assert texts(batches[0]) == [flower_text, next_stop]


@pytest.mark.parametrize(
    ("question", "places", "expected", "notice"),
    [
        ("请讲讲春晓花店那次漫步的完整经历", ("春晓花店", "新华书店"), "春晓花店", None),
        ("请讲讲花店那次漫步的完整经历", ("春晓花店", "新华书店"), "春晓花店", None),
        ("请讲讲花店那次漫步的完整经历", ("春晓花店", "四季花店"), None, "请询问用户具体地点或日期"),
        ("请讲讲花店那次漫步的完整经历", ("新华书店",), None, "没有找到符合所提地点或日期的城市漫步"),
        ("请讲讲花店那次的完整经历", ("新华书店",), None, "没有找到符合所提地点或日期的城市漫步"),
        ("讲讲昨天的完整漫步经历", ("新华书店",), "新华书店", None),
    ],
)
async def test_complete_citywalk_matches_place_or_asks_for_clarification(setup, question, places, expected, notice):
    configure, _ = setup
    env, _ = configure()
    ctx = await env.context()
    when = datetime(2026, 9, 5, 12, tzinfo=timezone.utc)
    refs = {}
    for place in places:
        saved = await env.memory.write(
            MemoryAccess(CHARACTER, USER),
            citywalk_input(place, place, walk_material(place, f"{place}\n在此购买了纪念品", when), when=when),
        )
        refs[place] = saved.object_ref

    req = await env.batch(ctx, question)
    await env.deliver(req, ctx)
    assert all(call.kwargs["association"] == "complete_object" for call in env.search.await_args_list)
    reads = [call.kwargs["query"] for call in env.search.await_args_list]
    materials = env.model.prompts[-1]["extra_knowledge"]
    if notice:
        assert reads == []
        assert notice in materials and "在此购买了纪念品" not in materials
        env.select.assert_not_awaited()
    else:
        assert [query.object_ref for query in reads] == [refs[expected]]
        assert expected in materials and "在此购买了纪念品" in materials


async def test_committed_dynamic_reply_survives_embedding_failure_and_recovers_once(setup):
    """发布已提交时返回效果，重启恢复同一个回复及其直接父关系。"""
    configure, embeddings = setup
    env, engine = configure()
    store = env.database.dynamic_store
    ok, _, post = store.create_dynamic(
        author_type="agent", author_id=CHARACTER, visibility="global", content="周末想看一次展"
    )
    assert ok
    ok, _, parent = store.create_dynamic_comment(
        dynamic_id=post["id"], owner_user_id=USER, author_type="user", author_id=USER, content="一起去南京博物院"
    )
    assert ok
    before = await env.context()
    invocation = handling_invocation(base_request(before), before)
    await env.workflow.writer.write_dynamic(invocation, "comment", parent["id"])
    await before.close()
    skill = DynamicSkill(
        {},
        llm_service=None,
        database=env.database,
        narratives={},
        memory=env.memory,
        index_publication=env.workflow.writer.index_published_dynamic,
    )
    action = d.ReplyDynamic(
        action_id="reply",
        body="好，我们约好啦",
        target=d.DynamicReplyTarget(dynamic_id=post["id"], parent_comment_id=parent["id"]),
        owner_user_id=USER,
    )
    handler = ReplyDynamicHandler(CHARACTER, skill)
    execution = d.ExecutionContext(
        origin_request_id="request",
        execution_id="publish",
        interaction_id="world",
        current_interaction_revision=0,
        cancellation=d.CancellationToken(),
    )
    embeddings.failure = RuntimeError("embedding unavailable after publish")
    first = await handler.realize(action, execution, None)
    assert first.irreversible_effect_committed
    assert first.effect_ref.kind is d.EffectKind.DYNAMIC_COMMENT
    comment_id = first.effect_ref.effect_id
    assert store.read_memory_status("comment", comment_id) == "pending"
    assert (await handler.realize(action, execution, None)).effect_ref == first.effect_ref
    assert len(records(engine, contents)) == 3

    embeddings.failure = None
    restarted, _ = configure()
    await restarted.workflow.writer.recover_dynamic_writes(CHARACTER)
    await restarted.workflow.writer.recover_dynamic_writes(CHARACTER)
    assert store.read_memory_status("comment", comment_id) == "written"
    with env.database.open_sql_session() as db:
        assert db.query(DynamicComment).filter_by(author_type="agent", parent_comment_id=parent["id"]).count() == 1
    nodes = {node["content"]: node for node in records(engine, contents)}
    assert nodes[action.body]["reply_to_content_id"] == nodes[parent["content"]]["id"]
    assert len(nodes) == 3


async def test_chat_and_call_reuse_recheck_dynamic_permissions(setup):
    configure, _ = setup
    env, _ = configure()
    store = env.database.dynamic_store
    ok, _, post = store.create_dynamic(
        author_type="agent", author_id=CHARACTER, visibility="global", content="周末一起去看展"
    )
    assert ok
    ok, _, comment = store.create_dynamic_comment(
        dynamic_id=post["id"], owner_user_id=USER, author_type="user", author_id=USER, content="南京博物院"
    )
    assert ok
    ctx = await env.context()
    try:
        invocation = handling_invocation(base_request(ctx), ctx)
        await env.workflow.writer.write_dynamic(invocation, "comment", comment["id"])
        batches = (await search(env, ctx, "南京博物院", 1),)
        assert texts(batches[0]) == [comment["content"], post["content"]]
        selection = MemorySelectionContext("回复博物馆计划", (), (), "")
        selected = await env.memory.select(MemoryAccess(CHARACTER, USER), batches, selection, env.workflow.budget)
        ctx.call_memory.remember_selection(batches[0], selected)
        await env.deliver(await env.batch(ctx, "聊聊南京博物院的动态"), ctx)
        assert comment["content"] in env.model.prompts[-1]["extra_knowledge"]
        pending_reply = await env.batch(ctx, "周末去哪个博物院？")
        with env.database.open_sql_session() as db:
            db.get(DynamicComment, comment["id"]).status = "deleted"
            db.commit()
        await env.deliver(pending_reply, ctx)
        reply_materials = env.model.prompts[-1]["extra_knowledge"]
        assert post["content"] in reply_materials and comment["content"] not in reply_materials
        lookup = LookupCallMemoryHandler(env.retrieval)
        background = await lookup.reverify(ctx)
        assert post["content"] in " ".join(background) and comment["content"] not in " ".join(background)
        assert len(ctx.call_memory.snapshot()) == 1
        with env.database.open_sql_session() as db:
            db.get(DynamicPost, post["id"]).status = "deleted"
            db.commit()
        assert await lookup.reverify(ctx) == []
        assert not ctx.call_memory.snapshot()
        env.search.return_value = MemoryCandidates(())
        await env.deliver(await env.batch(ctx, "那条动态还说了什么？"), ctx)
        assert post["content"] not in env.model.prompts[-1]["extra_knowledge"]
    finally:
        await ctx.close()


@pytest.mark.parametrize("memory_limit", [20_000, 1])
async def test_song_knowledge_and_playable_resources_are_independent(setup, tmp_path, memory_limit):
    from support.skill_support import invocation

    from tests.integration.agent.test_contextual_song_selection import EmotionModels, singing, write_song
    from tests.integration.agent.test_song_knowledge_acceptance import discovered
    from tests.integration.agent.test_topic_reply_pipeline import pipeline, structured

    configure, _ = setup
    env, _ = configure(budget=MemoryBudget(10, memory_limit))
    fact = discovered()
    lyric = "晨光穿过明亮的窗台"
    fact = replace(fact, candidate=replace(fact.candidate, lyrics=lyric))
    await env.workflow.writer.write_song(invocation(user_id=None), fact)

    write_song(tmp_path, "已学会的歌曲", ["温柔"])
    songs = singing(tmp_path, EmotionModels())
    skills, _, prompts = pipeline(songs, "[开心]这句歌词让我想起清晨。", choice=1)
    env.chat = ChatReplyHandler(replace(skills, memory=env.workflow), buffer=env.chat._buffer)
    ctx = await env.context()
    req = await env.batch(ctx, f"聊聊这句歌词：{lyric}")
    await env.deliver(req, ctx)
    assert (lyric in prompts[0]["extra_knowledge"]) is (memory_limit > 1)
    assert prompts[0]["singing_context"] == ""

    song_uuid = str(uuid5(NAMESPACE_URL, 'song:["vcpedia", "新歌"]'))
    result = structured({"kind": "sing", "song_id": song_uuid})
    skills, _, prompts = pipeline(songs, result)
    env.chat = ChatReplyHandler(replace(skills, memory=env.workflow), buffer=env.chat._buffer)
    req = await env.batch(ctx, "请唱刚才歌词里的歌曲")
    delivered = []

    async def capture(plan):
        delivered.extend(plan.actions)
        return acknowledge(plan)

    await env.deliver(req, ctx, capture)
    assert [type(a) for a in delivered if isinstance(a, (d.Say, d.Sing, d.RequestSongLearning))] == [d.Say]
    assert json.loads(prompts[0]["singing_context"])["resolution"]["kind"] == "singing_unavailable"
    assert not any(isinstance(entry.content, SongContent) for entry in ctx.conversation.read().entries)


async def test_singing_reply_freezes_formal_text_and_song_for_recovery(setup, tmp_path):
    from tests.integration.agent.test_contextual_song_selection import EmotionModels, singing, write_song
    from tests.integration.agent.test_topic_reply_pipeline import pipeline, structured

    configure, embeddings = setup
    env, _ = configure()
    write_song(tmp_path, "歌曲甲", [])
    songs = singing(tmp_path, EmotionModels())
    skills, _, _ = pipeline(songs, structured({"kind": "sing", "song_id": "歌曲甲"}))
    env.chat = ChatReplyHandler(replace(skills, memory=env.workflow), buffer=env.chat._buffer)
    ctx = await env.context()
    req = await env.batch(ctx, "请唱歌曲甲副歌")
    delivered = []

    async def capture(plan):
        delivered.extend(plan.actions)
        return acknowledge(plan)

    embeddings.failure = RuntimeError("index pending")
    with pytest.raises(RuntimeError, match="index pending"):
        await env.deliver(req, ctx, capture)
    assert [type(action) for action in delivered] == [d.StartThinking, d.Say, d.Sing]
    state = env.rounds.get_round(req.request_id)
    assert (state.status, state.memory_write_state) == ("completed", "pending")
    assert [entry.content.text for entry in ctx.conversation.read().entries] == [
        "请唱歌曲甲副歌",
        "好的。（挥手）",
        "唱了《歌曲甲》\n歌曲甲歌词",
    ]
    frozen = env.write.call_args.args[1]
    embeddings.failure = None
    restarted, _ = configure()
    await restarted.workflow.recover_pending_memory_writes(CHARACTER)
    await restarted.workflow.recover_pending_memory_writes(CHARACTER)
    restarted.write.assert_awaited_once()
    assert restarted.write.call_args.args[1] == frozen
    assert not restarted.model.prompts


async def test_rerank_uses_two_completed_rounds_and_preserves_full_history_for_reply_and_exclusion(setup):
    configure, _ = setup
    env, _ = configure()
    ctx, _ = await write_round(env)
    access = env.write.call_args.args[0]
    await env.memory.write(access, fact("fresh", "答辩额外材料"))
    for text in ("第二轮答辩", "第三轮答辩"):
        await env.deliver(await env.batch(ctx, text, "继续"), ctx)
    req = await env.batch(ctx, "答辩额外材料", "本轮问题")
    before = ctx.conversation.read().entries
    await env.deliver(req, ctx)
    query_body = json.loads(env.rerank.call_args.args[0])
    assert query_body["reply_text"] == "答辩额外材料\n本轮问题"
    assert [m["text"] for m in query_body["recent_materials"]] == [
        "第二轮答辩",
        "继续",
        *SAY,
        "第三轮答辩",
        "继续",
        *SAY,
    ]
    _, context, _ = last_selection(env)
    assert [ref.record_id for ref in context.present_source_refs] == [e.entry_id for e in before]
    assert QUESTION[0] in env.model.prompts[-1]["conversation_history"]
    assert all(m["text"] not in QUESTION for item in selected_prompt(env) for m in item["materials"])
