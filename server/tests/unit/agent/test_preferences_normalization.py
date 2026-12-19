"""角色回复生成器只消费已经规范化的用户上下文。"""

import json
from pathlib import Path
from types import SimpleNamespace

import pytest

from src.agent.context.models import (
    ConversationSnapshot,
    ConversationSummary,
    UserContextSnapshot,
    UserPreferences,
    UserProfile,
)
from src.agent.processing.omni_background import CallSessionPrompt
from src.agent.skills.cognitive._prompt_assembly import RealizationPromptAssembler
from src.agent.skills.cognitive._reply_resources import ReplyResources
from src.agent.skills.cognitive.reply import ReplySkill
from src.infrastructure.models.llm.prompts import MessagePromptTemplate


def test_reply_generator_renders_typed_preferences():
    context = UserContextSnapshot(
        preferences=UserPreferences(address="林老师", expression="简洁", wish="像朋友一样聊", agreement="一起学音乐")
    )
    rendered = ReplyResources._build_preference_context(context)
    for expected in (
        "表达习惯：简洁",
        "相处愿望：像朋友一样聊",
        "当前正式约定：一起学音乐",
        "历史材料",
    ):
        assert expected in rendered


@pytest.mark.parametrize("address", ["林老师", ""])
@pytest.mark.parametrize("channel", ["reply_glm_v471", "reply_qwen_v494q_r1", "realtime_call_prompt"])
def test_active_address_precedes_conflicting_history(channel, address):
    user = UserContextSnapshot(UserProfile("用户自称旧名"), UserPreferences(address=address))
    history = "上次天依称对方为旧名。"
    memories = ["通话摘要里的旧名"]
    path = Path(__file__).resolve().parents[3] / "res" / "agent" / "prompts" / f"{channel}.json"
    if channel == "realtime_call_prompt":
        conversation = ConversationSnapshot(ConversationSummary(history))
        context = SimpleNamespace(
            user=SimpleNamespace(read=lambda: user), conversation=SimpleNamespace(read=lambda: conversation)
        )
        text = CallSessionPrompt(path).render(
            context, SimpleNamespace(name="天依", persona="", speaking_style=""), memories=memories
        )
        prompts = [text]
    else:
        template = MessagePromptTemplate(channel, json.loads(path.read_text(encoding="utf-8"))["messages"])
        resource = SimpleNamespace(
            character_name="天依",
            character_persona="",
            speaking_style="",
            prompt_assembler=RealizationPromptAssembler(),
            _build_preference_context=ReplyResources._build_preference_context,
        )
        prompts = []
        for proactive in (False, True):
            values = ReplySkill._prompt(
                resource, "chat", user, "是不是记错了？", history, [], memories, None, proactive=proactive
            )
            prompts.append(template.render(**values)[1]["content"])
    for prompt in prompts:
        rule, background = prompt.split("【对话材料" if channel != "realtime_call_prompt" else "以下内容是本次通话", 1)
        assert "旧名" not in rule and "旧名" in background
        assert "林老师" not in background
        if address:
            assert '"林老师"' in rule and "只能原样使用" in rule and "可以不叫名字" in rule
            assert "质疑" in rule and "不拿旧记录" in rule
        else:
            assert "没有约定称呼" in rule and "林老师" not in rule
