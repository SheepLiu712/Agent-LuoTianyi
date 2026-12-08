import uuid
from pathlib import Path
from typing import Dict

from sqlalchemy import JSON, URL, Boolean, Column, String, Text, create_engine, or_, select, update
from sqlalchemy.orm import Session, declarative_base, sessionmaker

from src.infrastructure.persistence.memory.batches import batch_identity, song_hash
from src.infrastructure.persistence.memory.records import AcceptedSong, SongRecord
from src.utils.database_schema import guard_version, stamp
from src.utils.server_paths import resolve_server_path

Base = declarative_base()


class Song(Base):
    __tablename__ = "songs"

    uuid = Column(String, primary_key=True, default=lambda: str(uuid.uuid4()))
    name = Column(String, nullable=False)
    safe_name = Column(String, nullable=False)
    uploader = Column(String, nullable=True)  # UP主
    singers = Column(String, nullable=True)  # 演唱
    introduction = Column(Text, nullable=False)  # short_summary
    native_id = Column(Boolean)
    source_key = Column(String)
    occurred_at = Column(String)
    singer_names = Column(JSON)
    aliases = Column(JSON)
    lyric_keywords = Column(JSON)
    input_hash = Column(String)
    index_state = Column(String)
    index_owner = Column(String)
    memory_object_id = Column(String)
    lyrics = Column(Text, nullable=False)  # lyrics (cleaned)


SessionLocal = None
engine = None


def init_song_db(config: Dict):
    """Initialize database tables"""
    global engine, SessionLocal

    engine = open_song_database(config)
    SessionLocal = sessionmaker(autocommit=False, autoflush=False, bind=engine)


def open_song_database(config: dict):
    path = song_database_path(config)
    schema_version = guard_version(path, "songs")
    path.parent.mkdir(parents=True, exist_ok=True)
    database = create_engine(URL.create("sqlite", database=str(path)), connect_args={"check_same_thread": False})
    with database.begin() as connection:
        connection.exec_driver_sql("BEGIN IMMEDIATE")
        Base.metadata.create_all(bind=connection)
        existing = {row[1] for row in connection.exec_driver_sql("PRAGMA table_info(songs)")}
        # 只补齐新增的可空字段，旧版必需列仍由版本契约校验。
        additions = (
            "native_id",
            "source_key",
            "occurred_at",
            "singer_names",
            "aliases",
            "lyric_keywords",
            "input_hash",
            "index_state",
            "index_owner",
            "memory_object_id",
        )
        for name in additions:
            if name not in existing:
                column = Song.__table__.c[name]
                connection.exec_driver_sql(f"ALTER TABLE songs ADD COLUMN {name} {column.type}")
        connection.exec_driver_sql(
            "CREATE INDEX IF NOT EXISTS songs_pending_index ON songs (index_state, memory_object_id) "
            "WHERE index_state = 'pending'"
        )
        connection.exec_driver_sql(
            "CREATE UNIQUE INDEX IF NOT EXISTS songs_source_key_index ON songs (source_key) "
            "WHERE source_key IS NOT NULL"
        )
        if schema_version == 0:
            stamp(connection.connection.driver_connection, "songs")
    return database


def song_database_path(config: dict) -> Path:
    if not isinstance(config, dict):
        raise ValueError("song_database 必须是对象")
    for key in ("db_folder", "db_file"):
        if not isinstance(config.get(key), str) or not config[key].strip():
            raise ValueError(f"song_database.{key} 必须是非空路径")
    return resolve_server_path(config["db_folder"]) / config["db_file"]


def safe_song_name(name: str) -> str:
    return "".join(c for c in name if c.isalnum() or c in (" ", "-", "_")).strip()


class SongRows:
    """歌曲正本的接纳事务和索引状态，供统一记忆存储使用。"""

    def __init__(self, database):
        self._database = database

    def accept(
        self, song: SongRecord, owner: str, occurred_at: str | None, source_key: str | None
    ) -> tuple[AcceptedSong, bool]:
        with Session(self._database) as session, session.begin():
            session.connection().exec_driver_sql("BEGIN IMMEDIATE")
            row = self._resolve_row(session, song, source_key)
            if row is None:
                row = self._new_row(song)
                session.add(row)
            material = {**song, "uuid": row.uuid}
            digest = song_hash(material)
            if row.input_hash is not None:
                if row.input_hash != digest:
                    raise SongContentConflict("same song_id has different content")
                if row.source_key is None:
                    row.source_key = source_key
                if row.singer_names is None:
                    row.singer_names = list(song["singers"])
                return self._accepted(row), False
            self._check_legacy_content(row, material)
            row.source_key = source_key
            row.occurred_at = occurred_at
            row.aliases = list(song["aliases"])
            row.singer_names = list(song["singers"])
            row.lyric_keywords = list(song["lyric_keywords"])
            row.input_hash = digest
            row.index_state = "pending"
            row.index_owner = owner
            row.memory_object_id, _ = batch_identity(None, "song", row.uuid)
            return self._accepted(row), True

    @staticmethod
    def _resolve_row(session: Session, song: SongRecord, source_key: str | None) -> Song | None:
        if source_key is None:
            return session.get(Song, song["uuid"])
        claimed = session.scalar(select(Song).where(Song.source_key == source_key))
        if claimed is not None:
            return claimed
        native = session.get(Song, song["uuid"])
        if native is not None:
            if native.source_key is not None and native.source_key != source_key:
                raise SongContentConflict("song_id belongs to a different source")
            return native
        name = song["name"]
        query = (
            select(Song)
            .where(Song.native_id.is_(None), Song.source_key.is_(None))
            .where(or_(Song.name == name, Song.safe_name == safe_song_name(name)))
            .order_by((Song.name == name).desc(), Song.uuid)
        )
        for row in session.scalars(query):
            # 早期接纳记录缺少来源键，只允许相同资料补登原归属。
            if row.input_hash is None or row.input_hash == song_hash({**song, "uuid": row.uuid}):
                return row
        return None

    @staticmethod
    def _new_row(song: SongRecord) -> Song:
        return Song(
            uuid=song["uuid"],
            native_id=True,
            name=song["name"],
            safe_name=safe_song_name(song["name"]),
            introduction=song["introduction"],
            lyrics=song["lyrics"] or "",
            uploader=song["uploader"],
            singers=",".join(song["singers"]),
        )

    @staticmethod
    def _accepted(row: Song) -> AcceptedSong:
        singers = row.singer_names if row.singer_names is not None else (row.singers or "").split(",")
        record: SongRecord = {
            "uuid": row.uuid,
            "name": row.name,
            "aliases": tuple(row.aliases or ()),
            "introduction": row.introduction,
            "lyrics": row.lyrics or None,
            "uploader": row.uploader or None,
            "singers": tuple(singers) if singers != [""] else (),
            "lyric_keywords": tuple(row.lyric_keywords or ()),
        }
        return AcceptedSong(record, row.index_owner, row.occurred_at, row.input_hash, row.memory_object_id)

    def pending_songs(self) -> tuple[AcceptedSong, ...]:
        with Session(self._database) as session:
            rows = session.scalars(select(Song).where(Song.index_state == "pending").order_by(Song.uuid))
            return tuple(self._accepted(row) for row in rows)

    @staticmethod
    def _check_legacy_content(row: Song, song) -> None:
        original = (row.name, row.introduction, row.lyrics, row.uploader or "", row.singers or "")
        supplied = (
            song["name"],
            song["introduction"],
            song["lyrics"] or "",
            song["uploader"] or "",
            ",".join(song["singers"]),
        )
        if original != supplied:
            raise SongContentConflict("song material differs from the existing authoritative row")

    def mark_ready(self, song_id: str) -> None:
        with Session(self._database) as session, session.begin():
            session.execute(update(Song).where(Song.uuid == song_id).values(index_state="ready"))

    def pending(self, song_id: str | None, object_id: str | None) -> bool:
        with Session(self._database) as session:
            query = select(Song.uuid).where(Song.index_state == "pending")
            if song_id is not None:
                query = query.where(Song.uuid == song_id)
            if object_id is not None:
                query = query.where(Song.memory_object_id == object_id)
            return session.scalar(query.limit(1)) is not None


class SongContentConflict(ValueError):
    pass


def get_song_db():
    """Generator for database session"""
    db = get_song_session()
    try:
        yield db
    finally:
        db.close()


def get_song_session() -> Session:
    """Direct session"""
    global SessionLocal
    if SessionLocal is None:
        # Fallback default path if not initialized explicitly
        init_song_db(
            {
                "db_folder": str(resolve_server_path("data/knowledge")),
                "db_file": "knowledge_db.db",
            }
        )
    return SessionLocal()
