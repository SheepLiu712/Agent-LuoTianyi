"""为交付和调度测试提供已知的回复结果。"""

from types import SimpleNamespace

from src.agent.handlers.reply_skills import ReplySkills
from src.agent.skills.cognitive.singing_decision import SingingIntentDecision
from src.agent.skills.contracts import SingingCue, SingingResolution, VerifiedSingingSegment
from support.skill_support import invocation


def offline_selection_config(name="test", prompt_name="singing_selection_prompt"):
    return {
        "llm_module": {
            "prompt_name": prompt_name,
            "llm": {
                "name": name,
                "stream": False,
                "enable_thinking": False,
                "use_json": True,
                "params": {"max_tokens": 256},
            },
        },
        "model_context_window": 128_000,
        "output_reserve": 256,
    }


def scripted_reply_skills(producer, *, call=None, song=None):
    async def decide(message, *, conversation_history):
        return SingingIntentDecision(song is not None, False)

    async def generate(character_id, **kwargs):
        for draft in await producer.generate_drafts(
            call or invocation(character_id=character_id),
            user_context=kwargs["user_context"],
            reply_topic=kwargs["reply_topic"],
            conversation_history=kwargs["conversation_history"],
        ):
            yield draft
        if song is not None:
            yield SingingCue()

    async def plan(*args, **kwargs):
        song_id, segment_id = song
        return SingingResolution(kind="sing", segment=VerifiedSingingSegment(song_id, segment_id, song_id, ""))

    return ReplySkills(
        singing_decision=SimpleNamespace(decide=decide),
        singing=SimpleNamespace(),
        reply=SimpleNamespace(generate=generate),
        singing_planner=SimpleNamespace(plan=plan),
    )
