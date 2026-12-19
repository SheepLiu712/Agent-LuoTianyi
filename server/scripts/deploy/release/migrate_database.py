"""Upgrade an existing database schema after stopping all database writers."""

import argparse
import importlib.util
import sys
from contextlib import closing
from glob import escape
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[3]))
from src.utils.database_schema import connect_read_only, contract, database_version  # noqa: E402


def migrate_main_database(path):
    with closing(connect_read_only(path)) as connection:
        version = database_version(connection)
    pattern = escape(path.name) + ".schema-0-backup-*"
    previous = set(path.parent.glob(pattern))
    root = Path(__file__).resolve().parents[3]
    source = root / "src/infrastructure/persistence/database/sql_database.py"
    spec = importlib.util.spec_from_file_location("deployment_database", source)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    module.init_sql_db(str(path.parent), path.name)
    backup = None
    if version == 0:
        (backup,) = set(path.parent.glob(pattern)) - previous
    return version, contract()["databases"]["main"]["version"], backup


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--kind", choices=["main", "songs"], required=True)
    parser.add_argument("--database", type=Path, required=True)
    args = parser.parse_args()
    if not args.database.is_file():
        parser.error("数据库不存在；迁移不会创建替代数据库")
    if args.kind == "main":
        result = migrate_main_database(args.database.absolute())
    else:
        from src.infrastructure.persistence.song_knowledge import migrate_song_database

        result = migrate_song_database(args.database)
    source, target, backup = result
    print(f"{args.kind} schema {source} -> {target}，备份路径：{backup if backup is not None else '无需备份'}")


if __name__ == "__main__":
    main()
