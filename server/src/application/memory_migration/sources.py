"""只读旧库和人工证据清单。"""

import hashlib
import json
import shutil
import sqlite3
from contextlib import closing, contextmanager
from dataclasses import dataclass
from pathlib import Path
from tempfile import TemporaryDirectory

from src.infrastructure.persistence.memory.chroma_index import IndexConfig


@dataclass(frozen=True)
class MigrationSources:
    business: Path
    songs: Path
    memory: Path | None = None
    legacy_index: Path | None = None
    source_index: Path | None = None
    config: Path | None = None
    mapping: Path | None = None
    citywalk: Path | None = None
    legacy_collection: str = "luotianyi_memory"


def digest(value) -> str:
    raw = json.dumps(value, sort_keys=True, ensure_ascii=False, separators=(",", ":"), default=encode_binary).encode()
    return hashlib.sha256(raw).hexdigest()


def encode_binary(value):
    if isinstance(value, bytes):
        return {"sqlite_blob_hex": value.hex()}
    raise TypeError(f"无法计算源值摘要：{type(value).__name__}")


def file_hash(path: Path) -> str:
    result = hashlib.sha256()
    with path.open("rb") as handle:
        for block in iter(lambda: handle.read(1024 * 1024), b""):
            result.update(block)
    return result.hexdigest()


def sqlite_sidecars(path: Path) -> tuple[Path, Path]:
    path = path.resolve()
    return path.with_name(path.name + "-wal"), path.with_name(path.name + "-shm")


@contextmanager
def read_sql(path: Path):
    """有 WAL 时在临时副本恢复已提交事务，避免 SQLite 在源目录写共享内存文件。"""
    path = path.resolve(strict=True)
    with TemporaryDirectory(prefix="memory-migration-") as directory:
        wal, _ = sqlite_sidecars(path)
        snapshot = path
        immutable = "&immutable=1"
        if wal.is_file() and wal.stat().st_size:
            snapshot = Path(directory) / path.name
            shutil.copyfile(path, snapshot)
            copied_wal, _ = sqlite_sidecars(snapshot)
            shutil.copyfile(wal, copied_wal)
            immutable = ""
        with closing(sqlite3.connect(f"{snapshot.as_uri()}?mode=ro{immutable}", uri=True)) as db:
            db.row_factory = sqlite3.Row
            db.execute("PRAGMA query_only=ON")
            yield db


def rows(db, table: str) -> list[dict]:
    if not db.execute("SELECT 1 FROM sqlite_schema WHERE type='table' AND name=?", (table,)).fetchone():
        return []
    quoted = table.replace('"', '""')
    result = [dict(row) for row in db.execute(f'SELECT * FROM "{quoted}"')]
    return sorted(result, key=digest)


def sqlite_info(path: Path) -> dict:
    path = path.resolve()
    wal, _ = sqlite_sidecars(path)
    return {
        "path": str(path),
        "sha256": file_hash(path),
        "wal_sha256": file_hash(wal) if wal.is_file() and wal.stat().st_size else None,
    }


def source_info(sources: MigrationSources) -> dict:
    result = {}
    for name in ("business", "songs", "memory", "legacy_index", "source_index", "config", "mapping", "citywalk"):
        path = getattr(sources, name)
        if path is None:
            continue
        if name in ("business", "songs", "memory", "legacy_index", "source_index"):
            result[name] = index_or_database_info(name, path)
        elif path.is_dir():
            result[name] = {"path": str(path.resolve()), "files": {str(p): file_hash(p) for p in citywalk_files(path)}}
        else:
            result[name] = {"path": str(path.resolve()), "sha256": file_hash(path)}
    return result


def index_or_database_info(name, path):
    if name == "source_index":
        database = path / "chroma" / "chroma.sqlite3"
        return {
            "path": str(path.resolve()),
            "manifest": load_json(path / "index.json", {}),
            "database": sqlite_info(database) if database.is_file() else None,
        }
    database = path / "chroma.sqlite3" if name == "legacy_index" else path
    result = sqlite_info(database)
    with read_sql(database) as db:
        result["user_version"] = db.execute("PRAGMA user_version").fetchone()[0]
        result["application_id"] = db.execute("PRAGMA application_id").fetchone()[0]
    return result


def load_json(path: Path | None, default):
    return json.loads(path.read_text(encoding="utf-8-sig")) if path is not None and path.exists() else default


def decoded(value, default):
    return (
        json.loads(value) if isinstance(value, str) and value else (default if value is None or value == "" else value)
    )


def read_index_config(path: Path) -> IndexConfig:
    value = load_json(path, {})
    expected = value.pop("config_hash", None)
    config = IndexConfig(**value)
    if expected is not None and expected != config.config_hash:
        raise ValueError("索引清单的摘要与参数不一致")
    return config


def citywalk_files(path: Path) -> list[Path]:
    return (
        sorted(p for p in path.glob("citywalk_*.json") if p.name != "citywalk_history.json")
        if path.is_dir()
        else [path]
    )


def read_citywalk_reports(path: Path):
    for file in citywalk_files(path):
        value = load_json(file, {})
        if isinstance(value, list):
            yield from value
        elif file.name.startswith("citywalk_") and not (value.get("report_id") or value.get("id")):
            yield {**value, "report_id": file.stem}
        else:
            yield value


def legacy_vectors(path: Path, collection: str) -> list[dict]:
    with read_sql(path / "chroma.sqlite3") as db:
        known = db.execute("SELECT id FROM collections WHERE name=?", (collection,)).fetchall()
        if len(known) != 1:
            raise ValueError(f"旧索引集合不存在或身份不唯一：{collection}")
        vectors = db.execute(
            "SELECT e.id, e.embedding_id, e.created_at FROM embeddings e "
            "JOIN segments s ON s.id=e.segment_id WHERE s.collection=? ORDER BY e.id",
            (known[0]["id"],),
        )
        result = {row["id"]: {"id": row["embedding_id"], "created_at": row["created_at"]} for row in vectors}
        metadata = db.execute(
            "SELECT m.* FROM embedding_metadata m JOIN embeddings e ON e.id=m.id "
            "JOIN segments s ON s.id=e.segment_id WHERE s.collection=? ORDER BY m.id,m.key",
            (known[0]["id"],),
        )
        for row in metadata:
            value = next((row[key] for key in row.keys() if key.endswith("_value") and row[key] is not None), None)
            result[row["id"]].setdefault("metadata", {})[row["key"]] = value
    return list(result.values())


def ensure_isolated(sources: MigrationSources, *outputs: Path) -> None:
    databases = [sources.business, sources.songs, sources.memory]
    if sources.legacy_index:
        databases.append(sources.legacy_index / "chroma.sqlite3")
    if sources.source_index:
        databases.append(sources.source_index / "chroma" / "chroma.sqlite3")
    database_files = [file for db in filter(None, databases) for file in (db, *sqlite_sidecars(db))]
    files = [*database_files, sources.config, sources.mapping, sources.citywalk]
    directories = [sources.legacy_index, sources.source_index]
    if sources.memory and any((sources.memory.parent / name).exists() for name in ("chroma", "index.json")):
        directories.append(sources.memory.parent)
    for output in outputs:
        resolved = output.resolve()
        for path in filter(None, files + directories):
            source = path.resolve()
            if resolved == source or resolved in source.parents or (source.is_dir() and source in resolved.parents):
                raise ValueError(f"输出目录与源路径重叠：{resolved}，{source}")
            if output.is_file() and source.is_file() and output.samefile(source):
                raise ValueError(f"迁移输出与源指向同一物理文件：{resolved}，{source}")
