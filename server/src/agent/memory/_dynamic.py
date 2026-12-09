"""动态检索与候选复用共享的权限与排序规则。"""

import asyncio
from collections import defaultdict

from .contracts import DynamicPermissionReader, MemoryAccess


async def dynamic_allowed(
    reader: DynamicPermissionReader | None,
    access: MemoryAccess,
    objects: dict,
    nodes: dict,
    scopes: tuple[str, ...] | None = None,
) -> set[str]:
    """只检查本次涉及的业务原帖与评论标识，独立于记忆索引状态。"""
    threads = defaultdict(list)
    for key, node in nodes.items():
        obj = objects[node["object_id"]]
        if obj["kind"] == "dynamic_thread":
            threads[obj["source_record_id"]].append((key, node))
    if not threads or reader is None:
        return set(nodes) - {key for rows in threads.values() for key, _ in rows}
    return await asyncio.to_thread(_read_threads, reader, access, threads, set(nodes), scopes)


def _read_threads(reader, access, threads, allowed, scopes):
    for post_id, rows in threads.items():
        comments = {
            node["material_map"][0]["source_record_id"] for _, node in rows if node["content_kind"] == "comment"
        }
        mode, allowed_comments = reader.read_memory_permissions(access.user_id, access.character_id, post_id, comments)
        allowed.difference_update(key for key, node in rows if not _node_allowed(node, mode, allowed_comments, scopes))
    return allowed


def _node_allowed(node, post_mode, allowed_comments, scopes):
    if post_mode is None:
        return False
    if node["content_kind"] == "comment":
        return node["material_map"][0]["source_record_id"] in allowed_comments
    if post_mode == "private" and node["visibility"] == "public":
        # 业务层收紧权限后，旧投影不能继续代表公共范围。
        return scopes is None or "user" in scopes
    return True


def dynamic_order(node: dict) -> tuple:
    material = node["material_map"][0]
    return (node["content_kind"] != "post", node["occurred_at"] or "", material["source_record_id"], node["id"])
