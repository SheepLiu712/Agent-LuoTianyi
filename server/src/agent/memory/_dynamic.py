"""动态检索与候选复用共享的权限与排序规则。"""

import asyncio
from collections import defaultdict

from src.domain.dynamic_access import DynamicDenial

from .contracts import DynamicPermissionReader, MemoryAccess


async def dynamic_allowed(reader, access, objects, nodes, scopes) -> set[str]:
    return set(nodes) - (await dynamic_denials(reader, access, objects, nodes, scopes)).keys()


async def dynamic_denials(
    reader: DynamicPermissionReader | None,
    access: MemoryAccess,
    objects: dict,
    nodes: dict,
    scopes: tuple[str, ...],
) -> dict[str, DynamicDenial]:
    """只检查本次涉及的业务原帖与评论标识，独立于记忆索引状态。"""
    threads = defaultdict(list)
    for key, node in nodes.items():
        obj = objects[node["object_id"]]
        if obj["kind"] == "dynamic_thread":
            threads[obj["source_record_id"]].append((key, node))
    if not threads:
        return {}
    if reader is None:
        return {key: "access_revoked" for rows in threads.values() for key, _ in rows}
    return await asyncio.to_thread(_read_threads, reader, access, threads, scopes)


def _read_threads(reader, access, threads, scopes):
    denied = {}
    for post_id, rows in threads.items():
        comments = {
            node["material_map"][0]["source_record_id"] for _, node in rows if node["content_kind"] == "comment"
        }
        mode, states = reader.read_memory_permissions(access.user_id, access.character_id, post_id, comments)
        for key, node in rows:
            reason = _node_denial(node, mode, states, scopes)
            if reason is not None:
                denied[key] = reason
    return denied


def _node_denial(node, post_mode, states, scopes):
    if post_mode in ("unavailable", "access_revoked"):
        return post_mode
    if node["content_kind"] == "comment":
        state = states[node["material_map"][0]["source_record_id"]]
        return None if state == "allowed" else state
    effective_scope = {"global": "public", "private": "user"}[post_mode]
    return None if effective_scope in scopes else "access_revoked"


def dynamic_order(node: dict) -> tuple:
    material = node["material_map"][0]
    return (node["content_kind"] != "post", node["occurred_at"] or "", material["source_record_id"], node["id"])
