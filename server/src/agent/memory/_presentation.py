"""将内部内容映射为公开正文，并按序列化容量截断。"""

import json
from dataclasses import asdict, dataclass, replace
from datetime import datetime
from typing import Callable
from zoneinfo import ZoneInfo

from .contracts import (
    MemoryCandidate,
    MemoryCandidates,
    MemoryContentView,
    MemoryNodeRef,
    MemoryObjectView,
    SelectedMemories,
)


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
    # 诊断计数随批次交接，不进入候选正文及原有容量计算。
    body = asdict(result)
    del body["counts"]
    return _serialize(body)


def _serialize(result: dict | MemoryCandidate) -> str:
    return json.dumps(
        asdict(result) if isinstance(result, MemoryCandidate) else result,
        ensure_ascii=False,
        separators=(",", ":"),
        default=lambda d: d.isoformat(),
    )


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
    return _count(serialize_candidates(result), config)


def _count(text: str, config: MemorySearchConfig) -> int:
    size = config.count_tokens(text)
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
    # 复用已接受的 JSON 前缀，仍对完整信封计数，避免跨字段分词误差。
    head, tail = serialize_candidates(MemoryCandidates((), True, reasons)).split("[]", 1)
    head += "["
    tail = "]" + tail
    kept = []
    for item in capped:
        encoded = _serialize(item)
        if _count(head + encoded + tail, config) <= config.max_returned_tokens:
            kept.append(item)
            head += encoded + ","
            continue
        cut = _longest_prefix(item, head, tail, config)
        if cut is not None:
            kept.append(cut)
        break
    return MemoryCandidates(tuple(kept), True, reasons)


def _longest_prefix(item: MemoryCandidate, head: str, tail: str, config: MemorySearchConfig) -> MemoryCandidate | None:
    def fits(part):
        return _count(head + _serialize(part) + tail, config) <= config.max_returned_tokens

    end = sum(len(m.text) for m in item.materials) - 1
    if config.count_tokens is len:
        # 仅字符计数保证 JSON 前缀长度单调，包含转义字符也成立。
        low, high = 0, end
        while low < high:
            mid = (low + high + 1) // 2
            if fits(prefix(item, mid)):
                low = mid
            else:
                high = mid - 1
        return prefix(item, low) if low else None
    # 真实分词器可能把更长前缀编码得更短，不能二分。
    for length in range(end, 0, -1):
        part = prefix(item, length)
        if fits(part):
            return part
    return None


def render_selected(selected: SelectedMemories) -> list[str]:
    lines = []
    if selected.source_truncated:
        lines.append("本次记忆召回有截断或缺项，仅提供可用片段；不要声称内容完整或据此断定没有相关记忆。")
    if any(item.reason == "budget" for item in selected.excluded):
        lines.append("回复记忆预算省略了部分相关材料。请勿据此断定没有相关记忆或宣称材料完整。")
    if selected.items:
        lines.append(
            json.dumps(
                {"items": [asdict(item) for item in selected.items], "source_truncated": selected.source_truncated},
                ensure_ascii=False,
                separators=(",", ":"),
                default=lambda value: value.isoformat(),
            )
        )
    return lines
