"""为交付和调度测试提供已知的回复结果。"""

from types import SimpleNamespace

from src.agent.handlers.reply_skills import ReplySkills
from src.agent.skills.cognitive.singing_decision import SingingDecision
from src.agent.skills.contracts import ReplySingingDecision, SingingResourceCandidate
from src.agent.skills.expression.singing.skill import VerifiedSingingSegment
from support.skill_support import invocation


def scripted_reply_skills(producer, *, call=None):
    drafts = getattr(producer, "drafts", getattr(producer, "formal_drafts", ()))
    song = next((draft.sing for draft in drafts if draft.sing and all(draft.sing)), None)

    async def decide(message, *, conversation_history):
        return SingingDecision(song is not None)

    async def generate_drafts(character_id, kwargs):
        return await producer.generate_drafts(
            call or invocation(character_id=character_id),
            user_context=kwargs["user_context"],
            reply_topic=kwargs["reply_topic"],
            conversation_history=kwargs["conversation_history"],
        )

    async def generate(character_id, **kwargs):
        for draft in await generate_drafts(character_id, kwargs):
            yield draft

    async def generate_singing(character_id, **kwargs):
        drafts = await generate_drafts(character_id, kwargs)
        return tuple(draft for draft in drafts if draft.sing is None), ReplySingingDecision(
            "sing", song_id=song[0], segment_id=song[1]
        )

    async def verify_segment(call, *, song_id, segment_id):
        return VerifiedSingingSegment(song_id, segment_id, song_id, "")

    return ReplySkills(
        singing_decision=SimpleNamespace(decide=decide),
        singing=SimpleNamespace(
            candidates=lambda _: (SingingResourceCandidate(song[0], song[0], "", (), (song[1],)),) if song else (),
            verify_segment=verify_segment,
        ),
        reply=SimpleNamespace(generate=generate, generate_singing=generate_singing),
    )
