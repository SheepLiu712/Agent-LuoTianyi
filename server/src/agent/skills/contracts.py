"""Agent 内部 Skill 之间传递的强类型值。"""

from __future__ import annotations

import json
from dataclasses import dataclass

from src.domain.agent import CancellationToken
from src.domain.model_call import ModelCall


@dataclass(frozen=True, slots=True)
class SkillInvocation:
    """一次 Skill 调用的身份与取消上下文。

    Skill 实例在所有角色之间共享；角色、用户和交互身份只能通过这个不可变值
    进入调用，禁止写入 Skill 的实例字段。user_id 为 None 表示不属于特定用户的
    世界事实或公开效果。
    """

    character_id: str
    model_call: ModelCall
    interaction_id: str
    cancellation: CancellationToken

    @property
    def user_id(self) -> str | None:
        return self.model_call.user_id

    def __post_init__(self) -> None:
        for name, value in (
            ("character_id", self.character_id),
            ("interaction_id", self.interaction_id),
        ):
            if not isinstance(value, str) or not value.strip():
                raise ValueError(f"{name} 不能为空")
        if not isinstance(self.model_call, ModelCall):
            raise TypeError("技能需要显式的模型调用归属")
        if not isinstance(self.cancellation, CancellationToken):
            raise TypeError("cancellation 必须是 CancellationToken")

    def require_user_id(self) -> str:
        """返回已认证用户身份；本次调用无用户时明确失败。"""
        if self.user_id is None:
            raise RuntimeError("该 Skill 调用需要已认证用户")
        return self.user_id


@dataclass(frozen=True, slots=True)
class CharacterNarrative:
    """共享 Skill 生成角色化内容时使用的只读角色叙事资料。"""

    name: str
    persona: str
    speaking_style: str

    def __post_init__(self) -> None:
        if not isinstance(self.name, str) or not self.name.strip():
            raise ValueError("角色名称不能为空")
        if not isinstance(self.persona, str) or not isinstance(self.speaking_style, str):
            raise TypeError("角色人设与表达风格必须是字符串")


def _nonblank(value: object) -> bool:
    return isinstance(value, str) and bool(value.strip())


@dataclass(frozen=True, slots=True)
class SingingCatalogDisplay:
    title: str
    description: str
    emotion_tags: tuple[str, ...]

    def __post_init__(self) -> None:
        if not isinstance(self.title, str) or not isinstance(self.description, str):
            raise TypeError("歌曲标题和简介必须是字符串")
        if not isinstance(self.emotion_tags, tuple) or not all(map(_nonblank, self.emotion_tags)):
            raise ValueError("情感标签必须是非空字符串组成的元组")


@dataclass(frozen=True, slots=True)
class SingingCatalogEntry:
    song_id: str
    title: str
    description: str
    emotion_tags: tuple[str, ...]

    def __post_init__(self) -> None:
        if not _nonblank(self.song_id):
            raise ValueError("song_id 必须是非空字符串")
        self.display()

    def display(self) -> SingingCatalogDisplay:
        return SingingCatalogDisplay(self.title, self.description, self.emotion_tags)


def _unique_json_object(pairs):
    result = {}
    for key, value in pairs:
        if key in result:
            raise ValueError(f"选歌规划 JSON 字段重复: {key}")
        result[key] = value
    return result


_DECISION_FIELDS = {
    "sing": {"song_id"},
    "request_learning": {"song_name"},
    "clarify": {"song_name"},
    "no_match": set(),
    "no_sing": set(),
}


@dataclass(frozen=True, slots=True, init=False)
class SingingPlannerDecision:
    kind: str
    song_id: str | None
    song_name: str | None

    def __init__(self, kind: str, **fields: str | None) -> None:
        if not isinstance(kind, str) or kind not in _DECISION_FIELDS:
            raise ValueError("未知的选歌规划类型")
        if fields.keys() != _DECISION_FIELDS[kind]:
            raise ValueError(f"选歌规划字段非法 kind={kind}")
        if not (kind == "clarify" and fields["song_name"] is None) and not all(map(_nonblank, fields.values())):
            raise ValueError(f"选歌规划字段必须是非空字符串 kind={kind}")
        object.__setattr__(self, "kind", kind)
        object.__setattr__(self, "song_id", fields.get("song_id"))
        object.__setattr__(self, "song_name", fields.get("song_name"))

    @classmethod
    def parse(cls, response: str) -> SingingPlannerDecision:
        value = json.loads(response, object_pairs_hook=_unique_json_object)
        if not isinstance(value, dict) or "kind" not in value:
            raise ValueError("选歌规划必须是含 kind 的 JSON 对象")
        return cls(**value)


@dataclass(frozen=True, slots=True)
class VerifiedSingingSegment:
    song_id: str
    segment_id: str
    title: str
    lyrics: str
    song_lines: tuple[str, ...] = ()


_RESOLUTION_TYPES = {
    "sing": ("segment",),
    "request_learning": ("song_name", "already_wished"),
    "clarify": ("song_name", "candidates"),
    "no_match": (),
    "no_sing": (),
    "singing_unavailable": (),
}


@dataclass(frozen=True, slots=True, kw_only=True)
class SingingResolution:
    """业务层校验后的单一结果。澄清候选为空时，引导用户补充目标或版本。"""

    kind: str
    segment: VerifiedSingingSegment | None = None
    song_name: str | None = None
    already_wished: bool | None = None
    candidates: tuple[SingingCatalogEntry, ...] = ()

    def __post_init__(self) -> None:
        fields = _RESOLUTION_TYPES.get(self.kind)
        if fields is None:
            raise ValueError("未知的演唱结果类型")
        values = {
            "segment": self.segment,
            "song_name": self.song_name,
            "already_wished": self.already_wished,
            "candidates": self.candidates or None,
        }
        if any(value is not None and name not in fields for name, value in values.items()):
            raise ValueError(f"演唱结果字段非法 kind={self.kind}")
        if self.kind == "sing" and not isinstance(self.segment, VerifiedSingingSegment):
            raise ValueError("演唱结果缺少验真的唱段")
        if self.kind == "request_learning" and (not _nonblank(self.song_name) or type(self.already_wished) is not bool):
            raise ValueError("学歌结果缺少歌名或愿望清单状态")
        if self.kind == "clarify" and self.song_name is not None and not _nonblank(self.song_name):
            raise ValueError("待澄清歌名必须是非空字符串")
        if not isinstance(self.candidates, tuple) or not all(
            isinstance(item, SingingCatalogEntry) for item in self.candidates
        ):
            raise ValueError("澄清候选必须是已验证目录项的元组")


@dataclass(frozen=True)
class ReplyDraft:
    """一条已生成的文字回复草稿。"""

    content: str
    sound_content: str
    tone: str
    expression: str | None


@dataclass(frozen=True, slots=True)
class SingingCue:
    """模型仅指定演唱位置，不能携带资源或行动参数。"""
