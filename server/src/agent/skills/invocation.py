"""从 Agent 两个入口构造一次性的 Skill 调用上下文。"""

from __future__ import annotations

import src.domain.agent as d
from src.agent.context import InteractionContext
from src.agent.skills.contracts import SkillInvocation
from src.domain.model_call import ModelCall, chat_trace_id


def handling_invocation(
    request: d.HandleStimulusRequest,
    context: InteractionContext,
    *,
    allow_client: bool = False,
    user_id: str | None = None,
) -> SkillInvocation:
    """使用 Stage 已校验的交互身份构造认知 Skill 调用上下文。"""
    identity = context.identity
    chat = isinstance(request.interaction, d.ChatInteractionSnapshot)
    owner = identity.user_id if user_id is None else user_id
    if allow_client:
        if (
            not chat
            or user_id is not None
            or not owner
            or owner != request.interaction.user_id
            or owner != request.stimulus.user_id
        ):
            raise ValueError("客户端模型调用需要一致的认证聊天身份")
        call = ModelCall.chat(request.request_id, owner)
    else:
        trace = chat_trace_id(request.request_id) if chat else None
        call = ModelCall.server(request.request_id, owner, trace_id=trace)
    return SkillInvocation(
        character_id=identity.character_id,
        model_call=call,
        interaction_id=identity.interaction_id,
        cancellation=request.cancellation,
    )


def execution_invocation(
    character_id: str,
    context: d.ExecutionContext,
    *,
    user_id: str | None = None,
) -> SkillInvocation:
    """使用计划目标角色及本次执行令牌构造效果 Skill 调用上下文。"""
    if context.origin_request_id is None:
        raise ValueError("行动缺少来源请求编号")
    trace = chat_trace_id(context.origin_request_id) if context.chat_request else None
    return SkillInvocation(
        model_call=ModelCall.server(context.origin_request_id, user_id, trace_id=trace),
        character_id=character_id,
        interaction_id=context.interaction_id,
        cancellation=context.cancellation,
    )
