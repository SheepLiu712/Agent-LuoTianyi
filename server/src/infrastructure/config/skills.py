"""统一技能配置的解析与旧配置迁移检查。"""

from copy import deepcopy
from dataclasses import dataclass
from typing import Any

_SKILL_NODES = frozenset(
    {
        "reply",
        "cognitive_maintenance",
        "call_summary",
        "dynamic",
        "diary",
        "jargon_recognition",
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
        cls.resolve_reply_profile(values.get("reply", {}))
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

    @classmethod
    def resolve_reply_profile(cls, config: dict) -> dict:
        path = "agent_runtime.skills.reply"
        if not isinstance(config, dict):
            raise ValueError(f"{path} 必须是字典")
        if "profiles" not in config and "active_profile" not in config:
            cls.require_model(config, path)
            return config
        profiles = config.get("profiles")
        if not isinstance(profiles, dict) or not profiles or "llm_module" in config:
            raise ValueError(f"{path}.profiles 必须是非空字典，不能与 llm_module 混用")
        for name, profile in profiles.items():
            cls._validate_reply_profile(profile, f"{path}.profiles.{name}")
        cls._validate_reply_characters(config.get("characters", {}), profiles, path)
        active = config.get("active_profile")
        if not isinstance(active, str) or not active.strip() or active not in profiles:
            raise ValueError(f"{path}.active_profile 无效: {active}")
        return profiles[active]

    @staticmethod
    def _validate_reply_characters(characters, profiles, path):
        if not isinstance(characters, dict):
            raise ValueError(f"{path}.characters 必须是字典")
        for key, override in characters.items():
            if not isinstance(override, dict) or not isinstance(override.get("active_profile"), str):
                raise ValueError(f"{path}.characters.{key}.active_profile 无效")
            if set(override) != {"active_profile"} or override["active_profile"] not in profiles:
                raise ValueError(f"{path}.characters.{key} 只能选择已有的 active_profile")

    @classmethod
    def _validate_reply_profile(cls, profile, path):
        module = cls.require_model(profile, path)
        if not isinstance(module.get("prompt_name"), str) or not module["prompt_name"].strip():
            raise ValueError(f"{path}.llm_module.prompt_name 缺失")
        llm = module["llm"]
        if llm.get("stream", True) is not True or llm.get("use_json", False) is not False:
            raise ValueError(f"{path} 要求流式文本输出")
        params = llm.get("params", {})
        if not isinstance(params, dict) or type(llm.get("enable_thinking", False)) is not bool:
            raise ValueError(f"{path} 生成参数错误")
        window = profile.get("model_context_window", 128000)
        reserve = profile.get("reply_output_reserve", 8192)
        capacities = (
            window,
            reserve,
            profile.get("reply_prompt_limit", window),
            params.get("max_tokens", reserve),
            params.get("max_completion_tokens", reserve),
        )
        if any(type(n) is not int or n <= 0 for n in capacities):
            raise ValueError(f"{path} 容量参数必须为正整数")
        if max(reserve, params.get("max_tokens", reserve), params.get("max_completion_tokens", reserve)) >= window:
            raise ValueError(f"{path} 未保留输入容量")
        for key, upper in (("temperature", 2), ("top_p", 1)):
            value = params.get(key, 1)
            if type(value) not in (float, int) or not 0 <= value <= upper:
                raise ValueError(f"{path}.llm_module.llm.params.{key} 无效")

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
