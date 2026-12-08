"""授权记忆检索与权威歌曲资料查询。"""

import json
from dataclasses import asdict, dataclass
from datetime import datetime, timedelta
from enum import Enum
from zoneinfo import ZoneInfo

from src.agent.memory import Memory
from src.agent.memory.contracts import (
    MemoryAccess,
    MemoryBudget,
    MemoryCandidates,
    MemorySelectionContext,
    SelectedMemories,
)
from src.agent.memory.contracts import (
    MemoryQuery as StructuredMemoryQuery,
)
from src.agent.skills.contracts import SkillInvocation
from src.domain import MemoryHit


class RetrievalScope(str, Enum):
    USER = "user"
    CHARACTER = "character"
    PUBLIC_KNOWLEDGE = "public_knowledge"


@dataclass(frozen=True)
class MemoryQuery:
    clues: tuple[str, ...]
    scopes: frozenset[RetrievalScope] = frozenset((RetrievalScope.USER, RetrievalScope.CHARACTER))
    limit: int = 3
    similarity_threshold: float = 0.8

    def __post_init__(self):
        if not self.scopes or any(not isinstance(scope, RetrievalScope) for scope in self.scopes):
            raise ValueError("检索作用域必须是已授权的用户或角色范围")
        if type(self.limit) is not int or not 1 <= self.limit <= 100:
            raise ValueError("检索结果上限必须在 1 到 100 之间")
        if any(not isinstance(clue, str) for clue in self.clues):
            raise TypeError("查询线索必须是文本")


@dataclass(frozen=True)
class MemorySearchResult:
    hits: tuple[MemoryHit, ...]

    def render_for_prompt(self) -> list[str]:
        return [hit.rendered_text for hit in self.hits]


@dataclass(frozen=True)
class SongKnowledgeResult:
    song_id: str
    found: bool
    can_sing: bool
    segments: tuple[str, ...] = ()
    lyrics: str = ""
    introduction: str = ""


@dataclass(frozen=True)
class SongPage:
    songs: tuple[SongKnowledgeResult, ...]
    next_cursor: str | None


class MemoryRetrievalSkill:
    def __init__(self, config: dict, *, memories, singing, knowledge, memory: Memory | None = None) -> None:
        self._memories = dict(memories)
        self._singing = singing
        self._knowledge = knowledge
        self._memory = memory

    async def search_memory(
        self, invocation: SkillInvocation, *, query: StructuredMemoryQuery, max_candidates: int, association: str
    ) -> MemoryCandidates:
        if self._memory is None:
            raise RuntimeError("未配置结构化记忆检索")
        return await self._memory.search(
            MemoryAccess(invocation.character_id, invocation.user_id),
            query,
            max_candidates=max_candidates,
            association=association,
        )

    async def select_memory(
        self,
        invocation: SkillInvocation,
        candidates: tuple[MemoryCandidates, ...],
        context: MemorySelectionContext,
        budget: MemoryBudget,
    ) -> SelectedMemories:
        if self._memory is None:
            raise RuntimeError("未配置结构化记忆整理")
        return await self._memory.select(
            MemoryAccess(invocation.character_id, invocation.user_id), candidates, context, budget
        )

    @staticmethod
    def render_selected(selected: SelectedMemories) -> list[str]:
        lines = []
        if selected.source_truncated:
            lines.append("本次记忆召回有截断或缺项，仅提供可用片段；不要声称内容完整或据此断定没有相关记忆。")
        if any(item.reason == "budget" for item in selected.excluded):
            lines.append("回复记忆预算省略了部分相关材料。请勿据此断定没有相关记忆或宣称材料完整。")
        if selected.items:
            lines.append(
                json.dumps(
                    {"items": [asdict(item) for item in selected.items], "source_truncated": selected.source_truncated},
                    ensure_ascii=False,
                    separators=(",", ":"),
                    default=lambda value: value.isoformat(),
                )
            )
        return lines

    async def search(self, invocation: SkillInvocation, *, query: MemoryQuery) -> MemorySearchResult:
        include_user = RetrievalScope.USER in query.scopes
        include_character = RetrievalScope.CHARACTER in query.scopes
        user_id = invocation.require_user_id() if include_user else None
        memory = self._memories[invocation.character_id]
        clues = tuple(dict.fromkeys(clue.strip() for clue in query.clues if clue.strip()))
        hits = []
        if "/YesterdayCityWalk" in clues:
            if include_character:
                day = datetime.now(ZoneInfo("Asia/Shanghai")).date() - timedelta(days=1)
                hits.extend((await memory.citywalk_memory_on(day)).hits)
            clues = tuple(clue for clue in clues if clue != "/YesterdayCityWalk")
        if clues and (include_user or include_character):
            context = await memory.search_memory_context_for_topic(
                user_id,
                list(clues),
                k=query.limit,
                similarity_threshold=query.similarity_threshold,
                include_user=include_user,
                include_character=include_character,
            )
            hits.extend(context.hits)
        if RetrievalScope.PUBLIC_KNOWLEDGE in query.scopes:
            for identity, content in await self._knowledge.search(clues, limit=query.limit):
                hits.append(
                    MemoryHit(content, 1.0, "；".join(clues), source="song_knowledge", source_record_id=identity)
                )
        hits.sort(key=lambda hit: hit.score, reverse=True)
        return MemorySearchResult(tuple(hits[: query.limit]))

    async def list_songs(self, invocation: SkillInvocation, *, cursor=None, limit=20) -> SongPage:
        if type(limit) is not int or not 1 <= limit <= 100:
            raise ValueError("歌曲目录页大小必须在 1 到 100 之间")
        names = sorted(
            {
                self._singing.canonical_song_id(invocation, name)
                for name in set(self._singing.catalog(invocation)) | set(await self._knowledge.song_names())
            }
        )
        if cursor is not None:
            names = [name for name in names if name > cursor]
        selected = names[:limit]
        songs = tuple([await self.get_song(invocation, song_id=name) for name in selected])
        return SongPage(songs, selected[-1] if len(names) > limit else None)

    async def get_song(self, invocation: SkillInvocation, *, song_id, segment_id=None) -> SongKnowledgeResult:
        available = self._singing.song_information(invocation, song_id=song_id, segment_id=segment_id)
        knowledge = await self._knowledge.get_song(song_id)
        if available is not None:
            canonical, segments, lyrics = available
            return SongKnowledgeResult(
                canonical, True, bool(segments), segments, lyrics, knowledge[1] if knowledge else ""
            )
        if segment_id is not None:
            return SongKnowledgeResult(song_id, False, False)
        if knowledge:
            return SongKnowledgeResult(song_id, True, False, (), knowledge[2], knowledge[1])
        return SongKnowledgeResult(song_id, False, False)
