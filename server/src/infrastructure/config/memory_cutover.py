"""生产启动与离线迁移共用的退役记忆配置清单。"""

RETIRED_PATHS = {
    "agent_runtime.vector_store": "保留旧向量库供离线迁移，运行时使用 agent_runtime.chat_memory",
    "database.vector_store": "保留旧向量库供离线迁移，运行时使用 agent_runtime.chat_memory",
    "database.memory_store": "移除旧记忆正本写入模型配置",
}
RETIRED_SKILLS = {
    "explicit_memory_intent": "移除显式记忆意图配置",
    "memory_write": "移除旧记忆写入模型配置",
    "memory_retrieval": "移除旧记忆检索配置，使用 agent_runtime.chat_memory",
}
SKILL_PATHS = (("skills",), ("agent_runtime", "skills"))
HISTORICAL_KEYS = {
    "explicit_memory_intent": "移除显式记忆意图配置",
    "topic_extractor": "核对并移除旧普通提取器配置",
    "embedding_model": "将旧向量库参数映射为显式嵌入模型配置",
    "memory_extractor": "核对并移除旧事实提取配置",
}


def retired_memory_options(config, path=(), *, historical=False):
    if isinstance(config, dict):
        for key, value in sorted(config.items()):
            parts = (*path, key)
            name = ".".join(parts)
            # 仅扫描配置结构，避免把用户可自定义的模型名或角色 ID 视为旧键。
            advice = RETIRED_PATHS.get(name)
            if path in SKILL_PATHS:
                advice = RETIRED_SKILLS.get(key)
            if historical or path in ((), ("database",), ("agent_runtime",), *SKILL_PATHS):
                advice = advice or HISTORICAL_KEYS.get(key)
            if advice:
                yield name, advice
            yield from retired_memory_options(value, parts, historical=historical)
    elif isinstance(config, list):
        for position, value in enumerate(config):
            yield from retired_memory_options(value, (*path, str(position)), historical=historical)


def require_chat_memory(config):
    retired = next(retired_memory_options(config), None)
    if retired:
        path, advice = retired
        raise ValueError(f"{path} 已停用：{advice}。请先运行 scripts/migrate_memory_v1.py preflight")
    runtime = config.get("agent_runtime")
    if not isinstance(runtime, dict) or not isinstance(runtime.get("chat_memory"), dict):
        raise ValueError("服务端启动必须配置 agent_runtime.chat_memory")
    return runtime
