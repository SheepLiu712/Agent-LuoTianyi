"""Release configuration and database declarations, without importing the application."""

import copy
import json
import re
from pathlib import PurePosixPath
from urllib.parse import urlsplit

SCHEMA = "src/utils/database_schema.json"
TEMPLATE = "config/config.json.template"
CONFIG = "config/config.json"
MIGRATOR = "scripts/deploy/release/migrate_database.py"
DATABASE_VERSIONS = {"main": 1, "songs": 2}


def validate_config(value):
    if isinstance(value, list):
        for item in value:
            validate_config(item)
    if not isinstance(value, dict):
        return
    for key, item in value.items():
        if key.lower() in {"api_key", "password", "secret", "token", "cookie", "access_token", "refresh_token"}:
            if item and (not isinstance(item, str) or not re.fullmatch(r"\$[A-Z_][A-Z0-9_]*", item)):
                raise ValueError(f"发布配置中的 {key} 必须使用环境变量引用")
        validate_config(item)


def seed_public_aliases(release, target):
    name = "public_term_aliases.json"
    destination = target / name
    if destination.exists():
        return
    seed = (release / "config" / name).read_bytes()
    try:
        stream = destination.open("xb")
    except FileExistsError:
        return
    with stream:
        stream.write(seed)


def database_paths(config):
    main = config["database"]
    agent = config["agent_runtime"]
    songs = agent.get("chat_memory", {}).get("song_database")
    if songs is None:
        # 已安装的旧版本配置仍用于部署前核对数据库位置。
        songs = agent["skills"]["knowledge"]["song_database"]
    paths = {}
    for kind, folder, filename in (
        ("main", main["sql_db_folder"], main["sql_db_file"]),
        ("songs", songs["db_folder"], songs["db_file"]),
    ):
        path = PurePosixPath(folder) / filename
        if path.is_absolute() or ".." in path.parts or path.parts[0] != "data" or "\\" in str(path):
            raise ValueError("发布数据库路径必须位于实例 data/ 内")
        paths[kind] = str(path)
    if len(set(paths.values())) != len(paths):
        raise ValueError("不同数据库不能映射到同一文件")
    return paths


def declarations(files):
    config = json.loads(files[CONFIG])
    validate_config(config)
    schema = json.loads(files[SCHEMA])
    if schema["schema_version"] != 1:
        raise ValueError("不支持的数据库契约版本")
    definitions = schema["databases"]
    versions = {kind: requirement["version"] for kind, requirement in definitions.items()}
    legacy = versions == {"main": 1, "songs": 1} and all(
        requirement.keys() == {"version", "tables"} for requirement in definitions.values()
    )
    if not legacy and versions != DATABASE_VERSIONS:
        raise ValueError(f"不支持的数据库目标版本：{versions}")
    paths = database_paths(config)
    databases = {}
    for kind, requirement in definitions.items():
        if not requirement["tables"]:
            raise ValueError(f"{kind} 缺少数据库表契约")
        databases[kind] = {**requirement, "path": paths[kind]}
    migrations = (
        [{"from": 0, "to": 1, "entrypoint": MIGRATOR}]
        if legacy
        else [
            {"kind": kind, "from": source, "to": DATABASE_VERSIONS[kind], "entrypoint": MIGRATOR}
            for kind, source in (("main", 0), ("songs", 0), ("songs", 1))
        ]
    )
    return {
        "configuration": {"source": CONFIG, "target": CONFIG, "policy": "replace_file_only"},
        "databases": databases,
        "database_migrations": migrations,
    }


def effective_config(config, instance):
    """实例单独决定监听端口及已离线迁移的记忆索引版本。"""
    result = copy.deepcopy(config)
    result["is_debug"] = instance.get("is_debug", result["is_debug"])
    if type(result["is_debug"]) is not bool:
        raise ValueError("实例 is_debug 必须是布尔值")
    key = "debug_port" if result["is_debug"] else "production_port"
    result["server"][key] = urlsplit(instance["health_url"]).port or 80
    if "chat_memory_chunker_version" in instance:
        version = instance["chat_memory_chunker_version"]
        if version != "turn-2048-v1":
            raise ValueError("不支持的实例记忆分片版本")
        result["agent_runtime"]["chat_memory"]["index"]["chunker_version"] = version
    return result
