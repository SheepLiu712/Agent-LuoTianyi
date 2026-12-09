"""由批次决策、真实回复解析、曲库复核与行动构造验证点歌边界。"""

import asyncio
import json
from dataclasses import replace
from datetime import datetime
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import AsyncMock

import pytest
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
from src.agent.skills.expression.singing import EmptySongAudioError
from src.infrastructure.models.llm.prompts import PromptTemplate
from tests.integration.agent.test_contextual_song_selection import EmotionModels, singing, write_song
from tests.integration.agent.test_streaming_reply import CharacterStream, generator, module


def structured(decision):
    return json.dumps(
        {"replies": [{"tone": "开心", "content": "好的。（挥手）"}], "singing_decision": decision}, ensure_ascii=False
    )


def pipeline(songs, response, *, wants=True, before_reply=None):
    calls = []
    choose = AsyncMock(return_value=0 if wants else 1)
    resource = generator(SimpleNamespace(default_parameters={}))

    async def reply(**kwargs):
        calls.append(kwargs)
        if before_reply is not None:
            await before_reply()
        return response

    prompt_path = Path(__file__).resolve().parents[3] / "res/agent/prompts/topic_reply_prompt.json"
    template = PromptTemplate("\n".join(json.loads(prompt_path.read_text(encoding="utf-8"))["template"]))
    resource.llm = SimpleNamespace(
        generate_response=reply,
        prompt_template=template,
        llm_client=SimpleNamespace(get_interface_info=lambda: {"model": "offline"}),
    )
    skills = ReplySkills(
        SingingDecisionSkill(SimpleNamespace(choose=choose)), songs, make_reply_skill({"luotianyi": resource})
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
        user=SimpleNamespace(read=UserContextSnapshot),
    )


async def run_handler(skills, *, texts=("请唱歌曲甲副歌",), proactive=False, cancellation=None, entries=()):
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
    sink = Sink()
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


@pytest.mark.parametrize("texts", [("聊聊歌曲甲",), ("你会唱哪些副歌？",), ("不要唱",), ("请唱", "算了别唱")])
async def test_chat_without_request_keeps_text_and_blocks_actions(library, texts):
    skills, choose, calls = pipeline(
        library, "[开心]可以聊聊。\n[sing]歌曲甲\n[RequestSongLearning]陌生歌", wants=False
    )
    status, actions, entries = await run_handler(skills, texts=texts)
    assert status == d.HandlingRequestStatus.COMPLETED
    assert [action.content for action in actions if isinstance(action, d.Say)] == ["可以聊聊。"]
    assert len(actions) == len(entries) == 1
    assert choose.await_count == 1
    assert json.loads(choose.call_args.args[0])["current_user_input"] == "\n".join(texts)
    facts = json.loads(calls[0]["singing_context"])
    assert facts["wants_singing"] is False
    assert {row["song_id"]: row["segment_ids"] for row in facts["singing_candidates"]} == {
        "歌曲甲": ["副歌"],
        "歌曲乙": ["主歌"],
    }


async def test_text_only_capability_reply_receives_descriptions_and_emotions(tmp_path):
    write_song(tmp_path, "歌曲甲", ["积极"], description="轻快舞曲")
    write_song(tmp_path, "歌曲乙", ["伤感"], description="关于离别")
    songs = singing(tmp_path, EmotionModels())
    skills, _, calls = pipeline(
        songs, "[中性]歌曲乙比较伤感。（[sing]歌曲乙）\n[RequestSongLearning]未知歌曲", wants=False
    )
    status, actions, entries = await run_handler(skills, texts=("哪些歌比较伤感、又有副歌？先别唱",))
    assert status == d.HandlingRequestStatus.COMPLETED
    assert len(actions) == len(entries) == 1 and isinstance(actions[0], d.Say)
    assert actions[0].content == "歌曲乙比较伤感。"
    assert entries[0].content.text == "歌曲乙比较伤感。"
    facts = json.loads(calls[0]["singing_context"])
    assert facts["wants_singing"] is False
    assert {
        row["song_id"]: (row["description"], row["emotion_tags"], row["segment_ids"])
        for row in facts["singing_candidates"]
    } == {
        "歌曲甲": ("轻快舞曲", ["积极"], ["副歌"]),
        "歌曲乙": ("关于离别", ["伤感"], ["副歌"]),
    }
    assert not (tmp_path / "metadata.json").exists()


async def test_proactive_is_text_only_even_with_a_model_action(library):
    skills, choose, calls = pipeline(library, "[开心]日程提醒。\n[sing]歌曲甲")
    status, actions, entries = await run_handler(skills, proactive=True)
    assert status == d.HandlingRequestStatus.COMPLETED
    assert len(actions) == len(entries) == 1 and isinstance(actions[0], d.Say)
    assert calls[0]["wants_singing"] is False
    choose.assert_not_awaited()


async def test_reply_chooses_requested_segment_and_can_repeat_it(library):
    output = structured({"kind": "sing", "song_id": "歌曲甲", "segment_id": "副歌"})
    skills, choose, calls = pipeline(library, output)
    recent = ConversationEntry("past", datetime.now(), "agent", SongContent("唱过", "歌曲甲", "副歌"))
    texts = ("想听积极一点的", "唱歌曲甲副歌，不要歌曲乙")
    status, actions, entries = await run_handler(skills, texts=texts, entries=(recent,))
    assert status == d.HandlingRequestStatus.COMPLETED
    first, song = actions
    assert isinstance(first, d.Say) and first.sound_content == "好的。"
    assert isinstance(song, d.Sing) and (song.song_id, song.segment_id) == ("歌曲甲", "副歌")
    assert entries[-1].content == SongContent("唱了《歌曲甲》\n歌曲甲歌词", "歌曲甲", "副歌")
    assert choose.await_count == 1 and calls[0]["reply_topic"] == "\n".join(texts)
    facts = json.loads(calls[0]["singing_context"])
    assert facts["recent_sung_segments"] == [["歌曲甲", "副歌"]]
    assert next(row for row in facts["singing_candidates"] if row["song_id"] == "歌曲甲")["emotion_tags"] == ["积极"]
    assert "歌曲甲歌词" not in calls[0]["singing_context"]


async def test_unknown_song_learning_is_explicit_and_deduplicated(library):
    output = structured({"kind": "request_learning", "song_name": "未知歌曲"})
    skills, _, _ = pipeline(library, output)
    status, actions, entries = await run_handler(skills, texts=("请唱未知歌曲",))
    assert status == d.HandlingRequestStatus.COMPLETED
    say, learning = actions
    assert isinstance(say, d.Say) and isinstance(learning, d.RequestSongLearning)
    assert len(entries) == 1 and learning.song_id == "未知歌曲"
    tasks = library.learning_tasks()
    assert tasks.request(invocation(), song_id=learning.song_id)
    assert not tasks.request(invocation(), song_id=learning.song_id)


async def test_no_matching_segment_does_not_create_an_action(library):
    skills, _, _ = pipeline(library, structured({"kind": "no_sing"}))
    status, actions, entries = await run_handler(skills, texts=("唱歌曲乙副歌，不要主歌",))
    assert status == d.HandlingRequestStatus.COMPLETED
    assert len(actions) == len(entries) == 1 and isinstance(actions[0], d.Say)


@pytest.mark.parametrize(
    "output",
    [
        "invalid JSON",
        structured({"kind": "sing", "song_id": "歌曲甲", "segment_id": "副歌"}) + "损坏尾部",
        structured({"kind": "sing", "song_id": "碰撞替代", "segment_id": "副歌"}),
        structured({"kind": "sing", "song_id": "歌曲乙", "segment_id": "副歌"}),
        structured({"kind": "request_learning", "song_name": "歌曲乙"}),
    ],
)
async def test_invalid_reply_fails_before_any_formal_side_effect(library, output):
    skills, _, _ = pipeline(library, output)
    assert await run_handler(skills) == (d.HandlingRequestStatus.FAILED, [], [])


@pytest.mark.parametrize("removed", ["segment", "audio"])
async def test_live_resource_disappears_before_delivery(library, tmp_path, removed):
    folder = tmp_path / "songs" / "歌曲甲"

    async def remove():
        if removed == "audio":
            (folder / "歌曲甲.mp3").unlink()
        else:
            (folder / "歌曲甲.json").write_text('{"segments":[]}', encoding="utf-8")

    skills, _, _ = pipeline(
        library, structured({"kind": "sing", "song_id": "歌曲甲", "segment_id": "副歌"}), before_reply=remove
    )
    assert await run_handler(skills) == (d.HandlingRequestStatus.FAILED, [], [])


@pytest.mark.parametrize("removed", ["lyrics", "chorus"])
async def test_capability_query_and_song_request_use_live_resources(tmp_path, removed):
    name = "歌曲甲"
    config = write_song(tmp_path, name, [])
    data = json.loads(config.read_text(encoding="utf-8"))
    data["segments"].append(data["segments"][0] | {"description": "主歌", "start_time": 1, "end_time": 2})
    config.write_text(json.dumps(data, ensure_ascii=False), encoding="utf-8")
    songs = singing(tmp_path, EmotionModels())
    assert songs.candidates(invocation())[0].segment_ids == ("副歌", "主歌")
    if removed == "lyrics":
        config.with_suffix(".lrc").unlink()
    else:
        data["segments"].pop(0)
        config.write_text(json.dumps(data, ensure_ascii=False), encoding="utf-8")

    query, _, calls = pipeline(songs, "[中性]目前没有可唱的副歌。", wants=False)
    status, actions, _ = await run_handler(query, texts=("歌曲甲有可以唱的副歌吗？先别唱。",))
    assert status == d.HandlingRequestStatus.COMPLETED
    assert len(actions) == 1 and isinstance(actions[0], d.Say)
    facts = json.loads(calls[0]["singing_context"])["singing_candidates"]
    assert [row["segment_ids"] for row in facts] == ([] if removed == "lyrics" else [["主歌"]])
    assert songs.knows_song(invocation(), name) == (removed == "chorus")

    request, _, _ = pipeline(songs, structured({"kind": "sing", "song_id": name, "segment_id": "副歌"}))
    assert await run_handler(request) == (d.HandlingRequestStatus.FAILED, [], [])
    with pytest.raises(EmptySongAudioError):
        await songs.verify_segment(invocation(), song_id=name, segment_id="副歌")

    learning, _, _ = pipeline(songs, structured({"kind": "request_learning", "song_name": name}))
    result = await run_handler(learning)
    if removed == "lyrics":
        assert result[0] == d.HandlingRequestStatus.COMPLETED
        assert isinstance(result[1][-1], d.RequestSongLearning)
    else:
        assert result == (d.HandlingRequestStatus.FAILED, [], [])


async def test_generation_cancellation_never_delivers_buffered_text(library):
    token = d.CancellationToken()

    async def cancel():
        token.cancel(d.CancellationReason.SUPERSEDED)

    skills, _, _ = pipeline(library, structured({"kind": "no_sing"}), before_reply=cancel)
    assert await run_handler(skills, cancellation=token) == (d.HandlingRequestStatus.CANCELLED, [], [])


async def test_capacity_error_counts_full_rendered_input_before_invoking_reply(library):
    skills, _, calls = pipeline(library, structured({"kind": "no_sing"}))
    resource = skills.reply._resources["luotianyi"]
    resource.config.update(model_context_window=102, reply_output_reserve=2)
    seen = []

    def count(rendered):
        seen.append(rendered)
        return 101 if len(seen) == 1 else 100

    skills.reply._count_tokens = count
    assert await run_handler(skills) == (d.HandlingRequestStatus.FAILED, [], [])
    assert not calls and all(name in seen[0] for name in ("歌曲甲", "歌曲乙"))
    assert "以前讨论过歌曲" in seen[0] and "喜欢音乐" in seen[0]
    status, actions, _ = await run_handler(skills)
    assert status == d.HandlingRequestStatus.COMPLETED and len(actions) == 1


async def test_colliding_directories_keep_distinct_audio_and_never_substitute(tmp_path, capture_project_log, caplog):
    first, second = "Hello & Bye , Days", "HelloByeDays"
    write_song(tmp_path, first, [], sample=1)
    write_song(tmp_path, second, [], sample=-1)
    songs = singing(tmp_path, EmotionModels())
    assert {row.song_id for row in songs.candidates(invocation())} == {first, second}
    rendered = []
    for name in (first, second):
        skills, _, _ = pipeline(songs, structured({"kind": "sing", "song_id": name, "segment_id": "副歌"}))
        status, actions, _ = await run_handler(skills, texts=(f"唱{name}副歌",))
        assert status == d.HandlingRequestStatus.COMPLETED and actions[-1].song_id == name
        rendered.append(await songs.render(invocation(), song_id=name, segment_id="副歌"))
    assert all(audio.startswith(b"RIFF") for audio in rendered) and rendered[0] != rendered[1]
    ambiguous = "hellobyedays"
    assert set(songs.matching_song_ids(invocation(), ambiguous)) == {first, second}
    assert songs.knows_song(invocation(), ambiguous)
    capture_project_log("src.agent.handlers.stimulus.chat")
    learning, _, _ = pipeline(songs, structured({"kind": "request_learning", "song_name": ambiguous}))
    assert await run_handler(learning, texts=(f"请唱{ambiguous}",)) == (d.HandlingRequestStatus.FAILED, [], [])
    assert "歌名匹配多个可唱版本，需澄清具体版本" in caplog.text
    assert not (tmp_path / "metadata.json").exists()
    (tmp_path / "songs" / first / f"{first}.mp3").unlink()
    with pytest.raises(EmptySongAudioError):
        await songs.render(invocation(), song_id=first, segment_id="副歌")
    assert await songs.render(invocation(), song_id=second, segment_id="副歌") == rendered[1]


async def test_empty_catalog_still_uses_structured_reply_and_decision_errors_fail_fast(tmp_path):
    songs = singing(tmp_path, EmotionModels())
    skills, choose, calls = pipeline(songs, structured({"kind": "no_sing"}))
    status, actions, _ = await run_handler(skills)
    assert status == d.HandlingRequestStatus.COMPLETED and isinstance(actions[0], d.Say)
    assert calls[0]["wants_singing"] is True
    assert json.loads(calls[0]["singing_context"])["singing_candidates"] == []
    calls.clear()
    choose.side_effect = RuntimeError("decision provider failed")
    assert await run_handler(skills) == (d.HandlingRequestStatus.FAILED, [], [])
    assert calls == []


async def test_cancellation_after_streamed_json_prefix_discards_the_whole_batch(library):
    token = d.CancellationToken()
    started, release = asyncio.Event(), asyncio.Event()
    output = structured({"kind": "sing", "song_id": "歌曲甲", "segment_id": "副歌"})
    provider = CharacterStream(output)

    async def stream(prompt, **kwargs):
        split = output.index('"singing_decision"')
        yield {"content": output[:split]}
        started.set()
        await release.wait()
        yield {"content": output[split:]}

    provider.stream_response = stream
    skills, _, _ = pipeline(library, output)
    skills.reply._resources["luotianyi"].llm = module(provider)
    task = asyncio.create_task(run_handler(skills, cancellation=token))
    try:
        await asyncio.wait_for(started.wait(), timeout=3)
        token.cancel(d.CancellationReason.SUPERSEDED)
        release.set()
        assert await asyncio.wait_for(task, timeout=3) == (d.HandlingRequestStatus.CANCELLED, [], [])
    finally:
        if not task.done():
            task.cancel()
            await asyncio.gather(task, return_exceptions=True)
