"""两套聊天配置在真实请求边界的文本、分条和演唱交付。"""

import json
from pathlib import Path
from types import SimpleNamespace

import httpx
import pytest

from src.agent.context import UserContextSnapshot
from src.agent.skills.cognitive.reply import ReplySkill
from src.agent.skills.contracts import SingingCue, SingingResolution, VerifiedSingingSegment
from src.domain.character import CharacterProfile
from src.domain.model_call import ModelCall
from src.infrastructure.config.skills import SkillsConfig
from src.infrastructure.models.service import LLMService

ROOT = Path(__file__).resolve().parents[3]


def _skill(active):
    config = json.loads((ROOT / "config/config.json.template").read_text(encoding="utf-8"))
    settings = config["agent_runtime"]["skills"]["reply"]
    settings["active_profile"] = active
    models = config["llm_service"]["available_llms"]
    for model in models.values():
        model["api_key"] = "offline"
    service = LLMService(
        {"available_llms": models, "prompt_manager": {"template_dir": str(ROOT / "res/agent/prompts")}}
    )
    character = CharacterProfile(
        character_id="luotianyi",
        display_name="洛天依",
        memory_namespace="luotianyi",
        static_variables_file=str(ROOT / "res/agent/persona/persona.json"),
        llm_tone_mapping_file=str(ROOT / "res/agent/persona/llm_tones_mapping.json"),
    )
    return ReplySkill(settings, llm_service=service, characters={"luotianyi": character})


@pytest.mark.asyncio
@pytest.mark.parametrize(
    "active,model,temperature", [("glm_v471", "glm-5.2", 0.5), ("qwen_v494q_r1", "qwen3.8-flash", 0.7)]
)
async def test_switch_keeps_messages_and_singing_in_sync(monkeypatch, active, model, temperature):
    requests = []
    records = []
    monkeypatch.setattr(
        "src.infrastructure.models.llm.module.get_observability_service",
        lambda: SimpleNamespace(record_llm_call=lambda **row: records.append(row)),
    )

    async def send(client, request, **kwargs):
        body = json.loads(request.content)
        requests.append(body)
        answer = "[欣喜]好呀！" if len(requests) == 1 else "[欣喜]好呀！\n<sing/>\n[温柔]喜欢吗？"
        chunks = [{"choices": [{"delta": {"content": char}}]} for char in answer]
        chunks.append({"choices": [{"finish_reason": "stop"}]})
        usage = {"prompt_tokens": 2000, "prompt_tokens_details": {"cached_tokens": 0 if len(requests) == 1 else 1024}}
        chunks.append({"choices": [], "usage": usage})
        text = "".join(f"data: {json.dumps(chunk)}\n\n" for chunk in chunks)
        return httpx.Response(200, request=request, text=text + "data: [DONE]\n\n")

    monkeypatch.setattr(httpx.AsyncClient, "send", send)
    skill = _skill(active)
    song = SingingResolution(kind="sing", segment=VerifiedSingingSegment("a", "1", "小路", "小星星点亮远方"))
    outputs = []
    for resolution in (None, song):
        stream = skill.generate(
            "luotianyi",
            user_context=UserContextSnapshot(),
            reply_topic="听首歌",
            singing_context=resolution,
            conversation_history="user: 上次的晚霞",
            memory_hits=["喜欢民谣"],
            proactive=resolution is None,
            call=ModelCall.chat("r", "u"),
        )
        outputs.append([item async for item in stream])
    assert len(requests) == 2
    assert [r["metadata"]["cached_tokens"] for r in records] == [0, 1024]
    assert all(r["metadata"]["execution"] == "server" and r["model_name"] == model for r in records)
    for body in requests:
        assert body["model"] == model and body["temperature"] == temperature
        assert body["enable_thinking"] is False and body["stream_options"] == {"include_usage": True}
        assert body["max_tokens"] == 8192 and body["top_p"] == 0.9 and body["stream"] is True
        assert [m["role"] for m in body["messages"]] == ["system", "system"]
        dynamic = body["messages"][1]["content"]
        assert dynamic.count("上次的晚霞") == 1 and "喜欢民谣" in dynamic
    first, second = (r["messages"] for r in requests)
    assert first[0] == second[0]
    assert "【主动发言触发】" in first[1]["content"] and "【主动发言触发】" not in second[1]["content"]
    assert "<sing/>" not in first[1]["content"]
    assert "<sing/>" in second[1]["content"] and "小路" in second[1]["content"]
    assert outputs[0][0].content == "好呀！"
    before, cue, after = outputs[1]
    assert before.sound_content == "好呀！" and isinstance(cue, SingingCue) and after.content == "喜欢吗？"


def test_unknown_profile_stops_startup():
    with pytest.raises(ValueError, match="active_profile"):
        SkillsConfig.resolve_reply_profile(
            {
                "active_profile": "unknown",
                "profiles": {"valid": {"llm_module": {"llm": {"name": "m"}, "prompt_name": "t"}}},
            }
        )
