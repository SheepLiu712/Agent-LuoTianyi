"""选歌规划严格解析单对象，文字流独立过滤行动标记。"""

import json
from dataclasses import FrozenInstanceError
from pathlib import Path

import pytest

from src.agent.skills.cognitive._response_parser import StructuredResponseParser
from src.agent.skills.cognitive._streaming_reply_parser import StreamingReplyParser
from src.agent.skills.contracts import SingingCatalogEntry, SingingPlannerDecision


@pytest.mark.parametrize(
    "body",
    [
        '{"kind":"sing","song_id":"甲","segment_id":"段"}',
        '{"kind":"no_sing","song_id":null}',
        '{"kind":"request_learning","song_name":" "}',
        '{"kind":"sing"}',
        '{"kind":"sing","song_id":true}',
        '{"kind":"sing","song_id":"甲","song_id":"乙"}',
        '{"kind":"no_match","kind":"no_match"}',
        '{"kind":"bad"}',
        '{"kind":1}',
        '{"kind":"clarify"}',
        '{"kind":"clarify","song_name":""}',
        "[]",
        '[{"kind":"no_sing"},{"kind":"no_sing"}]',
        '{"kind":"no_sing"}{"kind":"no_sing"}',
        '说明：{"kind":"no_sing"}',
        '```json\n{"kind":"no_sing"}\n```',
        "{}",
    ],
)
def test_flash_rejects_invalid_decision(body):
    with pytest.raises(ValueError):
        SingingPlannerDecision.parse(body)


@pytest.mark.parametrize(
    "body,kind,value",
    [
        ('{"kind":"sing","song_id":" Hello "}', "sing", " Hello "),
        ('{"kind":"request_learning","song_name":"新歌"}', "request_learning", "新歌"),
        ('{"kind":"clarify","song_name":"同名歌曲"}', "clarify", "同名歌曲"),
        ('{"kind":"clarify","song_name":null}', "clarify", None),
        ('{"kind":"no_match"}', "no_match", None),
        ('{"kind":"no_sing"}', "no_sing", None),
    ],
)
def test_decision_is_immutable_and_preserves_exact_values(body, kind, value):
    decision = SingingPlannerDecision.parse(body)
    assert decision.kind == kind
    assert (decision.song_id if kind == "sing" else decision.song_name) == value
    with pytest.raises(FrozenInstanceError):
        decision.kind = "no_match"


def test_catalog_identity_is_immutable_and_excluded_from_display():
    candidate = SingingCatalogEntry("Hello", "标题", "", ())
    with pytest.raises(FrozenInstanceError):
        candidate.song_id = "Other"
    assert candidate.display().title == "标题"
    assert not hasattr(candidate.display(), "song_id")
    assert not hasattr(candidate, "segment_ids")


@pytest.mark.parametrize("fragmented", [False, True])
@pytest.mark.parametrize("opening,closing", [("(", ")"), ("（", "）")])
def test_text_stream_discards_parenthesized_action_tags_and_preserves_normal_actions(fragmented, opening, closing):
    parser = StreamingReplyParser(StructuredResponseParser(tone_mapper=lambda tone: (tone, tone)))
    parts = ("[中性]好呀。", f"{opening}[s", "in", f"g]歌曲甲（副歌）{closing}", "（挥手并拿起[曲谱]）继续聊。")
    chunks = parts if fragmented else ("".join(parts),)
    drafts = tuple(draft for chunk in chunks for draft in parser.feed(chunk)) + parser.finish()
    assert "".join(draft.content for draft in drafts) == "好呀。（挥手并拿起[曲谱]）继续聊。"
    assert "".join(draft.sound_content for draft in drafts) == "好呀。继续聊。"


def test_legacy_singing_entry_is_absent_from_config_and_release():
    root = Path(__file__).resolve().parents[3]
    for name in ("config.json", "config.json.template"):
        config = json.loads((root / "config" / name).read_text(encoding="utf-8"))
        skills = config["agent_runtime"]["skills"]
        assert "topic_extraction" not in skills
        model = skills["singing_decision"]["decision"]["name"]
        assert model in config["llm_service"]["available_decision_models"]
        selection = skills["singing_selection"]["llm_module"]["llm"]
        interface = config["llm_service"]["available_llms"][selection["name"]]
        assert interface["model"] == "qwen3.8-flash" and interface["can_use_json"]
        assert selection["use_json"] is True and selection["stream"] is False
        assert all(item["id"] != "topic_extraction" for item in config["llm_service"]["client_model_types"])

    manifest = json.loads((root / "scripts/deploy/release/resources.lock.json").read_text(encoding="utf-8"))
    assert all(not item["path"].endswith("topic_extraction_prompt.json") for item in manifest["files"])
    assert not (root / "res/agent/prompts/topic_extraction_prompt.json").exists()
