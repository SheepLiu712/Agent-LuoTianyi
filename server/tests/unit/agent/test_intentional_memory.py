"""保留旧意图识别器的独立配置契约，聊天入口改由 A03 验收。"""

from src.agent.skills.cognitive import ExplicitMemoryIntentSkill


def test_explicit_intent_config_extends_legacy_phrases_and_can_disable_detection():
    enabled = ExplicitMemoryIntentSkill({"enabled": True, "phrases": ["帮我记下"]})
    disabled = ExplicitMemoryIntentSkill({"enabled": False, "phrases": ["帮我记下"]})

    assert enabled.detect("帮我记下：我喜欢茉莉花茶") == "我喜欢茉莉花茶"
    assert enabled.detect("记一下我喜欢乌龙茶") == "我喜欢乌龙茶"
    assert disabled.detect("请记住我喜欢乌龙茶") is None
