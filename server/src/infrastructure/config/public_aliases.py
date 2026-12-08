"""解析管理员维护的公共术语配置。"""

import json
from dataclasses import dataclass

from src.utils.server_paths import resolve_server_path


@dataclass(frozen=True)
class PublicTermAlias:
    alias: str
    canonical_name: str
    description: str


def load_public_aliases(filename: str) -> tuple[PublicTermAlias, ...]:
    if not isinstance(filename, str) or not filename.strip():
        raise ValueError("public_aliases_file 必须是非空文件路径")
    path = resolve_server_path(filename)
    try:
        entries = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, UnicodeError, ValueError) as exc:
        raise ValueError(f"无法读取公共术语别名库 {path}: {exc}") from exc
    if not isinstance(entries, list):
        raise ValueError("公共术语别名库必须是数组")
    aliases = {}
    fields = ("alias", "canonical_name", "description")
    for index, entry in enumerate(entries):
        if not isinstance(entry, dict) or not all(isinstance(entry.get(field), str) for field in fields):
            raise ValueError(f"公共术语别名第 {index + 1} 项的字段必须是字符串")
        alias, canonical, description = (entry[field].strip() for field in fields)
        if not alias or not canonical:
            raise ValueError(f"公共术语别名第 {index + 1} 项的称谓和规范名称不能为空")
        if alias in aliases:
            raise ValueError(f"公共术语别名重复: {alias}")
        aliases[alias] = PublicTermAlias(alias, canonical, description)
    return tuple(aliases.values())
