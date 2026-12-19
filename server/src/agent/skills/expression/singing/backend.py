from __future__ import annotations

from typing import Any, Dict, Optional

from src.domain.character import CharacterName

from .emotion import SongEmotionTagger
from .manager import SingingManager


class SingingBackend:
    """Shared song-library and audio-rendering backend used by Agent skills."""

    def __init__(self, config: Dict[str, Any], llm_service=None) -> None:
        self._config: Dict[str, Any] = config
        self.singing_manager: Dict[str, SingingManager] = {}
        if "characters" in config:
            characters_config = config["characters"]
        else:
            raise ValueError("skills.singing requires a 'characters' layer for character song resources.")
        if not isinstance(characters_config, dict) or not characters_config:
            raise ValueError("skills.singing.characters must contain at least one character.")
        self.song_emotion_tagger = SongEmotionTagger()
        self.register_emotion_tagger(llm_service)
        for character_id, character_config in characters_config.items():
            self.singing_manager[character_id] = SingingManager(character_config)
        self.default_character_id = (
            CharacterName.LUOTIANYI.value
            if CharacterName.LUOTIANYI.value in self.singing_manager
            else next(
                iter(self.singing_manager),
                None,
            )
        )
        self.music_manager = self.singing_manager.get(CharacterName.LUOTIANYI.value) or next(
            iter(self.singing_manager.values()),
            None,
        )

    def register_emotion_tagger(self, llm_service) -> None:
        """曲库可独立加载，模型注册统一留在运行时装配线程。"""
        tagger_config = self._config.get("song_emotion_tagger")
        if llm_service is not None and isinstance(tagger_config, dict):
            self.song_emotion_tagger.register(llm_service, tagger_config)

    def ensure_dependencies(self) -> None:
        """检查歌唱能力依赖已经初始化。"""
        required = {
            "singing_manager": self.singing_manager,
            "default_character_id": self.default_character_id,
            "music_manager": self.music_manager,
        }
        missing = [name for name, value in required.items() if value is None]
        if missing:
            raise RuntimeError(f"SingingBackend dependencies are missing: {', '.join(missing)}")

    def _get_manager(self, character_id: Optional[str] = None) -> SingingManager:
        resolved_id = character_id or self.default_character_id
        if resolved_id not in self.singing_manager:
            raise ValueError(f"Character ID '{resolved_id}' not found in singing manager.")
        return self.singing_manager[resolved_id]

    def reload_songs(self, character_id: Optional[str] = None) -> None:
        """Reload one character's song library, or all libraries when no character is specified."""
        if character_id:
            self._get_manager(character_id).reload_songs()
            return
        for manager in self.singing_manager.values():
            manager.reload_songs()

    def get_song_names(self, character_id: str | None = None) -> tuple[str, ...]:
        """返回指定角色或全部角色曲库中的稳定歌名与展示标题。"""
        managers = (self._get_manager(character_id),) if character_id else tuple(self.singing_manager.values())
        names: list[str] = []
        seen: set[str] = set()
        for manager in managers:
            for metadata in manager.all_songs.values():
                for value in (metadata.song_name, metadata.title):
                    name = str(value or "").strip()
                    if name and name not in seen:
                        seen.add(name)
                        names.append(name)
        return tuple(names)

    async def tag_song_emotions(self, character_id: str, song_name: str) -> list[str]:
        """Classify a song's full lyrics and persist its tags in the song JSON."""
        manager = self._get_manager(character_id)
        metadata = manager.get_song_metadata(song_name)
        if metadata is None:
            return []
        tags = await self.song_emotion_tagger.tag_song(
            metadata.song_name,
            manager.get_full_lyrics(metadata.song_name),
        )
        if tags:
            manager.update_song_emotion_tags(metadata.song_name, tags)
        return tags

    def sing(
        self,
        character_id: str,
        song_name: Optional[str] = None,
        segment: Optional[str] = None,
    ) -> Optional[bytes]:
        """
        演唱指定歌曲的指定段落。

        :param character_id: 角色ID
        :param song_name: 歌曲名称
        :param segment: 歌曲段落
        :return: 音频数据的字节流，如果无法演唱，则返回None
        """
        if segment is None:
            segment = song_name
            song_name = character_id
            character_id = self.default_character_id
        if not song_name or not segment:
            return None
        return self._get_manager(character_id).get_song_segment(song_name, segment)

    def get_segment_lyrics(
        self,
        character_id: str,
        song_name: Optional[str] = None,
        segment: Optional[str] = None,
    ) -> str:
        """
        获取指定歌曲的指定段落的歌词。

        :param character_id: 角色ID
        :param song_name: 歌曲名称
        :param segment: 歌曲段落
        :return: 歌词文本，如果无法获取，则返回空字符串
        """
        if segment is None:
            segment = song_name
            song_name = character_id
            character_id = self.default_character_id
        if not song_name or not segment:
            return ""
        return self._get_manager(character_id).get_segment_lyrics(song_name, segment)

    def get_full_lyrics(
        self,
        character_id: str,
        song_name: Optional[str] = None,
    ) -> str:
        """
        获取指定歌曲的完整歌词。

        :param character_id: 角色ID
        :param song_name: 歌曲名称
        :return: 歌词文本，如果无法获取，则返回空字符串
        """
        if song_name is None:
            song_name = character_id
            character_id = self.default_character_id
        if not song_name:
            return ""
        return self._get_manager(character_id).get_full_lyrics(song_name)
