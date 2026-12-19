"""根据对话窗口生成压缩结果。"""

from __future__ import annotations

from dataclasses import dataclass
from datetime import datetime
from typing import TYPE_CHECKING, Any

from src.agent.context import ConversationCompaction, ConversationContext, ConversationSummary
from src.domain.model_call import ModelCall

if TYPE_CHECKING:
    from src.infrastructure.models.service import LLMService


@dataclass(frozen=True)
class _CompactionConfig:
    """压缩模块自身使用的配置，不解析下传给模型的配置。"""

    raw_conversation_context_limit: int
    not_zip_conversation_count: int
    forget_conversation_days: int

    @classmethod
    def from_dict(cls, config: dict[str, Any]) -> _CompactionConfig:
        """校验并提取压缩参数，忽略不属于当前模块的字段。"""
        if not isinstance(config, dict):
            raise TypeError("conversation_compaction 必须是字典")
        values = {}
        for name, default in (
            ("raw_conversation_context_limit", 60),
            ("not_zip_conversation_count", 30),
            ("forget_conversation_days", 10),
        ):
            value = config.get(name, default)
            if type(value) is not int:
                raise TypeError(f"conversation_compaction.{name} 必须是整数")
            if value < 0:
                raise ValueError(f"conversation_compaction.{name} 不能小于 0")
            values[name] = value
        result = cls(**values)
        if result.not_zip_conversation_count > result.raw_conversation_context_limit:
            raise ValueError(
                "conversation_compaction.not_zip_conversation_count 不能超过 raw_conversation_context_limit"
            )
        return result


class _ConversationCompaction:
    """维护能力内部的对话压缩实现；每次调用只使用输入上下文的快照。"""

    def __init__(self, config: dict[str, Any], llm_service: LLMService) -> None:
        """从 config 读取压缩阈值与保留条数，通过 llm_service 注册总结模型。"""
        self._config = _CompactionConfig.from_dict(config)
        module_config = config.get("llm_module")
        self._llm = (
            llm_service.register_llm_module("conversation_context_summary", module_config)
            if module_config is not None
            else None
        )

    async def compact(
        self, conversation_context: ConversationContext, *, call: ModelCall
    ) -> ConversationCompaction | None:
        """读取 conversation_context 并生成压缩结果；未超过阈值返回 None。

        不修改输入上下文。模型未配置、调用失败或结果为空时抛出异常。
        """
        snapshot = conversation_context.read()
        if len(snapshot.entries) <= self._config.raw_conversation_context_limit:
            return None
        if self._llm is None:
            raise RuntimeError("未配置对话总结模型")
        covered = self.planned_covered_entries(conversation_context)
        return await self.compact_prefix(conversation_context, tuple(entry.entry_id for entry in covered), call=call)

    def planned_covered_entries(self, conversation_context: ConversationContext) -> tuple:
        """Return the configured prefix before invoking the summary model."""
        snapshot = conversation_context.read()
        return (
            snapshot.entries[: -self._config.not_zip_conversation_count]
            if self._config.not_zip_conversation_count
            else snapshot.entries
        )

    async def compact_prefix(
        self, conversation_context: ConversationContext, covered_entry_ids: tuple[str, ...], *, call: ModelCall
    ) -> ConversationCompaction:
        """Summarize one validated prefix without consuming any later entries."""
        snapshot = conversation_context.read()
        covered = snapshot.entries[: len(covered_entry_ids)]
        if tuple(entry.entry_id for entry in covered) != covered_entry_ids:
            raise ValueError("压缩范围不是当前对话的连续前缀")
        if not covered:
            raise ValueError("压缩范围不能为空")
        recent = "\n".join(f"[{entry.timestamp:%Y-%m-%d}]{entry.source}: {entry.content.text}" for entry in covered)
        summary = await self._llm.generate_response(
            call=call,
            forget_conversation_days=self._config.forget_conversation_days,
            current_date=datetime.now().strftime("%Y-%m-%d"),
            current_summary=snapshot.summary.text,
            recent_conversation=recent,
        )
        if not isinstance(summary, str) or not summary.strip():
            raise ValueError("总结模型返回了空或非文字结果")
        return ConversationCompaction(
            snapshot.summary, tuple(entry.entry_id for entry in covered), ConversationSummary(summary.strip())
        )

    def requires_compaction(self, conversation_context: ConversationContext) -> bool:
        """复用本技能配置判断是否超过压缩阈值，不调用模型。"""
        return len(conversation_context.read().entries) > self._config.raw_conversation_context_limit
