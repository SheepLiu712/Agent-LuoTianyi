"""解析流式文字的语气和朗读内容。"""

from __future__ import annotations

import re
from collections.abc import Callable

from src.agent.skills.cognitive._text_cleaning import build_sound_content
from src.agent.skills.contracts import ReplyDraft

ToneMapper = Callable[[str], tuple[str, str]]
_ACTION_TAG = re.compile(r"\[\s*(?:sing|request[_ ]?song[_ ]?learning|request_learning|singing_decision)\s*\]", re.I)


def is_action_tag(tag: str) -> bool:
    return _ACTION_TAG.fullmatch(f"[{tag}]") is not None


class StructuredResponseParser:
    def __init__(self, *, tone_mapper: ToneMapper) -> None:
        self.tone_mapper = tone_mapper

    def _parse_tone_line(self, tone: str, raw_content: str) -> ReplyDraft | None:
        content = raw_content.strip()
        if not content:
            return None
        expression, tts_tone = self.tone_mapper(tone.lower().strip())
        return ReplyDraft(
            content=content, sound_content=build_sound_content(content), tone=tts_tone, expression=expression
        )
