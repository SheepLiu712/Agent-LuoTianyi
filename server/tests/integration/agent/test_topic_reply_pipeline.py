"""由批次决策、真实回复解析、曲库复核与行动构造验证点歌边界。"""

import asyncio
import json
from dataclasses import replace
from datetime import datetime
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import AsyncMock, Mock

import pytest
from support.reply_capabilities import offline_selection_config
from support.reply_skill import make_reply_skill
from support.routing_support import Sink, request
from support.skill_support import invocation

import src.domain.agent as d
from src.agent import Agent
from src.agent.context import ConversationEntry, SongContent, UserContextSnapshot
from src.agent.handlers.reply_skills import ReplySkills
from src.agent.handlers.stimulus.chat import ChatReplyHandler
from src.agent.handlers.stimulus.proactive_speech import ProactiveSpeechHandler
from src.agent.handlers.stimulus.router import StimulusRouter
from src.agent.skills.cognitive.singing_decision import SingingDecisionSkill
from src.agent.skills.cognitive.singing_planner import SingingPlanner
from src.agent.skills.expression.singing import EmptySongAudioError, SingingSkill
from src.infrastructure.models.llm.prompts import PromptTemplate
from tests.integration.agent.test_contextual_song_selection import EmotionModels, singing, write_song
from tests.integration.agent.test_streaming_reply import CharacterStream, generator, module


def structured(decision):
    return json.dumps(decision, ensure_ascii=False)


def template(name):
    path = Path(__file__).resolve().parents[3] / f"res/agent/prompts/{name}.json"
    return PromptTemplate("\n".join(json.loads(path.read_text(encoding="utf-8"))["template"]))


def pipeline(songs, response, *, choice=0, before_planning=None, before_reply=None):
    calls = []
    choose = AsyncMock(return_value=choice)
    resource = generator(SimpleNamespace(default_parameters={}))

    async def reply(**kwargs):
        calls.append(kwargs)
        if before_reply is not None:
            await before_reply()
        if choice in (1, 2):
            return response
        sing = json.loads(kwargs["singing_context"])["resolution"]["kind"] == "sing"
        return "[开心]好的。（挥手）" + ("\n<sing/>" if sing else "")

    async def select(**kwargs):
        if before_planning is not None:
            await before_planning()
        return response

    resource.llm = SimpleNamespace(
        generate_response=reply,
        prompt_template=template("topic_reply_prompt"),
        llm_client=SimpleNamespace(get_interface_info=lambda: {"model": "offline"}),
    )
    selection_model = SimpleNamespace(
        generate_response=AsyncMock(side_effect=select),
        prompt_template=template("singing_selection_prompt"),
        params={},
    )
    planner = SingingPlanner(
        offline_selection_config(),
        llm_service=SimpleNamespace(register_llm_module=lambda *args: selection_model),
        singing=songs,
    )
    skills = ReplySkills(
        SingingDecisionSkill(SimpleNamespace(choose=choose)), songs, make_reply_skill({"luotianyi": resource}), planner
    )
    return skills, choose, calls


class Conversation:
    def __init__(self, entries=()):
        self.entries = list(entries)

    def read(self):
        return SimpleNamespace(summary=SimpleNamespace(text="以前讨论过歌曲"), entries=tuple(self.entries))

    async def append(self, entries):
        self.entries.extend(entries)


def context(entries=()):
    return SimpleNamespace(
        identity=SimpleNamespace(character_id="luotianyi", user_id="u", interaction_id="i"),
        conversation=Conversation(entries),
        user=SimpleNamespace(read=UserContextSnapshot, current=AsyncMock(side_effect=UserContextSnapshot)),
    )


async def run_handler(skills, *, texts=("请唱歌曲甲副歌",), proactive=False, cancellation=None, entries=(), sink=None):
    req = request()
    req = replace(
        req,
        cancellation=cancellation or req.cancellation,
        prepared_inputs=tuple(
            d.PreprocessedInput(stimulus_id=stimulus_id, text=text) for stimulus_id, text in zip(("m2", "m1"), texts)
        ),
    )
    handler = ChatReplyHandler(skills)
    if proactive:
        stimulus = d.ProactiveSpeechDue(
            stimulus_id="proactive",
            schema_version=1,
            occurred_at=req.interaction.now,
            source=d.StimulusSource.AGENT,
            target_character_ids=("luotianyi",),
            user_id="u",
            ephemeral=True,
            generation=1,
        )
        req = replace(
            req, stimulus=stimulus, prepared_inputs=(), interaction=replace(req.interaction, pending_stimuli=())
        )
        handler = ProactiveSpeechHandler(skills=skills, events=SimpleNamespace(list_due=lambda **kwargs: ()))
    agent = Agent(character_id="luotianyi", stimulus_router=StimulusRouter([(req.stimulus.kind, handler)]))
    sink = sink or Sink()
    ctx = context(entries)
    report = await agent.handle_stimulus(req, sink, context=ctx)
    actions = [
        action
        for plan in sink.values
        for action in plan.actions
        if isinstance(action, (d.Say, d.Sing, d.RequestSongLearning))
    ]
    return report.request_status, actions, ctx.conversation.entries


@pytest.fixture
def library(tmp_path):
    write_song(tmp_path, "歌曲甲", ["积极"])
    write_song(tmp_path, "歌曲乙", ["伤感"], segment="主歌")
    return singing(tmp_path, EmotionModels())


@pytest.mark.parametrize("texts", [("聊聊歌曲甲",), ("不要唱",), ("请唱", "算了别唱"), ("他说“唱一首”",)])
async def test_ordinary_chat_does_not_read_the_catalog_or_invoke_the_planner(library, texts, monkeypatch):
    catalog = Mock(side_effect=AssertionError("普通聊天不应访问曲库"))
    monkeypatch.setattr(library, "catalog", catalog)
    skills, choose, calls = pipeline(library, "[开心]可以聊聊。\n[sing]歌曲甲\n[RequestSongLearning]陌生歌", choice=1)
    status, actions, entries = await run_handler(skills, texts=texts)
    assert status == d.HandlingRequestStatus.COMPLETED
    assert len(actions) == len(entries) == 1 and isinstance(actions[0], d.Say)
    assert actions[0].content == "可以聊聊。"
    choose.assert_awaited_once()
    assert json.loads(choose.call_args.args[0])["current_user_input"] == "\n".join(texts)
    assert calls[0]["singing_context"] == ""
    catalog.assert_not_called()
    skills.singing_planner._module.generate_response.assert_not_awaited()


async def test_capability_reply_receives_only_display_fields(tmp_path):
    write_song(tmp_path, "歌曲甲", ["积极"], description="轻快舞曲")
    write_song(tmp_path, "歌曲乙", ["伤感"], description="关于离别")
    songs = singing(tmp_path, EmotionModels())
    skills, _, calls = pipeline(
        songs, "[中性]歌曲乙比较伤感。（[sing]歌曲乙）\n[RequestSongLearning]未知歌曲", choice=2
    )
    status, actions, entries = await run_handler(skills, texts=("你会唱哪些伤感的歌？先别唱",))
    assert status == d.HandlingRequestStatus.COMPLETED
    assert len(actions) == len(entries) == 1 and isinstance(actions[0], d.Say)
    assert actions[0].content == entries[0].content.text == "歌曲乙比较伤感。"
    assert json.loads(calls[0]["singing_context"]) == {
        "capability_catalog": [
            {"title": "歌曲乙", "description": "关于离别", "emotion_tags": ["伤感"]},
            {"title": "歌曲甲", "description": "轻快舞曲", "emotion_tags": ["积极"]},
        ],
    }
    skills.singing_planner._module.generate_response.assert_not_awaited()
    assert not (tmp_path / "metadata.json").exists()


async def test_proactive_is_text_only_even_with_a_model_action(library):
    skills, choose, calls = pipeline(library, "[开心]日程提醒。\n[sing]歌曲甲", choice=1)
    status, actions, entries = await run_handler(skills, proactive=True)
    assert status == d.HandlingRequestStatus.COMPLETED
    assert len(actions) == len(entries) == 1 and isinstance(actions[0], d.Say)
    assert calls[0]["singing_context"] == ""
    choose.assert_not_awaited()


@pytest.mark.parametrize("choice", [0, 3])
async def test_immediate_request_uses_one_snapshot_and_passes_only_resolution(library, monkeypatch, choice):
    catalog = Mock(wraps=library.catalog)
    monkeypatch.setattr(library, "catalog", catalog)
    skills, choose, calls = pipeline(library, structured({"kind": "sing", "song_id": "歌曲甲"}), choice=choice)
    recent = ConversationEntry("past", datetime.now(), "agent", SongContent("唱过", "歌曲甲", "副歌"))
    texts = ("想听积极一点的", "你会唱哪些？挑一首唱给我听" if choice == 3 else "挑一首唱给我听")
    status, actions, entries = await run_handler(skills, texts=texts, entries=(recent,))
    assert status == d.HandlingRequestStatus.COMPLETED
    first, song = actions
    assert isinstance(first, d.Say) and first.sound_content == "好的。"
    assert isinstance(song, d.Sing) and (song.song_id, song.segment_id) == ("歌曲甲", "副歌")
    assert entries[-1].content == SongContent("唱了《歌曲甲》\n歌曲甲歌词", "歌曲甲", "副歌")
    choose.assert_awaited_once()
    catalog.assert_called_once()
    select = skills.singing_planner._module.generate_response
    select.assert_awaited_once()
    planning = json.loads(select.call_args.kwargs["planning_context"])
    assert planning["current_user_input"] == calls[0]["reply_topic"] == "\n".join(texts)
    assert planning["recent_context"].endswith("唱过") and planning["recent_song_titles"] == ["歌曲甲"]
    assert {row["song_id"] for row in planning["catalog"]} == {"歌曲甲", "歌曲乙"}
    assert all(set(row) == {"song_id", "title", "description", "emotion_tags"} for row in planning["catalog"])
    facts = json.loads(calls[0]["singing_context"])
    assert set(facts) == {"resolution"}
    assert facts["resolution"] == {"kind": "sing", "title": "歌曲甲"}
    assert "歌曲乙" not in calls[0]["singing_context"]


async def test_unknown_song_learning_reports_wishlist_without_writing(library, tmp_path):
    decision = structured({"kind": "request_learning", "song_name": "未知歌曲"})
    skills, _, calls = pipeline(library, decision)
    status, actions, entries = await run_handler(skills, texts=("请唱未知歌曲",))
    assert status == d.HandlingRequestStatus.COMPLETED
    say, learning = actions
    assert isinstance(say, d.Say) and isinstance(learning, d.RequestSongLearning)
    assert len(entries) == 1 and learning.song_id == "未知歌曲"
    assert json.loads(calls[0]["singing_context"])["resolution"]["already_wished"] is False
    assert not (tmp_path / "metadata.json").exists()
    tasks = library.learning_tasks()
    assert tasks.request(invocation(), song_id=learning.song_id)
    assert not tasks.request(invocation(), song_id=learning.song_id)
    before = (tmp_path / "metadata.json").read_bytes()
    status, actions, _ = await run_handler(skills, texts=("请唱未知歌曲",))
    assert status == d.HandlingRequestStatus.COMPLETED and isinstance(actions[-1], d.RequestSongLearning)
    assert json.loads(calls[-1]["singing_context"])["resolution"]["already_wished"] is True
    assert (tmp_path / "metadata.json").read_bytes() == before


@pytest.mark.parametrize("legacy_list", [True, False])
async def test_legacy_wishlist_is_recognized_and_keeps_task_state(tmp_path, legacy_list):
    metadata = tmp_path / "metadata.json"
    entry = {"safe_name": "Hello World"}
    if not legacy_list:
        entry.update(status="awaiting_audio", request_count=4, attempt_count=2, failure_reason="等待音频")
    wished = ["Hello World"] if legacy_list else {"Hello World": entry}
    metadata.write_text(json.dumps({"wished_songs": wished}), encoding="utf-8")
    songs = singing(tmp_path, EmotionModels())
    skills, _, calls = pipeline(songs, structured({"kind": "request_learning", "song_name": "hello world"}))

    status, actions, _ = await run_handler(skills, texts=("请唱 Hello World",))

    assert status == d.HandlingRequestStatus.COMPLETED
    assert json.loads(calls[0]["singing_context"])["resolution"]["already_wished"] is True
    assert isinstance(actions[-1], d.RequestSongLearning)
    assert not songs.learning_tasks().request(invocation(), song_id=actions[-1].song_id)
    saved = json.loads(metadata.read_text(encoding="utf-8"))["wished_songs"]
    assert list(saved) == ["helloworld"]
    assert saved["helloworld"] == (
        entry
        | {
            "unified_name": "helloworld",
            "status": "pending" if legacy_list else "awaiting_audio",
            "request_count": 2 if legacy_list else 5,
        }
    )


@pytest.mark.parametrize(
    "decision", [{"kind": "no_sing"}, {"kind": "no_match"}, {"kind": "clarify", "song_name": None}]
)
async def test_non_actionable_resolution_produces_only_text(library, decision):
    skills, _, calls = pipeline(library, structured(decision))
    status, actions, entries = await run_handler(skills, texts=("唱一首",))
    assert status == d.HandlingRequestStatus.COMPLETED
    assert len(actions) == len(entries) == 1 and isinstance(actions[0], d.Say)
    assert json.loads(calls[0]["singing_context"])["resolution"]["kind"] == decision["kind"]


@pytest.mark.parametrize(
    "output",
    [
        "invalid JSON",
        '{"kind":"sing","song_id":"歌曲甲","segment_id":"副歌"}',
        '{"kind":"sing","song_id":"歌曲甲"}损坏尾部',
        '{"kind":"request_learning","song_name":"歌曲乙"}',
        '{"kind":"request_learning","song_name":"c8329961-01f6-4fbf-8cb0-b9cbea8c3ef6"}',
        '{"kind":"request_learning","song_name":"/"}',
    ],
)
async def test_invalid_planning_fails_before_reply_or_side_effect(library, output):
    skills, _, calls = pipeline(library, output)
    assert await run_handler(skills) == (d.HandlingRequestStatus.FAILED, [], [])
    assert not calls


async def test_replan_uses_same_catalog_and_delivers_one_verified_song(library):
    skills, _, calls = pipeline(library, "")
    select = skills.singing_planner._module.generate_response
    select.side_effect = [structured({"kind": "sing", "song_id": name}) for name in ("歌曲 乙", "歌曲乙")]
    status, actions, _ = await run_handler(skills, texts=("唱歌曲乙",))
    first, retry = [json.loads(call.kwargs["planning_context"]) for call in select.await_args_list]
    assert "song_id" in retry.pop("validation_error") and first == retry
    assert status == d.HandlingRequestStatus.COMPLETED
    assert [a.song_id for a in actions if isinstance(a, d.Sing)] == ["歌曲乙"]
    assert len(calls) == 1


async def assert_text_only_unavailable(skills, calls):
    status, actions, entries = await run_handler(skills)
    assert status == d.HandlingRequestStatus.COMPLETED
    assert len(actions) == len(entries) == len(calls) == 1 and isinstance(actions[0], d.Say)
    assert json.loads(calls[0]["singing_context"])["resolution"]["kind"] == "singing_unavailable"
    assert not calls[0]["singing_required"]


@pytest.mark.parametrize("second", ["invalid JSON", TimeoutError(), '{"kind":"sing","song_id":"碰撞替代"}'])
async def test_failed_replan_preserves_reply_without_actions(library, second):
    skills, _, calls = pipeline(library, "")
    select = skills.singing_planner._module.generate_response
    select.side_effect = [structured({"kind": "sing", "song_id": "c8329961-01f6-4fbf-8cb0-b9cbea8c3ef6"}), second]
    await assert_text_only_unavailable(skills, calls)
    assert select.await_count == 2


async def test_replan_over_capacity_never_sends_oversized_prompt(library):
    skills, _, calls = pipeline(library, structured({"kind": "sing", "song_id": "无效"}))
    planner = skills.singing_planner
    planner._count_tokens = lambda text: planner._limit + int("validation_error" in text)
    await assert_text_only_unavailable(skills, calls)
    planner._module.generate_response.assert_awaited_once()


@pytest.mark.parametrize("cancel_on", [1, 2])
async def test_cancellation_stops_selection_and_reply(library, cancel_on):
    token = d.CancellationToken()

    async def cancel():
        if select.await_count == cancel_on:
            token.cancel(d.CancellationReason.SUPERSEDED)

    skills, _, calls = pipeline(library, structured({"kind": "sing", "song_id": "无效"}), before_planning=cancel)
    select = skills.singing_planner._module.generate_response
    assert await run_handler(skills, cancellation=token) == (d.HandlingRequestStatus.CANCELLED, [], [])
    assert select.await_count == cancel_on
    assert not calls


async def test_planner_cannot_select_another_characters_resource(tmp_path):
    tianyi, miku = tmp_path / "luotianyi", tmp_path / "miku"
    write_song(tianyi, "歌曲甲", [])
    write_song(miku, "其他角色的歌曲", [])
    songs = SingingSkill(
        {"characters": {name: {"resource_path": str(root)} for name, root in (("luotianyi", tianyi), ("miku", miku))}}
    )
    skills, _, calls = pipeline(songs, structured({"kind": "sing", "song_id": "其他角色的歌曲"}))
    await assert_text_only_unavailable(skills, calls)
    select = skills.singing_planner._module.generate_response
    assert [song["song_id"] for song in json.loads(select.call_args.kwargs["planning_context"])["catalog"]] == [
        "歌曲甲"
    ]


@pytest.mark.parametrize("removed", ["segment", "audio", "lyrics"])
@pytest.mark.parametrize(
    "decision",
    [
        {"kind": "sing", "song_id": "歌曲甲"},
        {"kind": "request_learning", "song_name": "歌曲甲"},
        {"kind": "request_learning", "song_name": "《歌 曲甲》"},
    ],
)
async def test_live_resource_disappears_after_planning_snapshot(library, tmp_path, removed, decision):
    folder = tmp_path / "songs" / "歌曲甲"

    async def remove():
        if removed == "segment":
            (folder / "歌曲甲.json").write_text('{"segments":[]}', encoding="utf-8")
        else:
            (folder / ("歌曲甲.mp3" if removed == "audio" else "歌曲甲.lrc")).unlink()

    skills, _, calls = pipeline(library, structured(decision), before_planning=remove)
    await assert_text_only_unavailable(skills, calls)
    assert not (tmp_path / "metadata.json").exists()
    select = skills.singing_planner._module.generate_response
    select.assert_awaited_once()
    snapshot = json.loads(select.call_args.kwargs["planning_context"])["catalog"]
    assert any(row["song_id"] == "歌曲甲" for row in snapshot)
    assert [item.song_id for item in library.catalog(invocation())] == ["歌曲乙"]


async def test_segment_selection_uses_metadata_order_and_least_recent_play(tmp_path):
    name = "歌曲甲"
    config = write_song(tmp_path, name, [])
    data = json.loads(config.read_text(encoding="utf-8"))
    data["segments"].append(data["segments"][0] | {"description": "主歌", "start_time": 1, "end_time": 2})
    config.write_text(json.dumps(data, ensure_ascii=False), encoding="utf-8")
    songs = singing(tmp_path, EmotionModels())
    for history, expected in (
        ((), "副歌"),
        (((name, "副歌"),), "主歌"),
        (((name, "主歌"), (name, "副歌")), "主歌"),
        (((name, "主歌"), (name, "副歌"), (name, "主歌")), "副歌"),
    ):
        selected = await songs.prepare_segment(invocation(), name, history)
        assert selected.segment_id == expected
    data["segments"].pop(0)
    config.write_text(json.dumps(data, ensure_ascii=False), encoding="utf-8")
    assert (await songs.prepare_segment(invocation(), name, ())).segment_id == "主歌"
    with pytest.raises(EmptySongAudioError):
        await songs.render(invocation(), song_id=name, segment_id="副歌")


async def test_cancellation_before_reply_discards_prepared_action(library):
    token = d.CancellationToken()

    async def cancel():
        token.cancel(d.CancellationReason.SUPERSEDED)

    skills, _, calls = pipeline(library, structured({"kind": "sing", "song_id": "歌曲甲"}), before_planning=cancel)
    assert await run_handler(skills, cancellation=token) == (d.HandlingRequestStatus.CANCELLED, [], [])
    assert not calls


@pytest.mark.parametrize("choice", [0, 1, 2])
async def test_reply_capacity_counts_full_rendered_prompt_before_call(library, choice):
    output = structured({"kind": "no_sing"}) if choice == 0 else "[中性]收到。"
    skills, _, calls = pipeline(library, output, choice=choice)
    resource = skills.reply._resources["luotianyi"]
    resource.config.update(model_context_window=102, reply_output_reserve=2)
    seen = []

    def count(rendered):
        seen.append(rendered)
        return 101 if len(seen) == 1 else 100

    skills.reply._count_tokens = count
    assert await run_handler(skills) == (d.HandlingRequestStatus.FAILED, [], [])
    assert not calls and "以前讨论过歌曲" in seen[0] and "喜欢音乐" in seen[0]
    assert ("歌曲乙" in seen[0]) == (choice == 2)
    assert ("no_sing" in seen[0]) == (choice in (0, 2))
    status, actions, _ = await run_handler(skills)
    assert status == d.HandlingRequestStatus.COMPLETED and len(actions) == 1


async def test_planner_checks_full_prompt_before_invoking_flash(library):
    skills, _, calls = pipeline(library, structured({"kind": "no_match"}))
    planner = skills.singing_planner
    seen = []

    def count(rendered):
        seen.append(rendered)
        return 127745 if len(seen) == 1 else 127744

    planner._count_tokens = count
    assert await run_handler(skills) == (d.HandlingRequestStatus.FAILED, [], [])
    planner._module.generate_response.assert_not_awaited()
    assert not calls
    assert all(value in seen[0] for value in ("只输出一个 JSON", "歌曲甲", "歌曲乙", "以前讨论过歌曲"))
    status, actions, _ = await run_handler(skills)
    assert status == d.HandlingRequestStatus.COMPLETED and isinstance(actions[0], d.Say)


async def test_colliding_directories_keep_distinct_audio_and_clarify_ambiguous_learning(tmp_path):
    first, second = "Hello & Bye , Days", "HelloByeDays"
    write_song(tmp_path, first, [], sample=1)
    write_song(tmp_path, second, [], sample=-1)
    songs = singing(tmp_path, EmotionModels())
    assert {row.song_id for row in songs.catalog(invocation())} == {first, second}
    rendered = []
    for name in (first, second):
        skills, _, _ = pipeline(songs, structured({"kind": "sing", "song_id": name}))
        status, actions, _ = await run_handler(skills, texts=(f"唱{name}",))
        assert status == d.HandlingRequestStatus.COMPLETED and actions[-1].song_id == name
        rendered.append(await songs.render(invocation(), song_id=name, segment_id="副歌"))
    assert all(audio.startswith(b"RIFF") for audio in rendered) and rendered[0] != rendered[1]
    ambiguous = "hellobyedays"
    assert set(songs.matching_song_ids(invocation(), ambiguous)) == {first, second}
    for kind in ("request_learning", "clarify"):
        skills, _, calls = pipeline(songs, structured({"kind": kind, "song_name": ambiguous}))
        status, actions, _ = await run_handler(skills, texts=(f"请唱{ambiguous}",))
        assert status == d.HandlingRequestStatus.COMPLETED
        assert len(actions) == 1 and isinstance(actions[0], d.Say)
        resolution = json.loads(calls[0]["singing_context"])["resolution"]
        assert resolution["kind"] == "clarify"
        assert {candidate["song_id"] for candidate in resolution["candidates"]} == {first, second}
    assert not (tmp_path / "metadata.json").exists()
    (tmp_path / "songs" / first / f"{first}.mp3").unlink()
    with pytest.raises(EmptySongAudioError):
        await songs.render(invocation(), song_id=first, segment_id="副歌")
    assert await songs.render(invocation(), song_id=second, segment_id="副歌") == rendered[1]


async def test_empty_catalog_and_decision_provider_failure(tmp_path):
    songs = singing(tmp_path, EmotionModels())
    skills, choose, calls = pipeline(songs, structured({"kind": "no_match"}))
    status, actions, _ = await run_handler(skills)
    assert status == d.HandlingRequestStatus.COMPLETED and isinstance(actions[0], d.Say)
    select = skills.singing_planner._module.generate_response
    assert json.loads(select.call_args.kwargs["planning_context"])["catalog"] == []
    calls.clear()
    select.reset_mock()
    choose.side_effect = RuntimeError("decision provider failed")
    assert await run_handler(skills) == (d.HandlingRequestStatus.FAILED, [], [])
    select.assert_not_awaited()
    assert not calls


@pytest.mark.parametrize("kind", ["sing", "request_learning"])
@pytest.mark.parametrize("cancel", [False, True])
async def test_first_streamed_say_arrives_before_trailing_action(library, kind, cancel):
    token = d.CancellationToken()
    first_say = asyncio.Event()
    output = {"kind": kind, **({"song_id": "歌曲甲"} if kind == "sing" else {"song_name": "陌生歌"})}
    lead = "[开心]好呀我给你安排一下，"
    provider = CharacterStream(
        lead + "我们继续聊聊吧。" + ("\n<sing/>" if kind == "sing" else ""), gate_after=len(lead)
    )
    skills, _, _ = pipeline(library, structured(output))
    skills.reply._resources["luotianyi"].llm = module(provider)

    async def receive(plan):
        sink.values.append(plan)
        if isinstance(plan.actions[0], d.Say):
            first_say.set()
        return d.PlanReceipt(plan_id=plan.plan_id, status=d.PlanAcceptanceStatus.ACCEPTED)

    sink = Sink(receive)
    task = asyncio.create_task(run_handler(skills, cancellation=token, sink=sink))
    try:
        await asyncio.wait_for(first_say.wait(), timeout=3)
        assert not provider.finished
        assert all(
            not isinstance(action, (d.Sing, d.RequestSongLearning)) for plan in sink.values for action in plan.actions
        )
        if cancel:
            token.cancel(d.CancellationReason.SUPERSEDED)
        provider.release.set()
        status, actions, _ = await asyncio.wait_for(task, timeout=3)
        if cancel:
            assert status == d.HandlingRequestStatus.CANCELLED
            assert len(actions) == 1 and isinstance(actions[0], d.Say)
        else:
            assert status == d.HandlingRequestStatus.COMPLETED
            assert isinstance(actions[-1], d.Sing if kind == "sing" else d.RequestSongLearning)
            assert len(actions) >= 3 and all(isinstance(action, d.Say) for action in actions[:-1])
    finally:
        if not task.done():
            task.cancel()
            await asyncio.gather(task, return_exceptions=True)


@pytest.mark.parametrize("lead", ["", "[开心]是张卡斯写的！\n"])
async def test_streamed_cue_orders_song_and_followup_without_reading_lyrics(library, lead):
    skills, _, _ = pipeline(library, structured({"kind": "sing", "song_id": "歌曲甲"}))
    stream = CharacterStream(lead + "<sing/>\r\n[中性]听起来怎么样？")
    skills.reply._resources["luotianyi"].llm = module(stream)
    status, actions, entries = await run_handler(skills)
    assert status == d.HandlingRequestStatus.COMPLETED
    expected = (["是张卡斯写的！"] if lead else []) + ["唱了《歌曲甲》\n歌曲甲歌词", "听起来怎么样？"]
    assert [action.content for action in actions] == expected
    assert [entry.content.text for entry in entries] == expected
    assert [action.message_id for action in actions] == [entry.entry_id for entry in entries]
    assert isinstance(actions[-2], d.Sing)
    assert (actions[-2].song_id, actions[-2].segment_id) == ("歌曲甲", "副歌")
    assert [a.sound_content for a in actions if isinstance(a, d.Say)] == expected[:-2] + expected[-1:]


@pytest.mark.parametrize(
    "body",
    [
        "[开心]好呀。",
        "[开心]好呀。\n<sing/>\n[中性]听完了。\n<sing/>",
        "[开心]好呀。\n<sing song='歌曲乙'/>",
        "[开心]好呀。<sing/>",
        "[开心]好呀。\n<sing/>歌词",
        "[开心]好呀。\n<sing/>\n[中性]唱了《歌曲甲》",
    ],
)
async def test_invalid_singing_stream_never_emits_song_or_buffered_followup(library, body):
    skills, _, _ = pipeline(library, structured({"kind": "sing", "song_id": "歌曲甲"}))
    skills.reply._resources["luotianyi"].llm = module(CharacterStream(body))
    status, actions, entries = await run_handler(skills)
    assert status == d.HandlingRequestStatus.FAILED
    assert all(isinstance(a, d.Say) and a.sound_content == "好呀。" for a in actions)
    assert all(entry.content.text == "好呀。" for entry in entries)


@pytest.mark.parametrize(
    "body,expected",
    [
        ("[开心]歌曲甲歌词\n<sing/>\n[中性]听完了。", ["听完了。"]),
        ("[开心]好呀。\n<sing/>\n[中性]歌曲甲歌词", ["好呀。"]),
    ],
)
async def test_singing_filters_lyrics_and_preserves_valid_cue(library, body, expected):
    skills, _, _ = pipeline(library, structured({"kind": "sing", "song_id": "歌曲甲"}))
    skills.reply._resources["luotianyi"].llm = module(CharacterStream(body))
    status, actions, _ = await run_handler(skills)
    assert status == d.HandlingRequestStatus.COMPLETED
    assert sum(isinstance(action, d.Sing) for action in actions) == 1
    assert [action.sound_content for action in actions if isinstance(action, d.Say)] == expected


async def test_normal_chat_can_quote_lyrics_but_cannot_schedule_a_song(library):
    skills, _, _ = pipeline(library, "[中性]歌曲甲歌词", choice=1)
    status, actions, _ = await run_handler(skills, texts=("这句歌词是什么？",))
    assert status == d.HandlingRequestStatus.COMPLETED
    assert [a.sound_content for a in actions] == ["歌曲甲歌词"]
    skills, _, _ = pipeline(library, "[中性]好呀。\n<sing/>", choice=1)
    status, actions, _ = await run_handler(skills)
    assert status == d.HandlingRequestStatus.FAILED
    assert not any(isinstance(a, d.Sing) for a in actions)


@pytest.mark.parametrize("speech", ["另一段，里的歌词！", "那句是另一段里的哦！", "另一段[开心]里的歌词！"])
async def test_singing_rejects_spoken_lyrics_from_another_segment(tmp_path, speech):
    config = write_song(tmp_path, "歌曲甲", [])
    data = json.loads(config.read_text(encoding="utf-8"))
    second = dict(data["segments"][0], description="主歌", start_time=1, end_time=2)
    second["lyrics"] = [{"duration": 1, "content": "另一段里的歌词"}]
    data["segments"].append(second)
    config.write_text(json.dumps(data, ensure_ascii=False), encoding="utf-8")
    skills, _, _ = pipeline(singing(tmp_path, EmotionModels()), structured({"kind": "sing", "song_id": "歌曲甲"}))
    skills.reply._resources["luotianyi"].llm = module(CharacterStream(f"[开心]{speech}\n<sing/>"))
    status, actions, _ = await run_handler(skills)
    assert status == d.HandlingRequestStatus.COMPLETED
    assert len(actions) == 1 and isinstance(actions[0], d.Sing)


async def test_cancellation_after_cue_keeps_only_delivered_intro(library):
    token = d.CancellationToken()
    prefix = "[开心]好呀！\n<sing/>\n[中性]你觉得这个节奏怎么样？"
    provider = CharacterStream(prefix + "我很喜欢。", gate_after=len(prefix))
    skills, _, _ = pipeline(library, structured({"kind": "sing", "song_id": "歌曲甲"}))
    skills.reply._resources["luotianyi"].llm = module(provider)
    waiting = asyncio.Event()
    release = provider.release

    async def wait_at_gate():
        waiting.set()
        await release.wait()

    provider.release = SimpleNamespace(wait=wait_at_gate)
    task = asyncio.create_task(run_handler(skills, cancellation=token))
    try:
        await asyncio.wait_for(waiting.wait(), timeout=3)
        token.cancel(d.CancellationReason.SUPERSEDED)
        release.set()
        status, actions, entries = await asyncio.wait_for(task, 3)
        assert status == d.HandlingRequestStatus.CANCELLED
        assert [a.content for a in actions] == ["好呀！"]
        assert [entry.content.text for entry in entries] == ["好呀！"]
    finally:
        if not task.done():
            task.cancel()
            await asyncio.gather(task, return_exceptions=True)
