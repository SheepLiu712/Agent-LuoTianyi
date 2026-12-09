"""处理器共用的回复交付：维护交互状态、记录与行动计划。"""

import src.domain.agent as d
from src.agent.processing.plan_emitter import ActionPlanDraft
from src.agent.processing.reply_delivery import build_reply_delivery
from src.domain.call import CallAudioRoute, CallSpeechDelivery


async def save_formal_entries(conversation, entries, round_id):
    """正式轮次的历史和材料在同一个 SQLite 事务中提交。"""
    if round_id is None:
        await conversation.append(entries)
    else:
        await conversation.append(entries, round_id=round_id)


class ReplyDelivery:
    """共享无状态交付流程；不调用模型或生成回复。"""

    async def deliver(self, request, plans, generate, *, prefix, sources, call=False, round_id=None):
        delivered = 0

        async def emit(drafts):
            nonlocal delivered
            plans.check_active()
            offset = delivered
            delivered += len(drafts)
            if call:
                actions = tuple(
                    self.call_say(request, draft, suffix=f"{prefix}-{offset + index}")
                    for index, draft in enumerate(drafts)
                    if draft.sing is None and draft.sound_content.strip()
                )
                if actions:
                    await plans.emit(ActionPlanDraft(source_stimulus_ids=sources, actions=actions))
            else:
                await self.commit_chat(
                    request, plans, drafts, prefix=f"{prefix}-{offset}-", sources=sources, round_id=round_id
                )

        drafts = await generate(emit)
        # 批量生成（包括演唱）仅在完整结果就绪后交付；已交付的流式前缀不重复发送。
        await emit(drafts[delivered:])
        return drafts

    @staticmethod
    async def commit_chat(
        request, plans, drafts, *, prefix, sources, round_id, allow_singing=False, learning_song=None
    ):
        entries, actions = build_reply_delivery(request, tuple(drafts), prefix=prefix, allow_singing=allow_singing)
        if allow_singing and learning_song is not None:
            actions += (
                d.RequestSongLearning(
                    action_id=f"{request.request_id}-learn",
                    song_id=learning_song,
                    dedup_key=f"song-learning:{plans.context.identity.character_id}:{learning_song}",
                ),
            )
        if not actions:
            return
        plans.check_active()
        plans.set_interruptible(False)
        if entries:
            await save_formal_entries(plans.context.conversation, entries, round_id)
        await plans.emit(ActionPlanDraft(source_stimulus_ids=sources, actions=actions))

    @staticmethod
    def call_say(request, draft, *, suffix, provisional=False):
        return d.Say(
            action_id=f"{request.request_id}-{suffix}",
            content=draft.content,
            sound_content=draft.sound_content,
            prepared_audio_ref=None,
            tone=d.Tone(value=draft.tone or "normal"),
            expression=d.ChangeExpression(expression_id=draft.expression) if draft.expression else None,
            delivery=d.OutputDelivery.EPHEMERAL_REACTION,
            message_id=None,
            call_delivery=CallSpeechDelivery(
                audio_route=CallAudioRoute.CALL,
                display_in_chat=False,
                is_ephemeral=True,
                provisional=provisional,
                response_id=f"{request.request_id}-{suffix}",
            ),
        )
