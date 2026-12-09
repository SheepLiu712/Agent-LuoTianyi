"""Agent 内部 Skill 之间传递的强类型值。"""

from __future__ import annotations

from dataclasses import dataclass

from src.domain.agent import CancellationToken


@dataclass(frozen=True, slots=True)
class SkillInvocation:
    """一次 Skill 调用的身份与取消上下文。

    Skill 实例在所有角色之间共享；角色、用户和交互身份只能通过这个不可变值
    进入调用，禁止写入 Skill 的实例字段。user_id 为 None 表示不属于特定用户的
    世界事实或公开效果。
    """

    character_id: str
    user_id: str | None
    interaction_id: str
    cancellation: CancellationToken

    def __post_init__(self) -> None:
        for name, value in (
            ("character_id", self.character_id),
            ("interaction_id", self.interaction_id),
        ):
            if not isinstance(value, str) or not value.strip():
                raise ValueError(f"{name} 不能为空")
        if self.user_id is not None and (not isinstance(self.user_id, str) or not self.user_id.strip()):
            raise ValueError("user_id 不能为空字符串")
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
class SingingResourceCandidate:
    song_id: str
    title: str
    description: str
    emotion_tags: tuple[str, ...]
    segment_ids: tuple[str, ...]

    def __post_init__(self) -> None:
        if not _nonblank(self.song_id):
            raise ValueError("song_id 必须是非空字符串")
        if not isinstance(self.segment_ids, tuple) or not self.segment_ids:
            raise ValueError("segment_ids 必须是非空元组")
        if not all(map(_nonblank, self.segment_ids)) or len(set(self.segment_ids)) != len(self.segment_ids):
            raise ValueError("唱段标识必须非空且唯一")
        if not isinstance(self.title, str) or not isinstance(self.description, str):
            raise TypeError("歌曲标题和简介必须是字符串")
        if not isinstance(self.emotion_tags, tuple) or not all(map(_nonblank, self.emotion_tags)):
            raise ValueError("情感标签必须是非空字符串组成的元组")


_DECISION_FIELDS = {
    "no_sing": frozenset(),
    "sing": frozenset({"song_id", "segment_id"}),
    "request_learning": frozenset({"song_name"}),
}


@dataclass(frozen=True, slots=True, init=False)
class ReplySingingDecision:
    kind: str
    song_id: str | None
    segment_id: str | None
    song_name: str | None

    def __init__(self, kind: str, **fields: str) -> None:
        if not isinstance(kind, str) or kind not in _DECISION_FIELDS:
            raise ValueError("未知的演唱决定")
        if fields.keys() != _DECISION_FIELDS[kind] or not all(map(_nonblank, fields.values())):
            raise ValueError(f"演唱决定字段非法 kind={kind}")
        object.__setattr__(self, "kind", kind)
        for name in ("song_id", "segment_id", "song_name"):
            object.__setattr__(self, name, fields.get(name))

    @classmethod
    def from_object(cls, value: object) -> ReplySingingDecision:
        if not isinstance(value, dict) or "kind" not in value:
            raise ValueError("演唱决定必须是含 kind 的对象")
        return cls(**value)


@dataclass(frozen=True)
class ReplyDraft:
    """一条已生成的回复草稿；sing 非空表示演唱，否则为说话。"""

    content: str
    sound_content: str
    tone: str
    expression: str | None
    sing: tuple[str, str] | None = None
    lyrics: str = ""
