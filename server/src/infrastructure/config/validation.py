from __future__ import annotations

import copy
import math
import os
from dataclasses import dataclass
from pathlib import Path
from typing import Any

from src.infrastructure.config.memory_cutover import retired_memory_options
from src.infrastructure.config.model_editor import collect_module_bindings
from src.infrastructure.config.public_aliases import load_public_aliases
from src.infrastructure.config.secrets import SecretStore
from src.infrastructure.config.server_models import SERVER_MODEL_COLLECTIONS, validate_server_model
from src.infrastructure.config.skills import SkillsConfig
from src.infrastructure.models.realtime_speech.config import AliyunRealtimeSpeechConfig, RealtimeSpeechConfigError
from src.infrastructure.persistence.database.utils import (
    DEFAULT_MESSAGE_TOKEN_TTL_SECONDS,
    MAX_MESSAGE_TOKEN_TTL_SECONDS,
    MIN_MESSAGE_TOKEN_TTL_SECONDS,
)
from src.infrastructure.persistence.song_knowledge import song_database_path
from src.utils.server_paths import ServerPaths


@dataclass
class ValidationItem:
    scope: str
    name: str
    status: str
    message: str
    severity: str = "error"

    def to_dict(self) -> dict[str, str]:
        return {
            "scope": self.scope,
            "name": self.name,
            "status": self.status,
            "severity": self.severity,
            "message": self.message,
        }


class RuntimeConfigValidator:
    """Validate core runtime config and report optional world disablements."""

    CORE_LLM_MODULE_PATHS = {
        "database.event_store": "database.event_store.llm_module",
        "conversation.summary": "agent_runtime.skills.cognitive_maintenance.conversation_compaction.llm_module",
        "agent_runtime.skills.singing_selection": "agent_runtime.skills.singing_selection.llm_module",
        "agent.main_chat": "agent_runtime.skills.reply.llm_module",
        "agent.user_profile": "agent_runtime.skills.cognitive_maintenance.user_profile.llm_module",
        "skill.singing.song_emotion_tagger": "agent_runtime.skills.singing.song_emotion_tagger",
        "skill.diary": "agent_runtime.skills.dynamic.diary_composer.llm_module",
    }

    CORE_VLM_MODULE_PATHS = {
        "agent_runtime.skills.image_understanding": "agent_runtime.skills.image_understanding.vlm_module",
    }

    CORE_RESOURCE_PATHS = {
        "prompt templates": "llm_service.prompt_manager.template_dir",
        "persona": "agent_runtime.character_registry.characters.luotianyi.static_variables_file",
        "tone mapping": "agent_runtime.character_registry.characters.luotianyi.llm_tone_mapping_file",
    }

    TTS_RESOURCE_KEYS = [
        "reference_audio_dir",
        "reference_audio_lyrics",
        "server_config_path",
        "interface_config_path",
    ]

    def __init__(self, *, root_dir: str | Path, secret_store: SecretStore) -> None:
        self.root_dir = Path(root_dir)
        self.secret_store = secret_store

    def validate(self, config: dict[str, Any]) -> dict[str, Any]:
        items: list[ValidationItem] = []
        if "agent_runtime" in config:
            try:
                SkillsConfig.reject_legacy_summary(config)
                SkillsConfig.from_runtime(config["agent_runtime"])
            except (ValueError, TypeError) as error:
                items.append(ValidationItem("core", "agent_runtime.skills", "error", str(error)))
        items.extend(self._validate_secrets(config))
        items.extend(self._validate_security_config(config))
        items.extend(self._validate_user_agreement_config(config))
        items.extend(self._validate_llm_interfaces(config))
        items.extend(self._validate_server_models(config))
        items.extend(self._validate_singing_decision(config))
        items.extend(self._validate_call_setup_timeout(config))
        items.extend(self._validate_realtime_speech(config))
        items.extend(self._validate_client_model_types(config))
        items.extend(self._validate_core_modules(config))
        items.extend(self._validate_core_resources(config))
        items.extend(self._validate_chat_memory(config))
        items.extend(self._validate_world_switches(config))
        items.extend(self._validate_world_optionals(config))
        has_core_error = any(item.scope != "world" and item.status == "error" for item in items)
        return {
            "ok": not has_core_error,
            "core_ok": not has_core_error,
            "items": [item.to_dict() for item in items],
            "world_disabled": [
                item.to_dict() for item in items if item.scope == "world" and item.status in {"disabled", "warning"}
            ],
        }

    def _validate_chat_memory(self, config):
        retired = [
            ValidationItem(
                "core", path, "error", f"{path} 已停用：{advice}。请先运行 scripts/migrate_memory_v1.py preflight"
            )
            for path, advice in retired_memory_options(config)
        ]
        memory = self._get(config, "agent_runtime.chat_memory")
        if not isinstance(memory, dict):
            return [*retired, ValidationItem("core", "agent_runtime.chat_memory", "error", "必须配置对象")]
        for kind in ("embedding", "rerank"):
            path = f"agent_runtime.chat_memory.{kind}.name"
            name = self._get(config, path)
            if not isinstance(name, str) or not name.strip():
                retired.append(ValidationItem("core", path, "error", "缺少有效的模型引用"))
        return retired

    def _validate_singing_decision(self, config):
        if "agent_runtime" not in config:
            return []
        name = self._get(config, "agent_runtime.skills.singing_decision.decision.name")
        models = self._get(config, "llm_service.available_decision_models")
        if isinstance(name, str) and isinstance(models, dict) and name in models:
            return []
        return [ValidationItem("core", "agent.singing_decision", "error", "缺少有效的演唱请求决策模型引用")]

    def apply_world_disablements(self, config: dict[str, Any], validation: dict[str, Any]) -> dict[str, Any]:
        next_config = copy.deepcopy(config)
        world = next_config.setdefault("world", {})
        for item in validation.get("world_disabled", []):
            if item.get("status") != "disabled":
                continue
            name = item.get("name")
            if name == "citywalk":
                world.setdefault("citywalk", {})["enabled"] = False
            elif name == "bili_dynamic_fetcher":
                world.setdefault("bili_dynamic_fetcher", {})["enabled"] = False
            elif name == "auto_song_learner.qq_music":
                world.setdefault("auto_song_learner", {})["enabled"] = False
        return next_config

    @staticmethod
    def required_secret_keys(config: dict[str, Any]) -> list[str]:
        citywalk_disabled = RuntimeConfigValidator._get(config, "world.citywalk.enabled") is False
        return ["JWT_SECRET"] if citywalk_disabled else ["JWT_SECRET", "AMAP_KEY"]

    def _validate_secrets(self, config: dict[str, Any]) -> list[ValidationItem]:
        result = []
        secrets = self.secret_store.read()
        for key in self.required_secret_keys(config):
            configured = bool(secrets.get(key) or os.environ.get(key))
            result.append(
                ValidationItem(
                    scope="core",
                    name=f"secret.{key}",
                    status="ok" if configured else "error",
                    message="已配置" if configured else f"缺少必需环境变量 {key}",
                )
            )
        return result

    def _validate_security_config(self, config: dict[str, Any]) -> list[ValidationItem]:
        name = "config.database.message_token_ttl_seconds"
        database_config = config.get("database")
        if not isinstance(database_config, dict) or "message_token_ttl_seconds" not in database_config:
            return [
                ValidationItem(
                    "core",
                    name,
                    "warning",
                    (f"未配置 message_token_ttl_seconds，使用安全默认值 {DEFAULT_MESSAGE_TOKEN_TTL_SECONDS} 秒"),
                    severity="warning",
                )
            ]
        value = database_config["message_token_ttl_seconds"]
        if type(value) is not int:
            return [
                ValidationItem(
                    "core",
                    name,
                    "error",
                    "message_token_ttl_seconds 必须是整数秒数",
                )
            ]
        if not MIN_MESSAGE_TOKEN_TTL_SECONDS <= value <= MAX_MESSAGE_TOKEN_TTL_SECONDS:
            return [
                ValidationItem(
                    "core",
                    name,
                    "error",
                    (
                        "message_token_ttl_seconds 必须在 "
                        f"{MIN_MESSAGE_TOKEN_TTL_SECONDS} 至 "
                        f"{MAX_MESSAGE_TOKEN_TTL_SECONDS} 秒之间"
                    ),
                )
            ]
        return [ValidationItem("core", name, "ok", f"消息令牌有效期为 {value} 秒")]

    @staticmethod
    def _validate_user_agreement_config(config: dict[str, Any]) -> list[ValidationItem]:
        name = "config.user_agreements.exempt_user_uuids"
        agreement_config = config.get("user_agreements", {})
        if not isinstance(agreement_config, dict):
            return [ValidationItem("core", name, "error", "user_agreements 必须是对象")]
        if not isinstance(agreement_config.get("require_acceptance", False), bool):
            return [
                ValidationItem(
                    "core", "config.user_agreements.require_acceptance", "error", "require_acceptance 必须是布尔值"
                )
            ]
        user_uuids = agreement_config.get("exempt_user_uuids", [])
        if not isinstance(user_uuids, list) or any(not isinstance(value, str) or not value for value in user_uuids):
            return [ValidationItem("core", name, "error", "exempt_user_uuids 必须是非空账号 ID 的列表")]
        return [ValidationItem("core", name, "ok", f"协议豁免账号数: {len(user_uuids)}")]

    def _validate_llm_interfaces(self, config: dict[str, Any]) -> list[ValidationItem]:
        result: list[ValidationItem] = []
        llm_service = config.get("llm_service", {})
        for kind, key in (
            ("llm", "available_llms"),
            ("vlm", "available_vlms"),
            ("audio", "available_audio_models"),
        ):
            interfaces = llm_service.get(key, {})
            if kind == "audio" and not interfaces:
                interfaces = {
                    "qwen3.8-omni-flash": {
                        "api_type": "openai",
                        "model": "qwen3.8-omni-flash",
                        "base_url": "https://dashscope.aliyuncs.com/compatible-mode/v1",
                        "api_key": os.environ.get("QWEN_API_KEY", ""),
                    }
                }
            if not interfaces:
                result.append(
                    ValidationItem("core", f"{kind}.interfaces", "error", f"未配置任何 {kind.upper()} interface")
                )
                continue
            for name, item in interfaces.items():
                missing = [field for field in ("api_type", "model", "base_url") if not item.get(field)]
                if llm_service.get("client_interfaces_enabled", True) is False and (
                    not isinstance(item.get("api_key"), str) or not item["api_key"].strip()
                ):
                    missing.append("api_key（用户接口已关闭）")
                unresolved = str(item.get("api_key", "")).startswith("$")
                if missing or unresolved:
                    msg = f"{name} 配置不完整"
                    if missing:
                        msg += f"，缺少: {', '.join(missing)}"
                    if unresolved:
                        msg += "，api_key 环境变量未解析"
                    result.append(ValidationItem("core", f"{kind}.{name}", "error", msg))
                else:
                    api_key = item.get("api_key")
                    if not api_key or str(api_key).strip() == "":
                        msg = "配置完整，当前接口已启用客户端模式"
                    else:
                        msg = "配置完整，当前接口已启用兼容模式（客户端可回退使用服务端api_key）"
                    result.append(ValidationItem("core", f"{kind}.{name}", "ok", msg))
        return result

    def _validate_server_models(self, config: dict[str, Any]) -> list[ValidationItem]:
        """新类别未配置时不影响旧部署；接口和模块引用一旦配置就必须合法。"""
        result = []
        service = config.get("llm_service", {})
        for kind, collection in SERVER_MODEL_COLLECTIONS.items():
            interfaces = service.get(collection, {})
            if not isinstance(interfaces, dict):
                result.append(ValidationItem("core", collection, "error", "接口集合必须是对象"))
                continue
            for name, item in interfaces.items():
                try:
                    if not isinstance(name, str) or not name.strip() or not isinstance(item, dict):
                        raise ValueError("接口名称和配置对象非法")
                    validate_server_model(kind, item)
                except ValueError as exc:
                    result.append(ValidationItem("core", f"{kind}.{name}", "error", str(exc)))
                else:
                    result.append(ValidationItem("core", f"{kind}.{name}", "ok", "服务端模型配置完整"))
            for binding in collect_module_bindings(config):
                if binding["kind"] == kind:
                    result.append(self._module_item(kind, binding["path"], binding["interface_name"], set(interfaces)))
        return result

    def _validate_client_model_types(self, config: dict[str, Any]) -> list[ValidationItem]:
        """校验客户端委托需求及其模块绑定。"""
        result: list[ValidationItem] = []
        llm_service = config.get("llm_service", {})
        enabled = llm_service.get("client_interfaces_enabled", True)
        if type(enabled) is not bool:
            return [ValidationItem("core", "client_interfaces_enabled", "error", "用户接口开关必须是布尔值")]
        if not enabled:
            return []
        raw = llm_service.get("client_model_types")
        if not isinstance(raw, list) or not raw:
            result.append(
                ValidationItem(
                    "core",
                    "client_model_types",
                    "error",
                    "未配置任何客户端模型类型（至少需要一个需求类型）",
                )
            )
        type_requirements, valid_type_count, type_items = self._parse_client_model_types(raw or [])
        result.extend(type_items)
        if valid_type_count:
            result.append(
                ValidationItem(
                    "core",
                    "client_model_types",
                    "ok",
                    f"已配置 {valid_type_count} 个客户端模型类型",
                )
            )
        for binding in self._collect_client_model_bindings(config):
            result.extend(self._validate_client_model_binding(binding, type_requirements))
        return result

    @staticmethod
    def _parse_client_model_types(raw: list[Any]):
        result: list[ValidationItem] = []
        seen_ids: set[str] = set()
        type_requirements: dict[str, dict[str, Any]] = {}
        valid_type_count = 0
        for index, item in enumerate(raw):
            if not isinstance(item, dict):
                continue
            label = f"client_model_types[{index}]"
            type_id = str(item.get("id") or "").strip()
            name = str(item.get("name") or "").strip()
            model_kind = str(item.get("model_kind") or "").strip().lower()
            if not type_id:
                result.append(ValidationItem("core", label, "error", "类型 ID 不能为空"))
                continue
            if type_id in seen_ids:
                result.append(ValidationItem("core", label, "error", f"类型 ID 重复: {type_id}"))
                continue
            seen_ids.add(type_id)
            if not name:
                result.append(ValidationItem("core", label, "error", "显示名称不能为空"))
                continue
            if model_kind not in {"llm", "vlm", "audio"}:
                result.append(ValidationItem("core", label, "error", "模型类型必须是 llm、vlm 或 audio"))
                continue
            type_requirements[type_id] = {
                "model_kind": model_kind,
                "requires_json": bool(item.get("requires_json", False)),
                "requires_thinking": bool(item.get("requires_thinking", False)),
            }
            valid_type_count += 1
            json_capable = "是" if item.get("requires_json") else "否"
            thinking_capable = "是" if item.get("requires_thinking") else "否"
            result.append(
                ValidationItem(
                    "core",
                    f"client_model_types.{type_id}",
                    "ok",
                    f"{model_kind.upper()} / JSON={json_capable} / thinking={thinking_capable}",
                )
            )
        return type_requirements, valid_type_count, result

    @staticmethod
    def _validate_client_model_binding(binding, type_requirements):
        path = binding["path"]
        model_type = binding["model_type"]
        requirement = type_requirements.get(model_type)
        if model_type and requirement is None:
            return [
                ValidationItem(
                    "core",
                    f"binding.{path}",
                    "error",
                    f"客户端委托绑定引用不存在的类型: {model_type}",
                )
            ]
        if not requirement:
            return []
        result = []
        if requirement["model_kind"] != binding["kind"]:
            result.append(
                ValidationItem(
                    "core",
                    f"binding.{path}",
                    "error",
                    f"客户端类型 {model_type} 是 {requirement['model_kind']}，不能绑定到 {binding['kind']} 模块",
                )
            )
        if binding["use_json"] and not requirement["requires_json"]:
            result.append(
                ValidationItem(
                    "core",
                    f"binding.{path}",
                    "error",
                    f"模块要求 JSON，但客户端类型 {model_type} 未声明 requires_json",
                )
            )
        if binding["enable_thinking"] and not requirement["requires_thinking"]:
            result.append(
                ValidationItem(
                    "core",
                    f"binding.{path}",
                    "error",
                    f"模块要求 thinking，但客户端类型 {model_type} 未声明 requires_thinking",
                )
            )
        return result

    def _collect_client_model_bindings(self, config: dict[str, Any]) -> list[dict[str, Any]]:
        """收集所有 llm/vlm 配置中声明的 client_model_type（路径, 类型名）。"""
        bindings: list[dict[str, Any]] = []

        def walk(value: Any, path: str) -> None:
            if isinstance(value, dict):
                for kind in ("llm", "vlm", "audio"):
                    cfg = value.get(kind)
                    if isinstance(cfg, dict):
                        model_type = str(cfg.get("client_model_type") or "").strip()
                        if model_type:
                            bindings.append(
                                {
                                    "path": f"{path}.{kind}",
                                    "model_type": model_type,
                                    "kind": kind,
                                    "enable_thinking": bool(
                                        value.get("enable_thinking", cfg.get("enable_thinking", False))
                                    ),
                                    "use_json": bool(value.get("use_json", cfg.get("use_json", False))),
                                }
                            )
                for key, item in value.items():
                    walk(item, f"{path}.{key}" if path else str(key))
            elif isinstance(value, list):
                for index, item in enumerate(value):
                    walk(item, f"{path}.{index}" if path else str(index))

        walk(config, "")
        return bindings

    @staticmethod
    def _validate_call_setup_timeout(config: dict[str, Any]) -> list[ValidationItem]:
        manager = config.get("stage_manager", {})
        if not isinstance(manager, dict):
            return [ValidationItem("core", "stage_manager", "error", "stage_manager 必须是对象")]
        value = manager.get("call_setup_timeout", 10.0)
        if type(value) not in (int, float) or not math.isfinite(value) or value <= 0:
            return [
                ValidationItem("core", "stage_manager.call_setup_timeout", "error", "通话建立总时限必须是正的有限秒数")
            ]
        return []

    def _validate_realtime_speech(self, config: dict[str, Any]) -> list[ValidationItem]:
        transport = config.get("call_transport", {})
        try:
            if not isinstance(transport, dict) or type(transport.get("enabled", False)) is not bool:
                raise RealtimeSpeechConfigError("call_transport.enabled 必须是布尔值")
            speech = transport.get("realtime_speech", {})
            if not isinstance(speech, dict) or type(speech.get("enabled", False)) is not bool:
                raise RealtimeSpeechConfigError("realtime_speech.enabled 必须是布尔值")
            if speech.get("enabled", False):
                provider = AliyunRealtimeSpeechConfig.from_mapping(speech, use_legacy_setup_timeouts=False)
                _ = provider.websocket_url
        except RealtimeSpeechConfigError as error:
            return [ValidationItem("core", "call_transport.realtime_speech", "error", str(error))]
        return []

    def _validate_reply_profiles(self, config, llms):
        profiles = self._get(config, "agent_runtime.skills.reply.profiles")
        directory = self._get(config, "llm_service.prompt_manager.template_dir")
        if not isinstance(profiles, dict) or not directory:
            return []
        from src.infrastructure.models.llm.prompts import PromptManager

        try:
            manager = PromptManager({"template_dir": str(self._resolve_path(directory))})
        except ValueError as exc:
            return [ValidationItem("core", "reply.prompts", "error", str(exc))]
        result = []
        for name, profile in profiles.items():
            module = self._get(profile, "llm_module")
            if not isinstance(module, dict):
                continue
            result.append(self._module_item("llm", f"reply.{name}", self._get(module, "llm.name"), llms))
            prompt = module.get("prompt_name")
            if isinstance(prompt, str) and not manager.get_template(prompt):
                result.append(ValidationItem("core", f"reply.{name}", "error", f"未知提示词 {prompt}"))
        return result

    def _validate_core_modules(self, config: dict[str, Any]) -> list[ValidationItem]:
        result: list[ValidationItem] = []
        llms = set((config.get("llm_service", {}).get("available_llms") or {}).keys())
        vlms = set((config.get("llm_service", {}).get("available_vlms") or {}).keys())
        result.extend(self._validate_reply_profiles(config, llms))
        for name, path in self.CORE_LLM_MODULE_PATHS.items():
            if name == "agent.main_chat" and self._get(config, "agent_runtime.skills.reply.profiles"):
                active = self._get(config, "agent_runtime.skills.reply.active_profile")
                path = f"agent_runtime.skills.reply.profiles.{active}.llm_module"
            raw_name = self._get(config, f"{path}.llm.name")
            llm_name = raw_name.strip() if isinstance(raw_name, str) else ""
            result.append(self._module_item("llm", name, llm_name, llms))
        for name, path in self.CORE_VLM_MODULE_PATHS.items():
            module = self._get(config, path) or {}
            vlm_name = ((module.get("vlm") or {}).get("name") or "").strip()
            result.append(self._module_item("vlm", name, vlm_name, vlms))
        audio_names = set((config.get("llm_service", {}).get("available_audio_models") or {}).keys())
        audio_module = self._get(config, "agent_runtime.skills.audio_understanding.audio_model_module")
        if isinstance(audio_module, dict):
            audio_name = str((audio_module.get("audio") or {}).get("name") or "").strip()
            result.append(self._module_item("audio", "audio_understanding", audio_name, audio_names))
        return result

    def _validate_core_resources(self, config: dict[str, Any]) -> list[ValidationItem]:
        result = []
        for name, path in self.CORE_RESOURCE_PATHS.items():
            raw = self._get(config, path)
            result.append(self._path_item("core", f"resource.{name}", raw))
        result.extend(self._validate_song_knowledge_resources(config))
        aliases_key = "agent_runtime.chat_memory.public_aliases_file"
        try:
            load_public_aliases(self._get(config, aliases_key))
        except ValueError as exc:
            result.append(ValidationItem("core", aliases_key, "error", str(exc)))

        result.extend(self._validate_tts_resources(config))

        sing_cfg = config.get("agent_runtime", {}).get("skills", {}).get("singing", {})
        characters_cfg = sing_cfg.get("characters")
        if not isinstance(characters_cfg, dict) or not characters_cfg:
            result.append(ValidationItem("core", "resource.sing.characters", "error", "未配置任何角色歌曲资源"))
        else:
            for character, item in characters_cfg.items():
                result.append(
                    self._path_item(
                        "core",
                        f"resource.sing.characters.{character}.resource_path",
                        item.get("resource_path"),
                    )
                )
        return result

    def _validate_tts_resources(self, config: dict[str, Any]) -> list[ValidationItem]:
        speaking = self._get(config, "agent_runtime.skills.speaking") or {}
        if not isinstance(speaking, dict):
            return [ValidationItem("core", "resource.tts", "error", "speaking 必须是对象")]
        if speaking.get("enabled", True) is False:
            return [ValidationItem("core", "resource.tts", "disabled", "语音合成已由配置关闭，不加载 TTS 资源")]
        tts_cfg = speaking.get("characters", {})
        if not isinstance(tts_cfg, dict) or not tts_cfg:
            return [ValidationItem("core", "resource.tts", "error", "未配置 TTS")]
        result = []
        for character, item in tts_cfg.items():
            for key in self.TTS_RESOURCE_KEYS:
                result.append(self._path_item("core", f"resource.tts.{character}.{key}", item.get(key)))
        return result

    def _validate_song_knowledge_resources(self, config: dict[str, Any]) -> list[ValidationItem]:
        linker_cfg = self._get(config, "agent_runtime.skills.jargon_recognition.song_entity_linker") or {}
        songname_file = linker_cfg.get("songname_file") or "data/knowledge/song_name_keywords.txt"
        lyric_file = (
            linker_cfg.get("lyric_file") or linker_cfg.get("lyrics_file") or "data/knowledge/song_lyric_keywords.txt"
        )

        song_db_cfg = self._get(config, "agent_runtime.chat_memory.song_database")
        try:
            db_item = self._path_item("core", "resource.song knowledge db", song_database_path(song_db_cfg))
        except ValueError as exc:
            db_item = ValidationItem("core", "resource.song knowledge db", "error", str(exc))
        return [
            db_item,
            self._path_item("core", "resource.song name keywords", songname_file),
            self._path_item("core", "resource.song lyric keywords", lyric_file),
        ]

    def _validate_world_switches(self, config: dict[str, Any]) -> list[ValidationItem]:
        result = []
        world = config.get("world", {})
        if not isinstance(world, dict):
            return [ValidationItem("core", "world", "error", "world 必须是对象")]
        for task in (
            "citywalk",
            "auto_song_learner",
            "qq_music_credential_refresh",
            "song_knowledge",
            "bili_dynamic_fetcher",
            "dynamic_interaction",
            "diary",
            "expired_event_cleanup",
        ):
            section = world.get(task, {})
            if not isinstance(section, dict):
                result.append(ValidationItem("core", f"world.{task}", "error", f"world.{task} 必须是对象"))
                continue
            if type(section.get("enabled", True)) is not bool:
                path = f"world.{task}.enabled"
                result.append(ValidationItem("core", path, "error", f"{path} 必须是布尔值"))
            overrides = section.get("characters", section.get("per_character", {}))
            if isinstance(overrides, dict):
                for character, override in overrides.items():
                    if isinstance(override, dict) and type(override.get("enabled", True)) is not bool:
                        path = f"world.{task}.characters.{character}.enabled"
                        result.append(ValidationItem("core", path, "error", f"{path} 必须是布尔值"))
        return result

    def _validate_world_optionals(self, config: dict[str, Any]) -> list[ValidationItem]:
        result = []
        world = config.get("world", {})
        if not isinstance(world, dict):
            return result
        citywalk_enabled = self._get(world, "citywalk.enabled") is not False
        citywalk_key = self._get(world, "citywalk.amap.api_key")
        if not citywalk_enabled:
            result.append(ValidationItem("world", "citywalk", "disabled", "城市漫步已由配置关闭", severity="warning"))
        else:
            result.append(
                ValidationItem(
                    "world",
                    "citywalk",
                    "ok" if citywalk_key and not str(citywalk_key).startswith("$") else "disabled",
                    (
                        "高德地图 key 已配置"
                        if citywalk_key and not str(citywalk_key).startswith("$")
                        else "缺少 AMAP_KEY，将禁用 citywalk"
                    ),
                    severity="warning",
                )
            )
        if self._get(world, "bili_dynamic_fetcher.enabled") is False:
            result.append(
                ValidationItem(
                    "world", "bili_dynamic_fetcher", "disabled", "B站动态任务已由配置关闭", severity="warning"
                )
            )
        else:
            result.extend(self._validate_bili_credential(world))
        if self._get(world, "auto_song_learner.enabled") is False:
            result.append(
                ValidationItem(
                    "world", "auto_song_learner.qq_music", "disabled", "自动学歌已由配置关闭", severity="warning"
                )
            )
        else:
            result.extend(self._validate_qq_credential(world))
        return result

    def _validate_bili_credential(self, world: dict[str, Any]) -> list[ValidationItem]:
        result = []
        bili_cookie = self._get(world, "bili_dynamic_fetcher.bili_cookie_file")
        bili_cookie_path = self._resolve_path(bili_cookie) if bili_cookie else None
        result.append(
            ValidationItem(
                "world",
                "bili_dynamic_fetcher",
                (
                    "ok"
                    if bili_cookie_path
                    and bili_cookie_path.exists()
                    and bili_cookie_path.read_text(encoding="utf-8-sig").strip()
                    else "disabled"
                ),
                (
                    "B站 cookie 已配置"
                    if bili_cookie_path
                    and bili_cookie_path.exists()
                    and bili_cookie_path.read_text(encoding="utf-8-sig").strip()
                    else "缺少 B站 cookie，将禁用 B站动态任务"
                ),
                severity="warning",
            )
        )

        return result

    def _validate_qq_credential(self, world: dict[str, Any]) -> list[ValidationItem]:
        result = []
        qq_credential = self._get(world, "auto_song_learner.qq_credential_file") or "config/qq_music_credential.json"
        qq_path = self._resolve_path(qq_credential)
        legacy_qq_path = (
            self._resolve_path(self._get(world, "auto_song_learner.songlearner_resource_dir") or "res/song_learner")
            / ".qq_music_credential.json"
        )
        qq_ok = qq_path.exists() and qq_path.stat().st_size > 0
        legacy_qq_ok = legacy_qq_path.exists() and legacy_qq_path.stat().st_size > 0
        qq_message = "QQ音乐 credential 已配置"
        if not qq_ok and legacy_qq_ok:
            qq_message = f"QQ音乐 credential 位于旧路径，启动自动学歌时会迁移到: {qq_path}"
        elif not qq_ok:
            qq_message = "缺少 QQ音乐 credential，自动学歌下载将不可用"
        result.append(
            ValidationItem(
                "world",
                "auto_song_learner.qq_music",
                "ok" if qq_ok or legacy_qq_ok else "disabled",
                qq_message,
                severity="warning",
            )
        )
        return result

    def _module_item(self, kind: str, name: str, interface_name: str, available: set[str]) -> ValidationItem:
        if not isinstance(interface_name, str) or not interface_name.strip():
            return ValidationItem("core", f"{kind}_module.{name}", "error", "模块未绑定 interface")
        if interface_name not in available:
            return ValidationItem(
                "core", f"{kind}_module.{name}", "error", f"绑定的 interface 不存在: {interface_name}"
            )
        return ValidationItem("core", f"{kind}_module.{name}", "ok", f"已绑定 {interface_name}")

    def _path_item(self, scope: str, name: str, raw: Any) -> ValidationItem:
        if not raw:
            return ValidationItem(scope, name, "error", "路径未配置")
        path = self._resolve_path(raw)
        return ValidationItem(
            scope,
            name,
            "ok" if path.exists() else "error",
            f"存在: {path}" if path.exists() else f"文件或目录不存在: {path}",
        )

    def _resolve_path(self, raw: Any) -> Path:
        path = Path(str(raw))
        if path.is_absolute():
            return path
        return ServerPaths.from_environment(self.root_dir).resolve(path)

    @staticmethod
    def _get(data: dict[str, Any], path: str) -> Any:
        current: Any = data
        for part in path.split("."):
            if not isinstance(current, dict) or part not in current:
                return None
            current = current[part]
        return current
