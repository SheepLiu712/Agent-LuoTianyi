"""统一技能配置的解析与旧配置迁移检查。"""

from copy import deepcopy
from dataclasses import dataclass
from typing import Any

_SKILL_NODES = frozenset(
    {
        "reply",
        "memory_write",
        "memory_retrieval",
        "cognitive_maintenance",
        "call_summary",
        "dynamic",
        "diary",
        "jargon_recognition",
        "explicit_memory_intent",
        "speaking",
        "singing",
        "singing_decision",
        "singing_selection",
        "image_understanding",
        "audio_understanding",
        "touch_reaction",
        "prepared_speech",
    }
)


@dataclass(frozen=True)
class SkillsConfig:
    """配置加载阶段校验后的技能节点；不包含连接与角色注册配置。"""

    values: dict[str, Any]

    @staticmethod
    def reject_legacy_summary(config: dict[str, Any]) -> None:
        if "conversation_service" in config.get("chat_session_manager", {}):
            raise ValueError(
                "chat_session_manager.conversation_service 已停用，请迁移到 "
                "agent_runtime.skills.cognitive_maintenance.conversation_compaction"
            )

    @classmethod
    def from_runtime(cls, runtime: dict[str, Any]) -> "SkillsConfig":
        cls._reject_runtime_legacy(runtime)
        values = runtime.get("skills")
        if not isinstance(values, dict):
            raise TypeError("agent_runtime.skills 必须是字典")
        cls._reject_skill_legacy(values)
        cls._validate_skill_nodes(values)
        if type(values.get("speaking", {}).get("enabled", True)) is not bool:
            raise TypeError("agent_runtime.skills.speaking.enabled 必须是布尔值")
        for key in ("reply", "memory_write"):
            cls.require_model(values.get(key, {}), f"agent_runtime.skills.{key}")
        cls.require_singing_selection(values.get("singing_selection", {}))
        maintenance = values.get("cognitive_maintenance", {})
        cls.require_model(
            maintenance.get("user_profile", {}), "agent_runtime.skills.cognitive_maintenance.user_profile"
        )
        for skill, operation in (
            ("dynamic", "dynamic_composer"),
            ("dynamic", "dynamic_replier"),
            ("dynamic", "diary_composer"),
        ):
            if operation in values.get(skill, {}):
                cls.require_model(values[skill][operation], f"agent_runtime.skills.{skill}.{operation}")
        if "diary_llm" in values.get("diary", {}):
            raise ValueError("agent_runtime.skills.diary.diary_llm 请迁移到 skills.dynamic.diary_composer")
        return cls(deepcopy(values))

    @staticmethod
    def _validate_skill_nodes(values):
        for key, value in values.items():
            if key not in _SKILL_NODES:
                raise ValueError(f"agent_runtime.skills.{key} 未定义，请检查名称或迁移旧技能配置")
            if not isinstance(value, dict):
                raise TypeError(f"agent_runtime.skills.{key} 必须是字典")

    @staticmethod
    def _reject_skill_legacy(values):
        if "response_composition" in values:
            raise ValueError("agent_runtime.skills.response_composition 已删除，回复编排由 Handler 显式执行")
        if "text_preprocessing" in values:
            raise ValueError("agent_runtime.skills.text_preprocessing 请迁移到 skills.jargon_recognition")
        if "call_recall" in values:
            raise ValueError("agent_runtime.skills.call_recall 已删除，通话每轮使用通用记忆检索")
        if "conversation_compaction" in values:
            raise ValueError("agent_runtime.skills.conversation_compaction 请迁移到 skills.cognitive_maintenance")

    @staticmethod
    def _reject_runtime_legacy(runtime):
        obsolete = ("agent", "prepared_speech", "reply_composition")
        for key in obsolete:
            if key in runtime:
                raise ValueError(f"agent_runtime.{key} 已停用，请迁移到 agent_runtime.skills")
        for character_id, profile in runtime.get("character_registry", {}).get("characters", {}).items():
            if "touch" in profile.get("reflex", {}):
                raise ValueError(
                    f"agent_runtime.character_registry.characters.{character_id}.reflex.touch 已停用，"
                    "请迁移到 agent_runtime.skills.touch_reaction.characters"
                )

    @staticmethod
    def require_model(config: dict[str, Any], path: str) -> dict[str, Any]:
        module = config.get("llm_module") if isinstance(config, dict) else None
        reference = module.get("llm") if isinstance(module, dict) else None
        if (
            not isinstance(reference, dict)
            or not isinstance(reference.get("name"), str)
            or not reference["name"].strip()
        ):
            raise ValueError(f"{path}.llm_module.llm.name 缺失，请配置模型引用")
        return module

    @classmethod
    def require_singing_selection(cls, config: dict[str, Any]) -> dict[str, Any]:
        path = "agent_runtime.skills.singing_selection"
        module = cls.require_model(config, path)
        if not isinstance(module.get("prompt_name"), str) or not module["prompt_name"].strip():
            raise ValueError(f"{path}.llm_module.prompt_name 缺失，请配置选歌提示模板")
        llm = module["llm"]
        for key, expected in (("enable_thinking", False), ("use_json", True), ("stream", False)):
            if llm.get(key) is not expected:
                raise ValueError(f"{path}.llm_module.llm.{key} 必须为 {expected}")
        params = llm.get("params")
        max_tokens = params.get("max_tokens") if isinstance(params, dict) else None
        if type(max_tokens) is not int or max_tokens <= 0:
            raise ValueError(f"{path}.llm_module.llm.params.max_tokens 必须是正整数")
        for key in ("model_context_window", "output_reserve"):
            if type(config.get(key)) is not int or config[key] <= 0:
                raise ValueError(f"{path}.{key} 必须是正整数")
        if max(max_tokens, config["output_reserve"]) >= config["model_context_window"]:
            raise ValueError(f"{path}.model_context_window 必须大于输出预留")
        return module

    def get(self, key: str) -> dict[str, Any]:
        return self.values.get(key, {})
