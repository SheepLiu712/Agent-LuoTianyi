"""把角色回复草稿转换为一致的对话记录和行动。"""

from datetime import datetime, timezone
from uuid import uuid4

import src.domain.agent as d
from src.agent.context import ConversationEntry, TextContent
from src.agent.skills.contracts import ReplyDraft
from src.utils.enum_type import ConversationSource


def render_conversation_history(snapshot) -> str:
    """把已压缩总结与近期对话渲染成生成提示使用的历史文本。"""
    lines = []
    if snapshot.summary.text:
        lines.append(snapshot.summary.text)
    lines.extend(f"{entry.source}: {entry.content.text}" for entry in snapshot.entries)
    return "\n".join(lines)


def build_reply_delivery(
    request: d.HandleStimulusRequest,
    drafts: tuple[ReplyDraft, ...],
    *,
    prefix: str,
) -> tuple[tuple[ConversationEntry, ...], tuple[d.Say, ...]]:
    """过滤不可朗读的草稿，并生成相互对齐的历史记录与 Say 行动。"""
    entries = []
    actions = []
    for draft in drafts:
        if not draft.content.strip() or not draft.sound_content.strip():
            continue
        entry = formal_reply_entry(TextContent(draft.content))
        expression = d.ChangeExpression(expression_id=draft.expression) if draft.expression else None
        actions.append(
            d.Say(
                action_id=f"{request.request_id}-{prefix}{len(actions)}",
                content=draft.content,
                sound_content=draft.sound_content,
                prepared_audio_ref=None,
                tone=d.Tone(value=draft.tone or "normal"),
                expression=expression,
                delivery=d.OutputDelivery.CONVERSATION,
                message_id=entry.entry_id,
            )
        )
        entries.append(entry)
    return tuple(entries), tuple(actions)


def formal_reply_entry(content) -> ConversationEntry:
    return ConversationEntry(
        entry_id=str(uuid4()),
        timestamp=datetime.now(timezone.utc).astimezone().replace(tzinfo=None),
        source=ConversationSource.AGENT.value,
        content=content,
    )
