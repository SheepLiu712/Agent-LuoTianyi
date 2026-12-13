import io
import json
import os
import pathlib
import re
import traceback
from contextlib import suppress
from threading import RLock
from typing import Any, Dict, List

from src.domain.music_type import OneLyricLine, SongMetadata, SongSegment, WishEntry
from src.infrastructure.media.song_asset_validation import playable_segments, segment_milliseconds
from src.utils.helpers import get_unified_song_name
from src.utils.logger import get_logger
from src.utils.startup_timing import startup_phase

from .errors import EmptySongAudioError
from .wishlist import WishlistManager


class SingingManager:
    def __init__(self, config: Dict[str, Any]):
        self.logger = get_logger(__name__)
        self.config = config
        self.character_name = config.get("character_name", "洛天依")
        self.resource_path = config.get("resource_path")
        if not self.resource_path:
            raise ValueError("SingingManager requires skills.singing.characters.<character_id>.resource_path")
        self.wishlist = WishlistManager(
            str(pathlib.Path(self.resource_path) / "metadata.json"),
            self.logger,
        )
        self._catalog_lock = RLock()
        with startup_phase("songs.catalog"):
            self.reload_songs()

    @staticmethod
    def get_unified_song_name(song_name: str) -> str:
        return get_unified_song_name(song_name)

    # —————初始化获得所有歌曲数据————

    @property
    def all_songs(self) -> dict[str, SongMetadata]:
        return self._catalog[0]

    def _scan_catalog(self):
        self.logger.info(f"Loading music data from {self.resource_path}")
        songs = {}
        names = {}
        aliases = {}
        music_lib = pathlib.Path(self.resource_path) / "songs"
        if not music_lib.exists():
            self.logger.warning(f"Music library path does not exist: {music_lib}")
            return songs, names, aliases

        for song in sorted(os.listdir(music_lib)):
            song_dir = music_lib / song
            if not song_dir.is_dir():
                continue
            try:
                loaded = self._load_song(song_dir, song)
            except Exception as e:
                self.logger.error(f"Failed to load song {song} config: {e}\n{traceback.format_exc()}")
                continue
            if loaded is None:
                continue
            metadata, labels = loaded
            songs[metadata.song_name] = metadata
            for label in labels:
                names.setdefault(label, set()).add(metadata.song_name)
                key = get_unified_song_name(label)
                if key:
                    aliases.setdefault(key, set()).add(metadata.song_name)
        return songs, names, aliases

    def _load_song(
        self, song_dir: pathlib.Path, song: str, *, persist_duration: bool = True
    ) -> tuple[SongMetadata, list[str]] | None:
        """校验并读取一首歌的歌词、音频和元数据文件。"""
        lyrics_file = song_dir / f"{song}.lrc"
        audio_file = song_dir / f"{song}.cleaned.mp3"
        config_file = song_dir / f"{song}.json"
        status_file = song_dir / "workflow_status.json"
        if not config_file.exists() and status_file.is_file():
            status = json.loads(status_file.read_text(encoding="utf-8"))
            if status.get("generate_song_json") is False:
                self.logger.info(f"Song learning pending, excluded from playable catalog: {song}")
                return None
        if not lyrics_file.exists():
            self.logger.warning(f"Lyrics file missing for song {song}")
            return None
        if not audio_file.exists():
            audio_file = song_dir / f"{song}.mp3"
            if not audio_file.exists():
                self.logger.warning(f"Old audio file also missing for song {song}")
                return None
        if not config_file.exists():
            self.logger.warning(f"Config file missing for song {song}")
            return None
        song_config = json.loads(config_file.read_text(encoding="utf-8"))
        if not isinstance(song_config, dict):
            self.logger.warning("Invalid song config %s: expected a JSON object", config_file)
            return None
        title = song_config.get("title", song)
        emotion_tags = self._emotion_tags(song_config.get("emotion_tags"))
        raw_segments = song_config.get("segments", [])
        previous_duration = (song_config.get("audio_duration"), song_config.get("audio_duration_estimate"))
        segments = playable_segments(raw_segments, audio_file, metadata=song_config)
        if persist_duration:
            self._save_audio_duration(config_file, song_config, previous_duration)
        if not segments:
            self.logger.warning(f"No playable segments for song {song}")
            return None
        metadata = SongMetadata(
            song_name=song,
            title=title,
            description=song_config.get("description", ""),
            song_path=str(audio_file),
            lrc_path=str(lyrics_file),
            lrc_offset=song_config.get("lrc_offset", 0),
            segments=segments,
            emotion_tags=emotion_tags,
        )
        return metadata, self._song_names(metadata, song_config.get("aliases"))

    @staticmethod
    def _emotion_tags(tags) -> list[str]:
        if isinstance(tags, str):
            tags = [tags]
        return [str(tag).strip() for tag in tags if str(tag).strip()] if isinstance(tags, list) else []

    @staticmethod
    def _song_names(metadata, aliases):
        extras = [alias for alias in aliases if isinstance(alias, str)] if isinstance(aliases, list) else []
        return [metadata.title, metadata.song_name, *extras]

    def _save_audio_duration(self, config_file: pathlib.Path, song_config: dict, previous_duration: Any) -> None:
        if (song_config.get("audio_duration"), song_config.get("audio_duration_estimate")) == previous_duration:
            return
        temporary = config_file.with_suffix(".duration.tmp")
        try:
            temporary.write_text(json.dumps(song_config, ensure_ascii=False, indent=2), encoding="utf-8")
            temporary.replace(config_file)
        except OSError as exc:
            self.logger.warning(f"Cannot persist song duration: {config_file}: {exc}")
        finally:
            with suppress(OSError):
                temporary.unlink(missing_ok=True)

    def reload_songs(self) -> None:
        with self._catalog_lock:
            songs, names, aliases = self._scan_catalog()
            self._catalog = songs, names, aliases
            self._live_songs = {}
            self.wishlist.sync_existing_songs(set(aliases))
        self.logger.info("Loaded %s songs into music manager", len(songs))

    def _live_song(self, song_dir: pathlib.Path, indexed: SongMetadata) -> tuple[SongMetadata, list[str]] | None:
        song_id = indexed.song_name
        config = song_dir / f"{song_id}.json"
        audio = pathlib.Path(indexed.song_path)
        try:
            if not (song_dir / f"{song_id}.lrc").is_file():
                return None
            # 资源刷新前仍绑定原音频路径，避免同一目录下的音频被替换为另一版本。
            cleaned = song_dir / f"{song_id}.cleaned.mp3"
            if cleaned != audio and cleaned.exists():
                return None
            revision = tuple(
                (stat.st_size, stat.st_mtime_ns, stat.st_ctime_ns) for stat in (config.stat(), audio.stat())
            )
        except (FileNotFoundError, NotADirectoryError):
            return None
        cached = self._live_songs.get(song_id)
        if cached is not None and cached[0] == revision:
            return cached[1]
        try:
            loaded = self._load_song(song_dir, song_id, persist_duration=False)
        except (FileNotFoundError, NotADirectoryError):
            return None
        except (json.JSONDecodeError, UnicodeDecodeError) as error:
            self.logger.warning("Invalid song config %s: %s", config, error)
            loaded = None
        if loaded is not None and pathlib.Path(loaded[0].song_path) != audio:
            return None
        self._live_songs[song_id] = revision, loaded
        return loaded

    def _live_catalog(self) -> tuple[tuple[SongMetadata, list[str]], ...]:
        with self._catalog_lock:
            root = pathlib.Path(self.resource_path) / "songs"
            try:
                directories = set(os.listdir(root))
            except (FileNotFoundError, NotADirectoryError):
                return ()
            return tuple(
                loaded
                for song_id, indexed in self.all_songs.items()
                if song_id in directories and (loaded := self._live_song(root / song_id, indexed)) is not None
            )

    def playable_songs(self) -> tuple[SongMetadata, ...]:
        return tuple(song for song, _ in self._live_catalog())

    def playable_song_matches(self, song_name: str) -> tuple[str, ...]:
        return tuple(song.song_name for song in self.matching_songs(song_name))

    def matching_songs(self, song_name: str) -> tuple[SongMetadata, ...]:
        catalog = self._live_catalog()
        for song, _ in catalog:
            if song.song_name == song_name:
                return (song,)
        name = get_unified_song_name(song_name)
        return tuple(
            song
            for song, labels in catalog
            if song_name in labels or (name and any(get_unified_song_name(label) == name for label in labels))
        )

    def update_song_emotion_tags(self, song_name: str, emotion_tags: list[str]) -> bool:
        metadata = self.get_song_metadata(song_name)
        if metadata is None:
            return False
        config_path = pathlib.Path(metadata.song_path).parent / f"{metadata.song_name}.json"
        if not config_path.exists():
            return False
        try:
            data = json.loads(config_path.read_text(encoding="utf-8"))
            normalized = []
            for tag in emotion_tags:
                value = str(tag).strip()
                if value and value not in normalized:
                    normalized.append(value)
            data["emotion_tags"] = normalized
            tmp_path = config_path.with_suffix(".json.tmp")
            tmp_path.write_text(
                json.dumps(data, ensure_ascii=False, indent=2) + "\n",
                encoding="utf-8",
            )
            tmp_path.replace(config_path)
            metadata.emotion_tags = normalized
            return True
        except Exception as exc:
            self.logger.warning(f"Failed to persist emotion tags for {song_name}: {exc}")
            return False

    # ————歌曲选择相关————

    def add_wished_song(self, song_name: str) -> bool:
        return self.wishlist.add(song_name)

    def get_wished_songs(self) -> Dict[str, WishEntry]:
        """Return all wished songs with their status."""
        return self.wishlist.get_all()

    def get_recently_learned(self) -> List[str]:
        """Return and clear the recently-learned notification list."""
        return self.wishlist.get_recently_learned()

    # ————获取唱段歌词和音频数据————

    def get_segment_lyrics(self, song_name: str, segment_description: str) -> str:
        _, segment = self.resolve_segment(song_name, segment_description)
        return "\n".join(line.content for line in segment.lyrics)

    def get_full_lyrics(self, song_name: str) -> str:
        """获取整首歌歌词。

        优先使用歌曲 JSON 中所有唱段的歌词，避免依赖 LRC 解析；如果唱段歌词不存在，
        则回退读取 lrc 文件并去掉时间戳。
        """
        song_metadata = self.get_song_metadata(song_name)
        if not song_metadata:
            self.logger.warning(f"Song not found: {song_name}")
            return ""

        segment_lines: List[str] = []
        for segment in song_metadata.segments or []:
            for line in self._normalize_lyric_lines(segment.lyrics):
                content = line.content.strip()
                if content:
                    segment_lines.append(content)
        if segment_lines:
            return "\n".join(self._dedupe_adjacent_lines(segment_lines))

        return self._read_lrc_lyrics(song_metadata.lrc_path)

    def _resolve_playable_song(self, song_id: str) -> SongMetadata:
        with self._catalog_lock:
            indexed = self.all_songs.get(song_id)
            song_root = pathlib.Path(self.resource_path) / "songs"
            if indexed is not None and song_root.is_dir() and song_id in os.listdir(song_root):
                loaded = self._live_song(song_root / song_id, indexed)
                if loaded is not None:
                    return loaded[0]
        raise EmptySongAudioError(f"歌曲资源已失效: {song_id}")

    def resolve_segment(self, song_id: str, segment_id: str) -> tuple[SongMetadata, SongSegment]:
        metadata = self._resolve_playable_song(song_id)
        segment = next((item for item in metadata.segments if item.description == segment_id), None)
        if segment is None:
            raise EmptySongAudioError(f"{song_id}/{segment_id}")
        return metadata, segment

    def prepare_segment(
        self, song_id: str, recent_sung_segments: tuple[tuple[str, str], ...]
    ) -> tuple[SongMetadata, SongSegment]:
        metadata = self._resolve_playable_song(song_id)
        last_sung = {
            segment_id: index
            for index, (played_song, segment_id) in enumerate(recent_sung_segments)
            if played_song == song_id
        }
        return metadata, min(metadata.segments, key=lambda segment: last_sung.get(segment.description, -1))

    def get_song_segment(self, song_id: str, segment_id: str) -> bytes:
        metadata, segment = self.resolve_segment(song_id, segment_id)
        audio = self._render_segment_audio(metadata, segment)
        if not audio:
            raise EmptySongAudioError(f"{song_id}/{segment_id}")
        return audio

    def _render_segment_audio(
        self,
        song_metadata: SongMetadata,
        target_segment: SongSegment,
    ) -> bytes | None:
        """Load, normalize, and encode one configured song segment."""

        try:
            from pydub import AudioSegment
        except ImportError:
            self.logger.error("pydub module not found. Please install it using 'pip install pydub'.")
            return None

        audio_path = song_metadata.song_path
        if not os.path.exists(audio_path):
            self.logger.error(f"Audio file does not exist: {audio_path}")
            return None

        try:
            audio: AudioSegment = AudioSegment.from_file(audio_path)
            start_ms, end_ms = segment_milliseconds(target_segment)
            segment_audio = audio[start_ms:end_ms]
            if segment_audio.frame_count() <= 0:
                raise EmptySongAudioError(f"{song_metadata.song_name}/{target_segment.description}")
            target_dbfs = -26.48
            change_in_dbfs = target_dbfs - segment_audio.dBFS
            segment_audio = segment_audio.apply_gain(change_in_dbfs)
            wav_io = io.BytesIO()
            segment_audio.export(wav_io, format="wav")
            return wav_io.getvalue()
        except EmptySongAudioError:
            raise
        except Exception as e:
            self.logger.error(f"Failed to process audio for {song_metadata.song_name}: {e}\n{traceback.format_exc()}")
            return None

    def get_song_metadata(self, song_name: str) -> SongMetadata | None:
        songs, names, aliases = self._catalog
        if song_name in songs:
            return songs[song_name]
        matches = names.get(song_name) or aliases.get(get_unified_song_name(song_name), ())
        return songs[next(iter(matches))] if len(matches) == 1 else None

    @staticmethod
    def _normalize_lyric_lines(raw_lines: Any) -> List[OneLyricLine]:
        real_lyrics: List[OneLyricLine] = []
        if not raw_lines:
            return real_lyrics
        for item in raw_lines:
            if isinstance(item, dict):
                real_lyrics.append(
                    OneLyricLine(
                        duration=float(item.get("duration", 0.0)),
                        content=str(item.get("content", "")),
                    )
                )
            elif isinstance(item, OneLyricLine):
                real_lyrics.append(item)
            elif isinstance(item, str):
                real_lyrics.append(OneLyricLine(duration=0.0, content=item))
        return real_lyrics

    @staticmethod
    def _dedupe_adjacent_lines(lines: List[str]) -> List[str]:
        deduped: List[str] = []
        for line in lines:
            if not deduped or deduped[-1] != line:
                deduped.append(line)
        return deduped

    def _read_lrc_lyrics(self, lrc_path: str) -> str:
        path = pathlib.Path(lrc_path)
        if not path.exists():
            return ""
        lines: List[str] = []
        try:
            for raw_line in path.read_text(encoding="utf-8").splitlines():
                line = re.sub(r"\[[^\]]*\]", "", raw_line).strip()
                if line:
                    lines.append(line)
        except Exception as exc:
            self.logger.warning(f"Failed to read lrc lyrics for {lrc_path}: {exc}")
            return ""
        return "\n".join(self._dedupe_adjacent_lines(lines))
