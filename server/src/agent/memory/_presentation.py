"""将内部内容映射为公开正文，并按序列化容量截断。"""

import json
from dataclasses import asdict, dataclass, replace
from datetime import datetime
from typing import Callable
from zoneinfo import ZoneInfo

from .contracts import MemoryCandidate, MemoryCandidates, MemoryContentView, MemoryNodeRef, MemoryObjectView


@dataclass(frozen=True)
class MemorySearchConfig:
    """count_tokens 由回复链分词器提供，计量统一候选序列化文本。"""

    count_tokens: Callable[[str], int]
    max_candidates_limit: int = 100
    max_returned_nodes: int = 200
    max_returned_tokens: int = 16000
    pool_size: int = 40
    max_rerank_input_tokens: int = 32000

    def __post_init__(self) -> None:
        if not callable(self.count_tokens):
            raise TypeError("count_tokens must be callable")
        for value in (
            self.max_candidates_limit,
            self.max_returned_nodes,
            self.max_returned_tokens,
            self.pool_size,
            self.max_rerank_input_tokens,
        ):
            if type(value) is not int or value <= 0:
                raise ValueError("search capacities must be positive integers")
        for reasons in ((), ("node_limit",), ("token_limit",), ("token_limit", "node_limit")):
            if token_count(MemoryCandidates((), bool(reasons), reasons), self) > self.max_returned_tokens:
                raise ValueError("search token capacity cannot hold the empty result envelope")


def serialize_candidates(result: MemoryCandidates) -> str:
    """回复编排可复用的 JSON 文本；计数包含身份标签、作者与截断标记。"""
    return json.dumps(asdict(result), ensure_ascii=False, separators=(",", ":"), default=lambda d: d.isoformat())


def candidate(node: dict, obj: dict) -> MemoryCandidate:
    """按原始消息映射恢复正文顺序、作者和时间，不公开材料位置。"""
    materials = tuple(
        MemoryContentView(
            MemoryNodeRef("content", node["id"]),
            node["content"][m["start"] : m["end"]],
            m["speaker"],
            m["speaker_id"],
            datetime.fromisoformat(m["occurred_at"]) if m["occurred_at"] else None,
        )
        for m in node["material_map"]
    )
    if obj["kind"] == "song" and len(materials) != 1:
        raise ValueError("song content requires a single stored material")
    if not materials or any(not m.text for m in materials):
        raise ValueError("invalid stored material mapping")
    occurred_at = datetime.fromisoformat(obj["occurred_at"]) if obj["occurred_at"] else None
    title = None
    if obj["kind"] == "citywalk":
        title = (
            f"城市漫步（{occurred_at.astimezone(ZoneInfo('Asia/Shanghai')):%Y-%m-%d}）" if occurred_at else "城市漫步"
        )
    return MemoryCandidate(
        MemoryObjectView(
            MemoryNodeRef("object", obj["id"]),
            obj["kind"],
            title,
            occurred_at,
        ),
        node["content_kind"],
        materials,
    )


def citywalk_order(node: dict) -> tuple:
    """跨报告按发生时间、原始报告与材料位置排序，未知时间排在末尾。"""
    return (
        node["occurred_at"] is None,
        node["occurred_at"] or "",
        node["material_map"][0]["report_id"],
        node["position"],
        node["id"],
    )


def token_count(result: MemoryCandidates, config: MemorySearchConfig) -> int:
    """使用回复链提供的分词器计量实际返回信封。"""
    size = config.count_tokens(serialize_candidates(result))
    if type(size) is not int or size < 0:
        raise ValueError("token counter must return a nonnegative integer")
    return size


def prefix(item: MemoryCandidate, length: int) -> MemoryCandidate:
    """保留跨消息的原文前缀，不生成新正文或丢失说话者。"""
    kept = []
    for material in item.materials:
        if length <= 0:
            break
        text = material.text[:length]
        kept.append(replace(material, text=text))
        length -= len(text)
    return replace(item, materials=tuple(kept), truncated=True)


def limit_candidates(items: list[MemoryCandidate], config: MemorySearchConfig, association: str) -> MemoryCandidates:
    """按确定顺序裁剪，计数包含实际返回标签、作者与截断标记。"""
    node_limited = len(items) > config.max_returned_nodes
    capped = items[: config.max_returned_nodes]
    result = MemoryCandidates(tuple(capped), node_limited, ("node_limit",) if node_limited else ())
    if token_count(result, config) <= config.max_returned_tokens:
        if node_limited and association == "none":
            raise ValueError("search return node capacity exceeded")
        return result
    if association == "none":
        raise ValueError("search return token capacity exceeded")
    reasons = ("token_limit", "node_limit") if node_limited else ("token_limit",)
    kept: list[MemoryCandidate] = []
    for item in capped:
        if token_count(MemoryCandidates(tuple(kept + [item]), True, reasons), config) <= config.max_returned_tokens:
            kept.append(item)
            continue
        # 分词计数不保证随前缀长度单调；倒序检查确保最长可容纳原文。
        for length in range(sum(len(m.text) for m in item.materials) - 1, 0, -1):
            cut = prefix(item, length)
            result = MemoryCandidates(tuple(kept + [cut]), True, reasons)
            if token_count(result, config) <= config.max_returned_tokens:
                kept.append(cut)
                break
        break
    # 配置初始化已保证空结果及截断原因可以容纳在预算内。
    return MemoryCandidates(tuple(kept), True, reasons)
