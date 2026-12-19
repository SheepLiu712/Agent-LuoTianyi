"""仅供共享技能装配器使用的具名资源。"""

from collections.abc import Callable
from dataclasses import dataclass
from typing import Mapping

from src.agent.memory import Memory
from src.domain.character import CharacterProfile
from src.infrastructure.media import MediaResolver
from src.infrastructure.models.service import LLMService
from src.infrastructure.persistence.database import DatabaseManager


@dataclass(frozen=True)
class SkillResources:
    llm_service: LLMService
    database: DatabaseManager
    media_resolver: MediaResolver
    characters: Mapping[str, CharacterProfile]
    chat_memory: Memory
    index_dynamic_publications: bool = False
    reply_count_tokens: Callable[[str], int] = len
