"""SQLite schema contract shared by startup and read-only deployment checks."""

import json
import os
import re
import shutil
import sqlite3
import time
import uuid
from contextlib import closing
from functools import partial
from pathlib import Path
from tempfile import TemporaryDirectory

CONTRACT_PATH = Path(__file__).with_name("database_schema.json")


def contract():
    return json.loads(CONTRACT_PATH.read_text(encoding="utf-8"))


def snapshot(connection):
    tables = {}
    for (name,) in connection.execute("SELECT name FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%'"):
        quoted = '"' + name.replace('"', '""') + '"'
        tables[name] = {row[1]: row[2].upper() for row in connection.execute(f"PRAGMA table_info({quoted})")}
    return tables


def validate(connection, expected):
    actual = snapshot(connection)
    errors = []
    for table, columns in expected.items():
        for column, kind in columns.items():
            if actual.get(table, {}).get(column) != kind:
                errors.append(f"schema mismatch: {table}.{column}")
    if connection.execute("PRAGMA quick_check").fetchone()[0] != "ok":
        errors.append("SQLite integrity check failed")
    return errors


def database_version(connection):
    return connection.execute("PRAGMA user_version").fetchone()[0]


def connect_read_only(path, *, immutable=False):
    uri = Path(path).resolve().as_uri() + "?mode=ro"
    return sqlite3.connect(uri + ("&immutable=1" if immutable else ""), uri=True)


def file_revision(path):
    info = path.stat()
    return (info.st_dev, info.st_ino, info.st_size, info.st_mtime_ns, info.st_ctime_ns)


def copy_wal_snapshot(path, wal, root):
    shm = path.with_name(path.name + "-shm")
    try:
        before = file_revision(path), file_revision(wal)
        for source in (path, wal, shm) if shm.is_file() else (path, wal):
            shutil.copyfile(source, root / source.name)
        return (file_revision(path), file_revision(wal)) == before
    except FileNotFoundError:
        # A checkpoint can remove the sidecars while they are being copied.
        return False


class SchemaSnapshotChanged(Exception):
    pass


def read_schema_transaction(path, read, *, immutable=False):
    # sqlite3's default busy timeout is five seconds, including for live readers.
    with closing(connect_read_only(path, immutable=immutable)) as connection, connection:
        connection.execute("BEGIN")
        return read(connection)


def read_schema_attempt(path, wal, read):
    before = file_revision(path)
    with path.open("rb") as stream:
        header = stream.read(20)
    if wal.is_file():
        with TemporaryDirectory(prefix="database-schema-") as directory:
            root = Path(directory)
            if not copy_wal_snapshot(path, wal, root):
                raise SchemaSnapshotChanged
            return read_schema_transaction(root / path.name, read)
    # SQLite header bytes 18 and 19 are both 2 for WAL. A normal reader
    # creates WAL sidecars even when the last writer checkpointed and removed them.
    immutable = header[18:20] == b"\x02\x02"
    try:
        return read_schema_transaction(path, read, immutable=immutable)
    finally:
        if immutable and (wal.exists() or file_revision(path) != before):
            raise SchemaSnapshotChanged


def read_schema_snapshot(path, read):
    """Evaluate a read-only schema check against one stable, committed snapshot."""
    path = Path(path).resolve(strict=True)
    wal = path.with_name(path.name + "-wal")
    attempts = 5
    for attempt in range(attempts):
        try:
            return read_schema_attempt(path, wal, read)
        except SchemaSnapshotChanged:
            if attempt + 1 < attempts:
                time.sleep(0.02 * (attempt + 1))

    shm = path.with_name(path.name + "-shm")
    if wal.is_file() and shm.is_file():
        return read_schema_transaction(path, read)
    raise sqlite3.OperationalError("SQLite database changed during schema inspection")


def song_column_errors(connection, requirement, *, complete):
    if not connection.execute("SELECT 1 FROM sqlite_schema WHERE type='table' AND name='songs'").fetchone():
        return ["schema mismatch: missing songs table"]
    baseline = requirement["legacy_tables"]["songs"]
    expected = requirement["tables"]["songs"]
    actual = {row[1]: row for row in connection.execute("PRAGMA table_xinfo(songs)")}
    errors = []
    primary_key = {name: row[5] for name, row in actual.items() if row[5]}
    if primary_key != {"uuid": 1}:
        errors.append("schema mismatch: songs.uuid must be the single-column primary key")
    for name in sorted(actual.keys() - expected.keys()):
        errors.append(f"schema mismatch: unexpected songs.{name}")
    for name, kind in expected.items():
        row = actual.get(name)
        if row is None:
            if complete or name in baseline:
                errors.append(f"schema mismatch: missing songs.{name} ({kind})")
            continue
        if row[2].upper() != kind or row[6]:
            errors.append(f"schema mismatch: songs.{name} must be a stored {kind} column, found {row[2]}")
        if name not in baseline and (row[3] or row[4] is not None):
            errors.append(f"schema mismatch: songs.{name} must be nullable with no default")
    return errors


def predicate_tokens(predicate):
    # Ignore formatting and identifier quoting, preserving the case of SQL string literals.
    tokens = re.findall(r"""'(?:''|[^'])*'|"[^"]*"|`[^`]*`|\[[^\]]*\]|\w+|==|[^\s()]""", predicate)
    return [token if token.startswith("'") else token.strip('"`[]').lower() for token in tokens]


def song_index_error(connection, name, expected, *, complete):
    table = expected["table"]
    entry = connection.execute(
        "SELECT tbl_name, sql FROM sqlite_schema WHERE type IN ('index', 'table', 'view') AND name = ? COLLATE NOCASE",
        (name,),
    ).fetchone()
    if entry is None:
        return f"schema mismatch: missing index {name}" if complete else None
    if entry[0] != table:
        return f"schema mismatch: index {name} belongs to {entry[0]}, expected {table}"
    columns = [row[2] for row in connection.execute("SELECT * FROM pragma_index_info(?)", (name,))]
    flags = next(
        (tuple(row[2:]) for row in connection.execute("PRAGMA index_list(songs)") if row[1].lower() == name),
        None,
    )
    parts = re.split(r"\bWHERE\b", entry[1] or "", maxsplit=1, flags=re.IGNORECASE)
    if columns != expected["columns"] or flags != (0, "c", 1):
        return (
            f"schema mismatch: {name} must be a non-unique partial index on {table}({', '.join(expected['columns'])})"
        )
    if len(parts) != 2 or predicate_tokens(parts[1]) != predicate_tokens(expected["where"]):
        return f"schema mismatch: index {name} must use WHERE {expected['where']}"
    return None


def validate_song_structure(connection, requirement, *, complete):
    errors = song_column_errors(connection, requirement, complete=complete)
    for name, expected in requirement["indexes"].items():
        error = song_index_error(connection, name, expected, complete=complete)
        if error:
            errors.append(error)
    if connection.execute("PRAGMA quick_check").fetchone()[0] != "ok":
        errors.append("SQLite integrity check failed")
    return errors


def inspect_song_schema(connection, requirement):
    version = database_version(connection)
    if version not in (0, 1, requirement["version"]):
        return version, [f"Unsupported songs database schema {version}, expected 0, 1 or {requirement['version']}"]
    return version, validate_song_structure(connection, requirement, complete=version == requirement["version"])


def require_song_schema(connection, *, target_only=False):
    """Validate an opened song snapshot before reading data or performing DDL."""
    requirement = contract()["databases"]["songs"]
    version, errors = inspect_song_schema(connection, requirement)
    if target_only and not errors and version != requirement["version"]:
        errors.append(
            f"songs database schema {version} requires schema {requirement['version']}; "
            "stop writers and run scripts/deploy/release/migrate_database.py --kind songs --database <path>"
        )
    if errors:
        raise RuntimeError("; ".join(errors))
    return version


def inspect_database_schema(connection, requirement):
    if "legacy_tables" in requirement:
        return inspect_song_schema(connection, requirement)
    version = database_version(connection)
    errors = validate(connection, requirement["tables"]) if version == requirement["version"] else []
    if version == 0 and not set(snapshot(connection)) & set(requirement["tables"]):
        errors.append("Unversioned database has no recognized tables")
    return version, errors


def inspect_database(path, requirement):
    """mode=ro never creates a missing database; no business content in the result."""
    return read_schema_snapshot(path, partial(inspect_database_schema, requirement=requirement))


def backup_database(connection, path, version):
    backup = Path(str(path) + f".schema-{version}-backup-" + uuid.uuid4().hex)
    backup.touch(mode=0o600, exist_ok=False)
    os.chmod(backup, 0o600)
    with closing(sqlite3.connect(backup)) as destination:
        connection.backup(destination)
        destination.execute("PRAGMA journal_mode=DELETE")
        if destination.execute("PRAGMA quick_check").fetchone()[0] != "ok":
            raise RuntimeError("Database backup validation failed")
    return backup


def guard_version(path, kind):
    """Reject newer schemas before create_all or legacy migrations can write."""
    if not Path(path).exists():
        return 0
    with closing(connect_read_only(path)) as connection:
        version = database_version(connection)
        expected = contract()["databases"][kind]
        if version not in (0, expected["version"]):
            raise RuntimeError(f"Unsupported {kind} database schema {version}")
        if version == expected["version"]:
            errors = validate(connection, expected["tables"])
            if errors:
                raise RuntimeError("; ".join(errors))
        if version == 0:
            tables = snapshot(connection)
            if tables and not set(tables) & set(expected["tables"]):
                raise RuntimeError("Unrecognized legacy database; refusing migration")
            backup_database(connection, path, version)
        return version


def stamp(connection, kind):
    expected = contract()["databases"][kind]
    errors = (
        validate_song_structure(connection, expected, complete=True)
        if kind == "songs"
        else validate(connection, expected["tables"])
    )
    if errors:
        raise RuntimeError("; ".join(errors))
    connection.execute(f"PRAGMA user_version={expected['version']}")
