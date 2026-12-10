"""旧版归档到统一记忆正本的单向映射。"""

from ._v2 import CHAT, MEMORY, validate_payload


def convert_v1(payload, canonical_rows):
    """复用离线迁移映射，由正本转换核对旧边并写入可表达的回复。"""
    v2 = {key: value for key, value in payload.items() if key != "memory_edges"}
    v2.update(version=2, **{key: [] for key in (*CHAT, *MEMORY)})
    v2["memories"] = []
    if payload["scope"] != "chat":
        v2.update(canonical_rows(payload))
    return validate_payload(v2)
