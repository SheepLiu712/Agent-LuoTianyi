"""按角色、歌曲与片段渲染演唱音频。"""

from __future__ import annotations

import asyncio
from collections.abc import Mapping
from typing import TYPE_CHECKING, Any, Protocol
from uuid import UUID

from src.agent.skills.contracts import SingingCatalogEntry, SingingResolution, SkillInvocation, VerifiedSingingSegment
from src.agent.skills.expression.song_learning import SongLearningTasks
from src.infrastructure.media.song_asset_validation import playable_segments
from src.utils.helpers import get_unified_song_name

from .backend import SingingBackend
from .errors import EmptySongAudioError

if TYPE_CHECKING:
    from src.infrastructure.models.service import LLMService


class _SingingPort(Protocol):
    def sing(self, character_id: str, song_name: str | None = None, segment: str | None = None) -> bytes | None: ...

    def get_song_names(self, character_id: str | None = None) -> tuple[str, ...]: ...


class SingingSkill:
    """角色共享的演唱技能，提供实时曲库、确定性选段、学歌资格和音频渲染。"""

    def __init__(
        self,
        config: dict[str, Any],
        llm_service: LLMService | None = None,
        *,
        backend: _SingingPort | None = None,
    ) -> None:
        """校验本层 config，并在 Skill 边界内组装演唱实现。"""
        if not isinstance(config, dict):
            raise TypeError("singing 必须是字典")
        self._singing = backend or SingingBackend(config, llm_service=llm_service)

    def learning_tasks(self) -> SongLearningTasks:
        """提供独立学歌任务资源，Handler 无需接触演唱后端。"""
        return SongLearningTasks(self._singing)

    def song_names(self) -> tuple[str, ...]:
        """返回所有角色曲库中的歌曲名称，供输入实体链接复用。"""
        return self._singing.get_song_names()

    @staticmethod
    def _catalog_entry(song) -> SingingCatalogEntry:
        return SingingCatalogEntry(song.song_name, song.title, song.description, tuple(song.emotion_tags))

    def catalog(self, invocation: SkillInvocation) -> tuple[SingingCatalogEntry, ...]:
        manager = self._singing._get_manager(invocation.character_id)
        return tuple(map(self._catalog_entry, manager.playable_songs()))

    def resolve_learning(
        self, invocation: SkillInvocation, song_name: str, *, snapshot_titles: Mapping[str, str] | None = None
    ) -> SingingResolution:
        manager = self._singing._get_manager(invocation.character_id)
        clean_name = manager.wishlist.clean_song_name(song_name)
        if not clean_name:
            raise ValueError("学歌歌名清洗后为空，无法登记")
        try:
            UUID(clean_name)
        except ValueError:
            pass
        else:
            raise ValueError("学歌必须使用歌名，不能使用 UUID 标识")
        matches = manager.matching_songs(song_name)
        if snapshot_titles is not None:
            previous_ids = self._snapshot_matches(song_name, snapshot_titles)
            if previous_ids.difference(song.song_name for song in matches):
                raise EmptySongAudioError("本轮快照中的匹配歌曲资源已失效，不能转为学歌")
        if len(matches) == 1:
            raise ValueError("已有可唱版本，不能请求学歌")
        if matches:
            return SingingResolution(
                kind="clarify", song_name=song_name, candidates=tuple(map(self._catalog_entry, matches))
            )
        return SingingResolution(
            kind="request_learning", song_name=song_name, already_wished=manager.wishlist.contains(song_name)
        )

    @staticmethod
    def _snapshot_matches(song_name: str, titles: Mapping[str, str]) -> set[str]:
        if song_name in titles:
            return {song_name}
        name = get_unified_song_name(song_name)
        return {
            song_id
            for song_id, title in titles.items()
            if song_name == title or (name and name in (get_unified_song_name(song_id), get_unified_song_name(title)))
        }

    def clarify(self, invocation: SkillInvocation, song_name: str | None) -> SingingResolution:
        matches = self._singing._get_manager(invocation.character_id).matching_songs(song_name) if song_name else ()
        return SingingResolution(
            kind="clarify", song_name=song_name, candidates=tuple(map(self._catalog_entry, matches))
        )

    async def prepare_segment(
        self, invocation: SkillInvocation, song_id: str, recent_sung_segments: tuple[tuple[str, str], ...]
    ) -> VerifiedSingingSegment:
        manager = self._singing._get_manager(invocation.character_id)
        metadata, segment = await asyncio.to_thread(manager.prepare_segment, song_id, recent_sung_segments)
        return self._verified_segment(metadata, segment)

    @staticmethod
    def _verified_segment(metadata, segment) -> VerifiedSingingSegment:
        return VerifiedSingingSegment(
            metadata.song_name,
            segment.description,
            metadata.title,
            "\n".join(line.content for line in segment.lyrics),
            song_lines=tuple(line.content for part in metadata.segments for line in part.lyrics),
        )

    def matching_song_ids(self, invocation: SkillInvocation, song_name: str) -> tuple[str, ...]:
        """返回实时可唱的匹配版本，供调用方区分未学会、唯一匹配和歧义。"""
        manager = self._singing._get_manager(invocation.character_id)
        return manager.playable_song_matches(song_name)

    def knows_song(self, invocation: SkillInvocation, song_name: str) -> bool:
        """检查是否至少存在一个实时可唱的版本。"""
        return bool(self.matching_song_ids(invocation, song_name))

    def song_information(self, invocation: SkillInvocation, *, song_id: str, segment_id: str | None = None):
        manager = self._singing._get_manager(invocation.character_id)
        metadata = manager.get_song_metadata(song_id)
        if metadata is None:
            return None
        segments = tuple(segment.description for segment in playable_segments(metadata.segments, metadata.song_path))
        if segment_id is not None and segment_id not in segments:
            return None
        lyrics = (
            manager.get_segment_lyrics(metadata.song_name, segment_id)
            if segment_id is not None
            else manager.get_full_lyrics(metadata.song_name)
        )
        return metadata.song_name, segments, lyrics

    async def render(self, invocation: SkillInvocation, *, song_id: str, segment_id: str) -> bytes:
        """在 executor 中渲染指定片段；身份为空抛 ValueError，不可用或无音频抛 EmptySongAudioError。"""
        for name, value in (
            ("character_id", invocation.character_id),
            ("song_id", song_id),
            ("segment_id", segment_id),
        ):
            if not isinstance(value, str) or not value.strip():
                raise ValueError(f"{name} 不能为空")
        data = await asyncio.to_thread(self._singing.sing, invocation.character_id, song_id, segment_id)
        if not data:
            raise EmptySongAudioError(f"{song_id}/{segment_id}")
        return data
