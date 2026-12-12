"""Schema upgrades preserve rows, reject unknown versions, and retain SQLite backups."""

import hashlib
import importlib.util
import shutil
import sqlite3
import subprocess
import sys
from contextlib import closing
from pathlib import Path

import pytest
from src.infrastructure.persistence.song_knowledge import migrate_song_database, open_song_database
from src.utils.database_schema import contract, inspect_database

SERVER = Path(__file__).resolve().parents[3]
LEGACY_SONGS = (
    "CREATE TABLE songs (uuid VARCHAR PRIMARY KEY, name VARCHAR NOT NULL, safe_name VARCHAR NOT NULL, "
    "uploader VARCHAR, singers VARCHAR, introduction TEXT NOT NULL, lyrics TEXT NOT NULL)"
)
# Frozen schema created by the old runtime while still reporting user_version=1.
EXTENDED_V1_SONGS = """
CREATE TABLE songs (
    uuid VARCHAR PRIMARY KEY,
    name VARCHAR NOT NULL,
    safe_name VARCHAR NOT NULL,
    uploader VARCHAR,
    singers VARCHAR,
    introduction TEXT NOT NULL,
    lyrics TEXT NOT NULL,
    occurred_at VARCHAR,
    singer_names JSON,
    aliases JSON,
    lyric_keywords JSON,
    input_hash VARCHAR,
    index_state VARCHAR,
    index_owner VARCHAR,
    memory_object_id VARCHAR
)
"""
PENDING_INDEX = "CREATE INDEX songs_pending_index ON songs(index_state, memory_object_id) WHERE index_state = 'pending'"


@pytest.fixture
def database(tmp_path, monkeypatch):
    monkeypatch.syspath_prepend(str(SERVER))
    spec = importlib.util.spec_from_file_location(
        "schema_test_main", SERVER / "src/infrastructure/persistence/database/sql_database.py"
    )
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    path = tmp_path / "existing.db"

    def initialize():
        module.init_sql_db(str(tmp_path), path.name)
        module.engine.dispose()

    return path, initialize


def test_new_database_is_versioned_and_legacy_rows_survive(database):
    path, initialize = database
    initialize()
    with sqlite3.connect(path) as connection:
        assert connection.execute("PRAGMA user_version").fetchone()[0] == 1
        connection.execute("INSERT INTO users(uuid, username, password) VALUES ('u', 'name', 'hash')")
        connection.execute("PRAGMA user_version=0")
    initialize()
    backups = list(path.parent.glob("existing.db.schema-0-backup-*"))
    assert len(backups) == 1
    with sqlite3.connect(path) as connection, sqlite3.connect(backups[0]) as backup:
        assert connection.execute("PRAGMA user_version").fetchone()[0] == 1
        assert backup.execute("PRAGMA user_version").fetchone()[0] == 0
        assert connection.execute("SELECT * FROM users").fetchall() == backup.execute("SELECT * FROM users").fetchall()
    initialize()
    assert list(path.parent.glob("existing.db.schema-0-backup-*")) == backups


def test_newer_database_is_rejected_before_writing(database):
    path, initialize = database
    initialize()
    with sqlite3.connect(path) as connection:
        connection.execute("PRAGMA user_version=2")
    before = path.read_bytes()
    with pytest.raises(RuntimeError, match="Unsupported"):
        initialize()
    assert path.read_bytes() == before
    assert not list(path.parent.glob("*.schema-0-backup-*"))


def test_version_number_does_not_hide_missing_tables(database):
    path, initialize = database
    initialize()
    with sqlite3.connect(path) as connection:
        connection.execute("DROP TABLE users")
    with pytest.raises(RuntimeError, match="schema mismatch"):
        initialize()
    with sqlite3.connect(path) as connection:
        assert not connection.execute("SELECT name FROM sqlite_master WHERE name='users'").fetchall()


def test_offline_migration_entrypoint(database):
    path, initialize = database
    initialize()
    with sqlite3.connect(path) as connection:
        connection.execute("PRAGMA user_version=0")
    process = subprocess.run(
        [
            sys.executable,
            str(SERVER / "scripts/deploy/release/migrate_database.py"),
            "--kind",
            "main",
            "--database",
            str(path),
        ],
        capture_output=True,
        text=True,
    )
    assert process.returncode == 0, process.stderr
    with sqlite3.connect(path) as connection:
        assert connection.execute("PRAGMA user_version").fetchone()[0] == 1
    (backup,) = path.parent.glob("*.schema-0-backup-*")
    assert "main schema 0 -> 1" in process.stdout and str(backup) in process.stdout


def test_failed_legacy_upgrade_keeps_backup_and_does_not_stamp(database):
    path, initialize = database
    initialize()
    with sqlite3.connect(path) as connection:
        connection.execute("ALTER TABLE users RENAME COLUMN username TO legacy_column")
        connection.execute("PRAGMA user_version=0")
    with pytest.raises(RuntimeError, match="schema mismatch"):
        initialize()
    backups = list(path.parent.glob("*.schema-0-backup-*"))
    assert len(backups) == 1
    with sqlite3.connect(path) as connection, sqlite3.connect(backups[0]) as backup:
        assert connection.execute("PRAGMA user_version").fetchone()[0] == 0
        assert backup.execute("PRAGMA user_version").fetchone()[0] == 0
        assert "legacy_column" in {row[1] for row in backup.execute("PRAGMA table_info(users)")}


def song_config(path):
    return {"db_folder": str(path.parent), "db_file": path.name}


def prepare_song_source(path, version, extension):
    with closing(sqlite3.connect(path)) as db, db:
        db.execute(EXTENDED_V1_SONGS if extension == "full" else LEGACY_SONGS)
        if extension == "partial":
            db.execute("ALTER TABLE songs ADD COLUMN aliases JSON")
        db.execute(
            "INSERT INTO songs (uuid, name, safe_name, introduction, lyrics) VALUES "
            "('kept', '纸飞机', '纸飞机', '简介', '歌词')"
        )
        if extension in ("partial", "full"):
            db.execute("UPDATE songs SET aliases=?", ('["别名"]',))
        if extension == "full":
            db.execute("UPDATE songs SET index_state='pending', memory_object_id='kept-object'")
            db.execute(
                'CREATE INDEX songs_pending_index ON songs ("index_state", "memory_object_id") '
                "where (\"index_state\" = 'pending')"
            )
        db.execute(f"PRAGMA user_version={version}")


@pytest.mark.parametrize(("version", "extension"), [(0, "pure"), (1, "pure"), (1, "partial"), (1, "full")])
def test_offline_song_upgrade_preserves_rows_and_existing_extensions(tmp_path, version, extension):
    path = tmp_path / "songs.sqlite"
    prepare_song_source(path, version, extension)
    before = path.read_bytes()
    with pytest.raises(RuntimeError, match=r"migrate_database\.py --kind songs"):
        open_song_database(song_config(path))
    assert path.read_bytes() == before and not list(tmp_path.glob("*.schema-*-backup-*"))

    source, target, backup = migrate_song_database(path)
    assert (source, target) == (version, 2) and backup.name.startswith(f"songs.sqlite.schema-{version}-backup-")
    with closing(sqlite3.connect(path)) as db, closing(sqlite3.connect(backup)) as saved:
        assert db.execute("PRAGMA user_version").fetchone() == (2,)
        assert saved.execute("PRAGMA user_version").fetchone() == (version,)
        assert saved.execute("PRAGMA quick_check").fetchone() == ("ok",)
        assert db.execute("SELECT uuid, lyrics, aliases, index_state, memory_object_id FROM songs").fetchone() == (
            "kept",
            "歌词",
            '["别名"]' if extension != "pure" else None,
            "pending" if extension == "full" else None,
            "kept-object" if extension == "full" else None,
        )
        if extension == "full":
            query = "SELECT sql FROM sqlite_schema WHERE name='songs_pending_index'"
            assert db.execute(query).fetchone() == saved.execute(query).fetchone()
    migrated = path.read_bytes()
    open_song_database(song_config(path)).dispose()
    assert migrate_song_database(path) == (2, 2, None)
    assert path.read_bytes() == migrated and list(tmp_path.glob("*.schema-*-backup-*")) == [backup]


def test_fresh_song_database_starts_at_full_v2(tmp_path):
    path = tmp_path / "new.sqlite"
    open_song_database(song_config(path)).dispose()
    with closing(sqlite3.connect(path)) as db:
        assert db.execute("PRAGMA user_version").fetchone() == (2,)
        assert len(db.execute("PRAGMA table_info(songs)").fetchall()) == 15
        assert [row[2] for row in db.execute("PRAGMA index_info(songs_pending_index)")] == [
            "index_state",
            "memory_object_id",
        ]
        assert db.execute("PRAGMA journal_mode=WAL").fetchone() == ("wal",)
    before = {entry.name: entry.read_bytes() for entry in tmp_path.iterdir()}
    open_song_database(song_config(path)).dispose()
    assert migrate_song_database(path) == (2, 2, None)
    assert {entry.name: entry.read_bytes() for entry in tmp_path.iterdir()} == before


@pytest.mark.parametrize("include_shm", [False, True], ids=["wal-only", "wal-and-shm"])
def test_read_only_schema_checks_use_wal_without_changing_source_directory(tmp_path, include_shm):
    live = tmp_path / "live.sqlite"
    prepare_song_source(live, 0, "pure")
    source = tmp_path / "source"
    source.mkdir()
    with closing(sqlite3.connect(live)) as db:
        db.execute("PRAGMA journal_mode=WAL")
        db.execute("PRAGMA wal_autocheckpoint=0")
        db.execute("PRAGMA user_version=1")
        for name in ("live.sqlite", "live.sqlite-wal", "live.sqlite-shm"):
            if include_shm or not name.endswith("-shm"):
                shutil.copyfile(tmp_path / name, source / name)
    path = source / live.name
    assert int.from_bytes(path.read_bytes()[60:64], "big") == 0
    assert (source / "live.sqlite-shm").exists() is include_shm

    def files():
        return {entry.name: hashlib.sha256(entry.read_bytes()).hexdigest() for entry in source.iterdir()}

    before = files()
    assert inspect_database(path, contract()["databases"]["songs"]) == (1, [])
    assert files() == before


@pytest.mark.parametrize(("commit_limit", "damaged"), [(1, False), (None, False), (None, True)])
def test_schema_inspection_during_committed_wal_writes(tmp_path, monkeypatch, commit_limit, damaged):
    from src.utils import database_schema

    path = tmp_path / "songs.sqlite"
    prepare_song_source(path, 2, "full")
    wal = path.with_name(path.name + "-wal")
    copies = 0
    commits = 0
    copy_file = shutil.copyfile
    with closing(sqlite3.connect(path)) as writer:
        writer.execute("PRAGMA journal_mode=WAL")
        writer.execute("PRAGMA wal_autocheckpoint=0")
        if damaged:
            writer.execute("DROP INDEX songs_pending_index")
        writer.execute("UPDATE songs SET lyrics='first committed value'")
        writer.commit()

        def copy_while_writing(source, target, *args, **kwargs):
            nonlocal copies, commits
            result = copy_file(source, target, *args, **kwargs)
            if source == wal:
                copies += 1
                if commit_limit is None or commits < commit_limit:
                    commits += 1
                    writer.execute("UPDATE songs SET lyrics=?", (f"committed value {commits}",))
                    writer.commit()
            return result

        monkeypatch.setattr(database_schema.shutil, "copyfile", copy_while_writing)
        version, errors = inspect_database(path, contract()["databases"]["songs"])
        assert version == 2
        assert errors == (["schema mismatch: missing index songs_pending_index"] if damaged else [])
        assert copies == (2 if commit_limit else 5)
        assert commits == (commit_limit or 5)


@pytest.mark.parametrize("transition", ["wal-disappears", "wal-created"])
def test_schema_inspection_reselects_reading_mode_when_wal_changes(tmp_path, monkeypatch, transition):
    from src.utils import database_schema

    path = tmp_path / "songs.sqlite"
    prepare_song_source(path, 0, "pure")
    wal = path.with_name(path.name + "-wal")
    with closing(sqlite3.connect(path)) as db:
        db.execute("PRAGMA journal_mode=WAL")
    assert not wal.exists()
    with closing(sqlite3.connect(path)) as writer:

        def commit_version():
            writer.execute("PRAGMA wal_autocheckpoint=0")
            writer.execute("PRAGMA user_version=1")
            assert wal.stat().st_size > 0

        if transition == "wal-disappears":
            commit_version()
            copy_file = shutil.copyfile

            def close_last_writer(source, target):
                result = copy_file(source, target)
                if source == wal:
                    writer.close()
                    assert not wal.exists()
                return result

            monkeypatch.setattr(database_schema.shutil, "copyfile", close_last_writer)
        else:
            connect = database_schema.connect_read_only

            def open_before_first_commit(source, *, immutable=False):
                connection = connect(source, immutable=immutable)
                if source == path.resolve() and immutable:
                    commit_version()
                return connection

            monkeypatch.setattr(database_schema, "connect_read_only", open_before_first_commit)
        assert inspect_database(path, contract()["databases"]["songs"]) == (1, [])
        assert wal.exists() == (transition == "wal-created")


@pytest.mark.parametrize(("version", "primary_key"), [(0, ""), (1, ""), (2, ""), (2, ", PRIMARY KEY (uuid, name)")])
def test_song_database_requires_exact_uuid_primary_key(tmp_path, monkeypatch, version, primary_key):
    monkeypatch.syspath_prepend(str(SERVER / "scripts/deploy/release"))
    from plan_database import inspect_databases

    path = tmp_path / "data/songs.sqlite"
    path.parent.mkdir()
    sql = EXTENDED_V1_SONGS.replace("uuid VARCHAR PRIMARY KEY", "uuid VARCHAR").rstrip().removesuffix(")")
    with closing(sqlite3.connect(path)) as db, db:
        db.execute(sql + primary_key + ")")
        db.execute(PENDING_INDEX)
        db.execute(f"PRAGMA user_version={version}")
    before = path.read_bytes()
    error = "songs.uuid must be the single-column primary key"
    requirement = {**contract()["databases"]["songs"], "path": "data/songs.sqlite"}
    manifest = {
        "databases": {"songs": requirement},
        "database_migrations": [{"kind": "songs", "from": version, "to": 2}],
    }
    result = {"blockers": []}
    inspect_databases(tmp_path, manifest, result)
    assert any(error in message for message in result["blockers"]) and result["migrations"] == []
    with pytest.raises(RuntimeError, match=error):
        open_song_database(song_config(path))
    with pytest.raises(RuntimeError, match=error):
        migrate_song_database(path)
    assert path.read_bytes() == before and not list(path.parent.glob("*.schema-*-backup-*"))


@pytest.mark.parametrize(
    ("version", "extension", "sql", "error"),
    [
        (0, "pure", "ALTER TABLE songs RENAME TO users", "missing songs table"),
        (1, "pure", "ALTER TABLE songs DROP COLUMN lyrics", "missing songs.lyrics"),
        (1, "pure", "ALTER TABLE songs ADD COLUMN aliases TEXT", "songs.aliases must be a stored JSON"),
        (1, "pure", "ALTER TABLE songs ADD COLUMN input_hash VARCHAR DEFAULT ''", "must be nullable with no default"),
        (2, "pure", "SELECT 1", "missing songs.occurred_at"),
        (2, "full", "DROP INDEX songs_pending_index", "missing index songs_pending_index"),
        (3, "full", "SELECT 1", "Unsupported songs database schema 3"),
    ],
)
def test_invalid_song_schema_blocks_without_writing(tmp_path, version, extension, sql, error):
    path = tmp_path / "songs.sqlite"
    prepare_song_source(path, version, extension)
    with closing(sqlite3.connect(path)) as db, db:
        db.execute(sql)
    before = path.read_bytes()
    with pytest.raises(RuntimeError, match=error):
        migrate_song_database(path)
    with pytest.raises(RuntimeError, match=error):
        open_song_database(song_config(path))
    assert path.read_bytes() == before and not list(tmp_path.glob("*.schema-*-backup-*"))


@pytest.mark.parametrize("defect", ["table", "columns", "predicate", "unfiltered"])
def test_same_name_wrong_index_is_not_reused(tmp_path, defect):
    path = tmp_path / "songs.sqlite"
    prepare_song_source(path, 1, "full")
    with closing(sqlite3.connect(path)) as db, db:
        db.execute("DROP INDEX songs_pending_index")
        db.execute("CREATE TABLE other(index_state VARCHAR, memory_object_id VARCHAR)")
        statement = {
            "table": PENDING_INDEX.replace("ON songs", "ON other"),
            "columns": PENDING_INDEX.replace("index_state, memory_object_id", "memory_object_id, index_state"),
            "predicate": PENDING_INDEX.replace("'pending'", "'PENDING'"),
            "unfiltered": PENDING_INDEX.split(" WHERE ")[0],
        }[defect]
        db.execute(statement)
    before = path.read_bytes()
    with pytest.raises(RuntimeError, match="songs_pending_index"):
        migrate_song_database(path)
    assert path.read_bytes() == before and not list(tmp_path.glob("*.schema-*-backup-*"))


def test_song_upgrade_rolls_back_columns_and_index_on_late_failure(tmp_path, monkeypatch):
    from src.infrastructure.persistence import song_knowledge

    path = tmp_path / "songs.sqlite"
    prepare_song_source(path, 1, "pure")
    before = path.read_bytes()

    def fail_after_ddl(connection, kind):
        assert kind == "songs"
        assert len(connection.execute("PRAGMA table_info(songs)").fetchall()) == 15
        assert connection.execute("PRAGMA index_info(songs_pending_index)").fetchall()
        assert connection.execute("PRAGMA user_version").fetchone() == (1,)
        raise RuntimeError("simulated failure before stamping")

    with monkeypatch.context() as patch:
        patch.setattr(song_knowledge, "stamp", fail_after_ddl)
        with pytest.raises(RuntimeError, match="simulated failure"):
            migrate_song_database(path)
    assert path.read_bytes() == before
    (backup,) = tmp_path.glob("*.schema-1-backup-*")
    with closing(sqlite3.connect(backup)) as db:
        assert db.execute("PRAGMA user_version").fetchone() == (1,)
        assert db.execute("SELECT uuid FROM songs").fetchone() == ("kept",)
    assert migrate_song_database(path)[:2] == (1, 2)


def test_explicit_song_migration_does_not_create_missing_database(tmp_path):
    path = tmp_path / "missing.sqlite"
    with pytest.raises(FileNotFoundError):
        migrate_song_database(path)
    assert not path.exists()
