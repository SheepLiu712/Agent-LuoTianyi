"""完整回复协议拒绝不明确或多余的行动字段。"""

import json
from dataclasses import FrozenInstanceError
from pathlib import Path

import pytest

from src.agent.skills.cognitive._response_parser import StructuredResponseParser
from src.agent.skills.cognitive._streaming_reply_parser import StreamingReplyParser
from src.agent.skills.contracts import ReplySingingDecision, SingingResourceCandidate


@pytest.mark.parametrize(
    "body",
    [
        '{"kind":"sing","song_id":"甲","segment_id":"段","song_name":null}',
        '{"kind":"no_sing","song_id":null}',
        '{"kind":"request_learning","song_name":" "}',
        '{"kind":"sing","song_id":"甲"}',
        '{"kind":"sing","song_id":"甲","segment_id":true}',
        '{"kind":"sing","song_id":"甲","song_id":"乙","segment_id":"段"}',
        '{"kind":"bad"}',
        '{"kind":1}',
        "[]",
        '[{"kind":"no_sing"},{"kind":"no_sing"}]',
        "{}",
    ],
)
def test_structured_reply_rejects_invalid_decision(body):
    parser = StructuredResponseParser(tone_mapper=lambda tone: (tone, tone))
    with pytest.raises(ValueError):
        parser.parse_singing('{"replies":[{"tone":"温柔","content":"可以。"}],"singing_decision":' + body + "}")


def test_decision_fields_and_candidate_identity_are_immutable():
    decision = ReplySingingDecision("sing", song_id=" Hello ", segment_id="副歌")
    assert decision.song_id == " Hello "
    with pytest.raises(FrozenInstanceError):
        decision.kind = "no_sing"
    with pytest.raises(ValueError):
        ReplySingingDecision("no_sing", song_name=None)
    candidate = SingingResourceCandidate("Hello", "标题", "", (), ("副歌",))
    with pytest.raises(FrozenInstanceError):
        candidate.segment_ids = ("主歌",)


@pytest.mark.parametrize(
    "song_id,segments", [("", ("副歌",)), ("歌", ()), ("歌", (" ",)), ("歌", ("副歌", "副歌")), ("歌", ["副歌"])]
)
def test_candidate_rejects_blank_or_non_unique_resource_keys(song_id, segments):
    with pytest.raises(ValueError):
        SingingResourceCandidate(song_id, "译名", "", (), segments)


@pytest.mark.parametrize("fragmented", [False, True])
@pytest.mark.parametrize("opening,closing", [("(", ")"), ("（", "）")])
def test_text_stream_discards_parenthesized_action_tags_and_preserves_normal_actions(fragmented, opening, closing):
    parser = StreamingReplyParser(StructuredResponseParser(tone_mapper=lambda tone: (tone, tone)))
    parts = ("[中性]好呀。", f"{opening}[s", "in", f"g]歌曲甲（副歌）{closing}", "（挥手并拿起[曲谱]）继续聊。")
    chunks = parts if fragmented else ("".join(parts),)
    drafts = tuple(draft for chunk in chunks for draft in parser.feed(chunk)) + parser.finish()
    assert "".join(draft.content for draft in drafts) == "好呀。（挥手并拿起[曲谱]）继续聊。"
    assert "".join(draft.sound_content for draft in drafts) == "好呀。继续聊。"
    assert all(draft.sing is None for draft in drafts)


def test_legacy_singing_entry_is_absent_from_config_and_release():
    root = Path(__file__).resolve().parents[3]
    for name in ("config.json", "config.json.template"):
        config = json.loads((root / "config" / name).read_text(encoding="utf-8"))
        skills = config["agent_runtime"]["skills"]
        assert "topic_extraction" not in skills
        model = skills["singing_decision"]["decision"]["name"]
        assert model in config["llm_service"]["available_decision_models"]
        assert all(item["id"] != "topic_extraction" for item in config["llm_service"]["client_model_types"])

    manifest = json.loads((root / "scripts/deploy/release/resources.lock.json").read_text(encoding="utf-8"))
    assert all(not item["path"].endswith("topic_extraction_prompt.json") for item in manifest["files"])
    assert not (root / "res/agent/prompts/topic_extraction_prompt.json").exists()
