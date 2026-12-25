"""按未朗读正文长度和标点增量解析回复，情绪标签跨模型分片保留。"""

import re

from src.agent.skills.contracts import SingingCue, VerifiedSingingSegment

from ._response_parser import StructuredResponseParser, is_action_tag
from ._text_cleaning import build_sound_content


def _normalized(text):
    return "".join(char for char in text.casefold() if char.isalnum())


def _fragments(text):
    return {text[i : i + 5] for i in range(len(text) - 4)}


class _SingingProtocol:
    """只在已验真的演唱轮次允许一个独立控制行，歌词仅用于校验。"""

    def __init__(self, segment: VerifiedSingingSegment | None):
        self.required = segment is not None
        self.seen = False
        self.has_speech = False
        self.suppress = False
        self.lines = set()
        self.pending = []
        self.tail = ""
        if segment:
            self.lines = {
                _normalized(build_sound_content(line)) for line in (*segment.song_lines, *segment.lyrics.splitlines())
            }
            self.lines.discard("")
            title = _normalized(build_sound_content(segment.title))
            self.lines.discard(title)
            verses = _normalized(build_sound_content("".join(segment.song_lines) or segment.lyrics))
            self.fragments = _fragments(verses) - _fragments(title)
            self.prefixes = {part[:size] for part in self.fragments for size in range(1, 5)}

    def cue(self):
        if not self.required or self.seen:
            raise ValueError("未授权或重复的演唱占位符")
        self.seen = True
        self.suppress = False
        return SingingCue()

    def drain(self):
        drafts, self.pending = self.pending, []
        self.tail = ""
        return tuple(item for item, _ in drafts)

    def accept(self, draft):
        if not self.required:
            return (draft,)
        self.has_speech = True
        text = _normalized(draft.sound_content)
        if re.search(r"唱了\s*《[^》]+》", draft.content):
            raise ValueError("普通文字不得伪造演唱记录")
        if self.suppress:
            return ()
        combined = self.tail + text
        if text in self.lines or not self.fragments.isdisjoint(_fragments(combined)):
            # 不朗读疑似歌词或后续残句，独立的演唱占位符仍须通过原有校验。
            self.suppress = True
            self.pending.clear()
            self.tail = ""
            return ()

        # 情绪标签可能把歌词切为多条草稿。只暂存与潜在歌词前缀重叠的草稿。
        self.tail = next(
            (combined[-n:] for n in range(min(4, len(combined)), 0, -1) if combined[-n:] in self.prefixes), ""
        )
        self.pending.append((draft, len(text)))
        keep = len(self.tail)
        split = len(self.pending)
        while keep > 0:
            split -= 1
            keep -= self.pending[split][1]
        ready, self.pending = self.pending[:split], self.pending[split:]
        return tuple(item for item, _ in ready)


class StreamingReplyParser:
    punctuation = frozenset("，。！？；：、,.!?;:…～~")

    def __init__(self, parser: StructuredResponseParser, *, segment: VerifiedSingingSegment | None = None):
        self._singing = _SingingProtocol(segment)
        self._angle = ""
        self._line_start = True
        self._parser = parser
        self._tone = "中性"
        self._sentence_tone = self._tone
        self._text = ""
        self._tag = None
        self._discard_line = False
        self._parentheses = []
        self._discard_parentheses = 0
        self._started = False

    def feed(self, delta: str):
        drafts = []
        for char in delta:
            if self._angle or char == "<":
                drafts.extend(self._control(char))
            else:
                drafts.extend(self._ordinary(char))
        return tuple(drafts)

    def _ordinary(self, char):
        if char in "\r\n":
            self._line_start = True
        elif not char.isspace():
            self._line_start = False
        return self._character(char)

    def _control(self, char):
        self._angle += char
        # 保留到行尾，避免跨分片的参数、重复标记或尾随正文漏进普通语音。
        if char not in "\r\n":
            return ()
        if re.search(r"<\s*/?\s*sing\b", self._angle, re.I):
            if self._angle.strip() != "<sing/>" or not self._line_start or self._tag is not None or self._parentheses:
                raise ValueError("演唱占位符必须独占一行且不带参数")
            self._angle = ""
            return (*self._flush_text(), *self._singing.drain(), self._singing.cue())
        pending, self._angle = self._angle, ""
        return tuple(draft for item in pending for draft in self._ordinary(item))

    def _character(self, char):
        if self._discard_parentheses:
            self._discard_parentheses += int(char in "（(") - int(char in "）)")
            return ()
        if self._discard_line:
            self._discard_line = char not in "\r\n"
            return ()
        if self._tag is not None:
            return self._tag_character(char)
        if char == "[":
            self._tag = ""
            return ()
        if not self._started or char == "`":
            return ()
        if not self._text.strip():
            self._sentence_tone = self._tone
        return self._append_text(char)

    def _append_text(self, char):
        if char in "（(":
            self._parentheses.append(len(self._text))
        elif char in "）)" and self._parentheses:
            self._parentheses.pop()
        self._text += char
        if not self._parentheses and char in self.punctuation:
            sound = build_sound_content(self._text)
            if sum(c.isalnum() for c in sound) > 7:
                return self._flush_text()
        return ()

    def _tag_character(self, char):
        if self._parentheses and char in "[（()）":
            self._text += f"[{self._tag}"
            self._tag = None
            return self._character(char)
        if char != "]":
            self._tag += char
            return ()
        raw, self._tag = self._tag, None
        tag = raw.strip()
        if self._parentheses:
            if is_action_tag(tag):
                self._text = self._text[: self._parentheses.pop()]
                self._discard_parentheses = 1
            else:
                self._text += f"[{raw}]"
            return ()
        if not tag:
            raise ValueError("回复情绪标识符不能为空")
        self._started = True
        if is_action_tag(tag):
            drafts = self._flush_text()
            self._discard_line = True
            return drafts
        drafts = self._flush_text()
        self._tone = tag
        return drafts

    def _flush_text(self):
        text, self._text = self._text.strip(), ""
        if not any(c.isalnum() for c in build_sound_content(text)):
            return ()
        draft = self._parser._parse_tone_line(self._sentence_tone, text)
        if draft is None:
            return ()
        return self._singing.accept(draft)

    def finish(self):
        tail = self._control("\n") if self._angle else ()
        if self._singing.required and not self._singing.seen:
            raise ValueError("演唱回复缺少演唱占位符")
        if self._tag is not None:
            raise ValueError("回复以未闭合的情绪标识符结束")
        if self._parentheses or self._discard_parentheses:
            raise ValueError("回复以未闭合的动作描述结束")
        if not self._started:
            raise ValueError("回复缺少情绪标识符")
        final = self._flush_text()
        if self._singing.required and not self._singing.has_speech:
            raise ValueError("演唱回复缺少文字内容")
        return (*tail, *final, *self._singing.drain())
