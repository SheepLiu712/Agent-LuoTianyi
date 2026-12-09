"""解析完整演唱回复与流式文字共用的语气和朗读内容。"""

from __future__ import annotations

import json
import re
from collections.abc import Callable

from src.agent.skills.cognitive._text_cleaning import build_sound_content
from src.agent.skills.contracts import ReplyDraft, ReplySingingDecision

ToneMapper = Callable[[str], tuple[str, str]]
_ACTION_TAG = re.compile(r"\[\s*(?:sing|request[_ ]?song[_ ]?learning|request_learning|singing_decision)\s*\]", re.I)


def is_action_tag(tag: str) -> bool:
    return _ACTION_TAG.fullmatch(f"[{tag}]") is not None


def _unique_json_object(pairs):
    result = {}
    for key, value in pairs:
        if key in result:
            raise ValueError(f"回复 JSON 字段重复: {key}")
        result[key] = value
    return result


class StructuredResponseParser:
    def __init__(self, *, tone_mapper: ToneMapper) -> None:
        self.tone_mapper = tone_mapper

    def parse_singing(self, response: str) -> tuple[tuple[ReplyDraft, ...], ReplySingingDecision]:
        payload = json.loads(response, object_pairs_hook=_unique_json_object)
        if not isinstance(payload, dict) or payload.keys() != {"replies", "singing_decision"}:
            raise ValueError("演唱回复必须包含 replies 和唯一的 singing_decision")
        decision = ReplySingingDecision.from_object(payload["singing_decision"])
        replies = payload["replies"]
        if not isinstance(replies, list):
            raise ValueError("replies 必须是有序数组")
        drafts = tuple(self._parse_reply(item) for item in replies)
        return drafts, decision

    def _parse_reply(self, item: object) -> ReplyDraft:
        if not isinstance(item, dict) or item.keys() != {"tone", "content"}:
            raise ValueError("回复项必须包含 tone 和 content")
        tone, content = item["tone"], item["content"]
        if not all(isinstance(value, str) and value.strip() for value in (tone, content)):
            raise ValueError("回复项的 tone 和 content 必须是非空字符串")
        if is_action_tag(tone.strip()) or _ACTION_TAG.search(content):
            raise ValueError("文字回复项携带行动指令")
        draft = self._parse_tone_line(tone, content)
        if draft is None or not draft.sound_content.strip():
            raise ValueError("回复项缺少可朗读正文")
        return draft

    def _parse_tone_line(self, tone: str, raw_content: str) -> ReplyDraft | None:
        content = raw_content.strip()
        if not content:
            return None
        expression, tts_tone = self.tone_mapper(tone.lower().strip())
        return ReplyDraft(
            content=content, sound_content=build_sound_content(content), tone=tts_tone, expression=expression
        )
