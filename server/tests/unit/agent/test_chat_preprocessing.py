"""文本和图片输入的预处理与落库：先落库再 READY，且不等于消费。"""

from datetime import datetime, timedelta
from types import SimpleNamespace

import pytest
from support.routing_support import Sink, request

import src.domain.agent as d
from src.agent import Agent
from src.agent.context import AudioUnderstandingStatus
from src.agent.handlers.stimulus.chat import ChatPreprocessingHandler
from src.agent.handlers.stimulus.router import StimulusRouter
from src.agent.skills.cognitive import ImageUnderstandingSkill, JargonRecognitionSkill
from src.agent.skills.cognitive.audio_understanding import AudioUnderstandingResult
from src.agent.skills.cognitive.song_entity_linker import SongEntityLinker
from src.domain.model_call import ModelCall
from src.infrastructure.media import MediaResolutionError, ResolvedMedia


class _Understanding:
    """固定返回给定关键词的文本预处理替身。"""

    def __init__(self, terms=()):
        self.terms = tuple(terms)

    def recognize(self, text):
        return self.terms


class _Resolver:
    def __init__(self, media=None, error=None):
        self.media = media or ResolvedMedia(data=b"image", mime_type="image/png")
        self.error = error
        self.refs = []

    def resolve(self, media_ref, *, owner_user_id):
        self.refs.append((media_ref, owner_user_id))
        if self.error is not None:
            raise self.error
        return self.media


class _ImageUnderstanding:
    def __init__(self, description="一只白猫"):
        self.description = description
        self.calls = []

    async def generate_response(self, *, image_base64, call):
        self.calls.append(image_base64)
        self.call = call
        return {"content": self.description}


class _Conversation:
    def __init__(self):
        self.entries = []

    async def append(self, entries):
        self.entries.extend(entries)


class _AudioUnderstanding:
    async def understand(self, media_ref, *, owner_user_id, call):
        assert owner_user_id == "u"
        return (
            ResolvedMedia(data=b"audio", mime_type="audio/mp4"),
            AudioUnderstandingStatus.UNDERSTOOD,
            AudioUnderstandingResult("你好", "开心", "随后响起掌声。"),
        )


def context(interaction_id="i", user_id="u", character_id="luotianyi"):
    value = SimpleNamespace(
        identity=SimpleNamespace(interaction_id=interaction_id, user_id=user_id, character_id=character_id)
    )
    value.conversation = _Conversation()
    return value


def agent(terms=("《歌》是一首歌",)):
    return Agent(
        character_id="luotianyi",
        stimulus_router=StimulusRouter(
            [(d.StimulusKind.TEXT_MESSAGE, ChatPreprocessingHandler(_Understanding(terms), None))]
        ),
    )


def image_request(media_id="image"):
    image = d.ImageMessage(
        stimulus_id="image-stimulus",
        schema_version=1,
        occurred_at=request().stimulus.occurred_at,
        source=d.StimulusSource.USER,
        target_character_ids=("luotianyi",),
        user_id="u",
        ephemeral=False,
        media_ref=d.MediaRef(media_id=media_id),
        client_msg_id="image-client",
    )
    base = request()
    return d.HandleStimulusRequest(
        request_id="image-request",
        stimulus=image,
        interaction=replace_pending(base.interaction, image),
        cancellation=d.CancellationToken(),
    )


def replace_pending(interaction, stimulus):
    return type(interaction)(
        interaction_id=interaction.interaction_id,
        interaction_revision=interaction.interaction_revision,
        user_id=interaction.user_id,
        pending_stimuli=(stimulus,),
        now=interaction.now,
        timezone=interaction.timezone,
        supported_outputs=interaction.supported_outputs,
        response_deadline=interaction.response_deadline,
        connection_state=interaction.connection_state,
    )


def voice_request():
    voice = d.VoiceMessage(
        stimulus_id="voice-stimulus",
        schema_version=1,
        occurred_at=request().stimulus.occurred_at,
        source=d.StimulusSource.USER,
        target_character_ids=("luotianyi",),
        user_id="u",
        ephemeral=False,
        message_uuid="6ba7b810-9dad-11d1-80b4-00c04fd430c8",
        media_ref=d.MediaRef(media_id="audio-id"),
        transcript=None,
        client_msg_id="voice-client",
        duration_ms=1234,
    )
    base = request()
    return d.HandleStimulusRequest(
        request_id="voice-request",
        stimulus=voice,
        interaction=replace_pending(base.interaction, voice),
        cancellation=d.CancellationToken(),
    )


@pytest.mark.asyncio
async def test_text_message_is_persisted_before_ready_and_not_consumed():
    ctx = context()
    report = await agent().handle_stimulus(request(), Sink(), context=ctx)
    assert len(ctx.conversation.entries) == 1
    entry = ctx.conversation.entries[0]
    assert entry.source == "user"
    assert entry.content.text == "你好"
    assert entry.content.terms == ("《歌》是一首歌",)
    assert isinstance(entry.timestamp, datetime) and entry.timestamp.tzinfo is None
    assert entry.timestamp == (
        request().interaction.now.astimezone().replace(tzinfo=None)
        + timedelta(microseconds=request().interaction.interaction_revision * 10)
    )
    assert report.preprocessed_input.stimulus_id == "m2"
    assert report.preprocessed_input.text == "你好"
    assert report.preprocessed_input.conversation_entry_ids == (entry.entry_id,)
    assert report.consumed_pending_stimulus_ids == ()
    assert report.retained_pending_stimulus_ids == ("m2", "m1")
    assert report.emitted_plan_ids == ()
    assert report.request_status is d.HandlingRequestStatus.COMPLETED


@pytest.mark.asyncio
async def test_missing_context_fails_instead_of_silently_skipping_persistence():
    report = await agent().handle_stimulus(request(), Sink())
    assert report.request_status is d.HandlingRequestStatus.FAILED
    assert report.error_code is d.HandlingErrorCode.INTERNAL_ERROR
    assert report.preprocessed_input is None


@pytest.mark.asyncio
async def test_image_is_one_user_conversation_with_agent_only_description_text():
    resolver = _Resolver()
    understanding = _ImageUnderstanding()
    handler = ChatPreprocessingHandler(
        _Understanding(("白猫",)),
        ImageUnderstandingSkill(
            {}, resolver, llm_service=SimpleNamespace(register_vlm_module=lambda *args: understanding)
        ),
    )
    runtime = Agent(character_id="luotianyi", stimulus_router=StimulusRouter([(d.StimulusKind.IMAGE_MESSAGE, handler)]))
    ctx = context()

    incoming = image_request()
    report = await runtime.handle_stimulus(incoming, Sink(), context=ctx)
    assert understanding.call == ModelCall.chat(incoming.request_id, "u")

    assert resolver.refs == [(d.MediaRef(media_id="image"), "u")]
    assert understanding.calls == ["data:image/png;base64,aW1hZ2U="]
    assert [(entry.source, type(entry.content).__name__) for entry in ctx.conversation.entries] == [
        ("user", "ImageContent"),
    ]
    media_entry = ctx.conversation.entries[0]
    assert media_entry.content.text == "[图片理解]: [一张图片]:一只白猫"
    assert media_entry.content.media_id == "image"
    assert media_entry.content.mime_type == "image/png"
    assert media_entry.content.terms == ("白猫",)
    assert media_entry.timestamp == (
        image_request().interaction.now.astimezone().replace(tzinfo=None)
        + timedelta(microseconds=image_request().interaction.interaction_revision * 10)
    )
    assert report.preprocessed_input.text == "[图片理解]: [一张图片]:一只白猫"
    assert report.preprocessed_input.conversation_entry_ids == (media_entry.entry_id,)
    assert report.consumed_pending_stimulus_ids == ()
    assert report.emitted_plan_ids == ()


@pytest.mark.asyncio
@pytest.mark.parametrize(
    "error",
    [
        MediaResolutionError(code="MEDIA_UNKNOWN", media_id="missing"),
        MediaResolutionError(code="MEDIA_UNAUTHORIZED", media_id="private"),
        MediaResolutionError(code="MEDIA_EMPTY", media_id="empty"),
        MediaResolutionError(code="MEDIA_RESOLVER_NOT_CONFIGURED", media_id="image"),
    ],
)
async def test_illegal_media_stops_before_image_understanding(error):
    resolver = _Resolver(error=error)
    understanding = _ImageUnderstanding()
    handler = ChatPreprocessingHandler(
        _Understanding(),
        ImageUnderstandingSkill(
            {}, resolver, llm_service=SimpleNamespace(register_vlm_module=lambda *args: understanding)
        ),
    )
    runtime = Agent(character_id="luotianyi", stimulus_router=StimulusRouter([(d.StimulusKind.IMAGE_MESSAGE, handler)]))
    ctx = context()

    report = await runtime.handle_stimulus(image_request(media_id=error.media_id), Sink(), context=ctx)

    assert report.request_status is d.HandlingRequestStatus.FAILED
    assert report.error_code is d.HandlingErrorCode.INTERNAL_ERROR
    assert report.preprocessed_input is None
    assert understanding.calls == []
    assert ctx.conversation.entries == []


@pytest.mark.asyncio
async def test_voice_builds_audio_entry_and_nonempty_preprocessed_text():
    handler = ChatPreprocessingHandler(_Understanding(), None, _AudioUnderstanding())
    runtime = Agent(character_id="luotianyi", stimulus_router=StimulusRouter([(d.StimulusKind.VOICE_MESSAGE, handler)]))
    ctx = context()

    report = await runtime.handle_stimulus(voice_request(), Sink(), context=ctx)

    assert len(ctx.conversation.entries) == 1
    entry = ctx.conversation.entries[0]
    assert entry.entry_id == "6ba7b810-9dad-11d1-80b4-00c04fd430c8"
    assert entry.content.media_id == "audio-id"
    assert entry.content.mime_type == "audio/mp4"
    assert entry.content.duration_ms == 1234
    assert entry.content.understanding_status is AudioUnderstandingStatus.UNDERSTOOD
    assert entry.content.transcript == "你好"
    assert entry.content.emotion == "开心"
    assert entry.content.sound_description == "随后响起掌声。"
    assert entry.content.text == "[音频]用户带着开心的情绪说：“你好”；随后响起掌声。"
    assert report.preprocessed_input.text == entry.content.text
    assert report.preprocessed_input.conversation_entry_ids == (entry.entry_id,)


def test_jargon_recognition_skill_returns_terms(monkeypatch):
    class _Linker:
        def __init__(self, config, *, song_names=()):
            self.config = config
            self.song_names = tuple(song_names)

        def extract_and_verify(self, text):
            return ["《歌》是一首歌"] if "歌" in text else []

    monkeypatch.setattr("src.agent.skills.cognitive.jargon_recognition.SongEntityLinker", _Linker)
    skill = JargonRecognitionSkill({"song_entity_linker": {"songname_file": "unused"}})
    assert skill.recognize("唱《歌》") == ("《歌》是一首歌",)
    assert skill.recognize("随便聊聊") == ()
    with pytest.raises(TypeError):
        skill.recognize(None)


def test_song_entity_linker_prefers_complete_quoted_title_over_keyword_substring(tmp_path):
    song_names = tmp_path / "song_names.txt"
    lyrics = tmp_path / "lyrics.txt"
    song_names.write_text("别\n", encoding="utf-8")
    lyrics.write_text("", encoding="utf-8")
    linker = SongEntityLinker({}, str(song_names), str(lyrics))

    assert linker.extract_and_verify("请你现在唱《死别》给我听") == ["《死别》是一首歌"]


def test_song_entity_linker_uses_singing_catalog_for_unquoted_song_title(tmp_path):
    song_names = tmp_path / "song_names.txt"
    lyrics = tmp_path / "lyrics.txt"
    song_names.write_text("别\n", encoding="utf-8")
    lyrics.write_text("", encoding="utf-8")
    linker = SongEntityLinker({}, str(song_names), str(lyrics), song_names=("死别",))

    assert linker.extract_and_verify("请唱死别") == ["《死别》是一首歌"]


def test_jargon_recognition_preserves_song_lyric_and_unrelated_text_behavior(tmp_path):
    names, lyrics = tmp_path / "names.txt", tmp_path / "lyrics.txt"
    names.write_text("权御天下\n", encoding="utf-8")
    lyrics.write_text("蒹葭苍苍\n", encoding="utf-8")
    skill = JargonRecognitionSkill(
        {
            "song_entity_linker": {
                "songname_file": str(names),
                "lyric_file": str(lyrics),
            }
        }
    )
    assert skill.recognize("请唱《权御天下》") == ("《权御天下》是一首歌",)
    assert skill.recognize("蒹葭苍苍") == ("蒹葭苍苍",)
    assert skill.recognize("今天天气很好") == ()


@pytest.mark.asyncio
@pytest.mark.parametrize("owner", [None, "other"])
async def test_missing_or_conflicting_identity_rejects_image_before_media_lookup(owner):
    resolver = _Resolver()
    understanding = _ImageUnderstanding()
    handler = ChatPreprocessingHandler(
        _Understanding(),
        ImageUnderstandingSkill(
            {}, resolver, llm_service=SimpleNamespace(register_vlm_module=lambda *args: understanding)
        ),
    )
    runtime = Agent(character_id="luotianyi", stimulus_router=StimulusRouter([(d.StimulusKind.IMAGE_MESSAGE, handler)]))
    with pytest.raises(ValueError, match="context does not match request"):
        await runtime.handle_stimulus(image_request(), Sink(), context=context(user_id=owner))
    assert resolver.refs == [] and understanding.calls == []
