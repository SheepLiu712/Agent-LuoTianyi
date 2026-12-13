"""离线提交完整正本，再发布可独立修复的两路投影。"""

import json
import sqlite3
from contextlib import closing
from pathlib import Path
from tempfile import NamedTemporaryFile

from sqlalchemy import URL, create_engine, literal_column, select

from src.infrastructure.persistence.memory._transfer import batches
from src.infrastructure.persistence.memory.chroma_index import initialize_index
from src.infrastructure.persistence.memory.chunking import fragment_row, split_content
from src.infrastructure.persistence.memory.schema import acceptances, chunks, contents, initialize_schema, objects
from src.infrastructure.persistence.memory.store import MemoryStore
from src.infrastructure.persistence.song_knowledge import Song, migrate_song_database, open_song_database

from .mapping import stable_row
from .plan import compile_plan, ordered_contents, report
from .sources import digest, ensure_isolated, read_sql, source_info, sqlite_sidecars


def target_files(target):
    return {
        "business": target / "business.sqlite",
        "songs": target / "songs.sqlite",
        "memory": target / "memory.sqlite",
        "index": target,
        "receipt": target / "migration.json",
        "verified": target / "migration.verified",
    }


def check_outputs(sources, work, target):
    paths = target_files(target)
    reports = [work / name for name in ("plan.json", "summary.json", "issues.jsonl", "dispositions.jsonl")]
    chroma = paths["index"] / "chroma"
    vector_database = chroma / "chroma.sqlite3"
    databases = [paths["business"], paths["songs"], paths["memory"], vector_database]
    sidecars = [sidecar for db in databases for sidecar in sqlite_sidecars(db)]
    outputs = [*paths.values(), *reports, *sidecars, chroma, vector_database, paths["index"] / "index.json"]
    ensure_isolated(sources, work, *outputs)
    for path in outputs:
        if path.is_symlink():
            raise ValueError(f"迁移输出不能是符号链接：{path}")
    if {path.resolve() for path in reports}.intersection(path.resolve() for path in paths.values()):
        raise ValueError("预检报告与目标库路径重叠")
    return paths


def claim_target(plan, target, paths):
    receipt = paths["receipt"]
    expected = {"plan_hash": digest(plan.manifest), "rule_version": plan.manifest["rule_version"]}
    if receipt.exists():
        if json.loads(receipt.read_text(encoding="utf-8")) != expected:
            raise ValueError("已有目标属于不同源快照、映射或索引配置，请更换隔离目标目录")
        return
    if any(path.exists() for key, path in paths.items() if key not in ("receipt", "index")) or any(
        (paths["index"] / name).exists() for name in ("chroma", "index.json")
    ):
        raise ValueError("目标内存在未登记的数据库或索引，请更换隔离目录")
    target.mkdir(parents=True, exist_ok=True)
    with receipt.open("x", encoding="utf-8") as handle:
        json.dump(expected, handle)


def copy_database(source, target):
    if target.is_file():
        return
    with NamedTemporaryFile(suffix=".sqlite", dir=target.parent, delete=False) as handle:
        temp = Path(handle.name)
    try:
        with read_sql(source) as original, closing(sqlite3.connect(temp)) as copy:
            original.backup(copy)
        temp.replace(target)
    finally:
        temp.unlink(missing_ok=True)


def prepare_target(plan, sources, paths):
    copy_database(sources.business, paths["business"])
    copy_database(sources.songs, paths["songs"])
    if source_info(sources) != plan.manifest["sources"]:
        raise RuntimeError("源快照在复制期间发生变化")
    migrate_song_database(paths["songs"])


def fragments_for(nodes, config):
    return [
        fragment_row(fragment, config.config_hash)
        for node in nodes
        for fragment in split_content(node, config.chunker_version)
    ]


def insert_canonical(engine, plan, config):
    initialize_schema(engine)
    ordered = ordered_contents(plan.contents)
    with engine.begin() as db:
        db.exec_driver_sql("BEGIN IMMEDIATE")
        if db.execute(select(contents.c.id).limit(1)).first():
            for table, expected in (
                (contents, plan.contents),
                (objects, plan.objects),
                (acceptances, plan.acceptances),
            ):
                count = 0
                for row in db.execute(select(table)).mappings():
                    original = expected.get(row["id"])
                    if original is None or stable_row(row) != stable_row(original):
                        raise ValueError(f"目标正本已发生变化：{table.name}")
                    count += 1
                if count != len(expected):
                    raise ValueError(f"目标正本已发生变化：{table.name}")
            return {"new_objects": 0, "new_acceptances": 0, "new_contents": 0, "new_fragments": 0}
        for table, records in ((objects, plan.objects), (acceptances, plan.acceptances)):
            for rows in batches(records.values(), 2048):
                db.execute(table.insert(), rows)
        fragment_count = 0
        for group in batches(ordered, 2048):
            pending = [{**node, "index_state": "pending", "index_config_hash": None} for node in group]
            projected = fragments_for(pending, config)
            db.execute(contents.insert(), pending)
            if projected:
                db.execute(chunks.insert(), projected)
            fragment_count += len(projected)
        return {
            "new_objects": len(plan.objects),
            "new_acceptances": len(plan.acceptances),
            "new_contents": len(ordered),
            "new_fragments": fragment_count,
        }


def bind_song_database(path, plan):
    engine = open_song_database({"db_folder": str(path.parent), "db_file": path.name})
    try:
        with engine.begin() as db:
            table = Song.__table__
            for identity, song in plan.songs.items():
                record = song.record
                db.execute(
                    table.update()
                    .where(table.c.uuid == identity, table.c.input_hash.is_(None))
                    .values(
                        occurred_at=song.occurred_at,
                        aliases=list(record["aliases"]),
                        singer_names=list(record["singers"]),
                        lyric_keywords=list(record["lyric_keywords"]),
                        input_hash=song.input_hash,
                        index_state="pending",
                        index_owner=song.owner,
                        memory_object_id=song.object_id,
                    )
                )
    finally:
        engine.dispose()


def ready_songs(path, song_ids):
    with closing(sqlite3.connect(path)) as db, db:
        db.executemany("UPDATE songs SET index_state='ready' WHERE uuid=?", [(identity,) for identity in song_ids])


async def publish(store, engine):
    """离线期间片段行号稳定，按行号分页，等待模型时释放读取连接。"""
    position = literal_column("rowid")
    last = None
    while True:
        with engine.connect() as db:
            query = select(position.label("page_cursor"), chunks).order_by(position).limit(300)
            if last is not None:
                query = query.where(position > last)
            page = [dict(row) for row in db.execute(query).mappings()]
            if not page:
                return
            for item in page:
                last = item.pop("page_cursor")
            ids = {item["content_id"] for item in page}
            nodes = db.execute(select(contents).where(contents.c.id.in_(ids))).mappings().all()
        await store._ensure_index([dict(row) for row in nodes], page)


async def build(sources, config, work, target, embeddings, *, character_id=None, offline=False):
    if not offline:
        raise ValueError("须先停用源和目标数据库的记忆读写")
    paths = check_outputs(sources, work, target)
    plan = compile_plan(sources, config, character_id)
    summary = report(plan, work)
    if not summary["can_build"]:
        raise ValueError(f"预检存在 {summary['blocking_issues']} 项阻断，详见 issues.jsonl")
    plan.dispositions.clear()
    if embeddings.model != config.embedding_model:
        raise ValueError("嵌入模型与目标索引清单不一致")
    claim_target(plan, target, paths)
    paths["verified"].unlink(missing_ok=True)
    prepare_target(plan, sources, paths)
    engine = create_engine(URL.create("sqlite", database=str(paths["memory"].resolve())))
    try:
        changes = insert_canonical(engine, plan, config)
        bind_song_database(paths["songs"].resolve(), plan)
        index = initialize_index(paths["index"], config)
        plan.objects.clear()
        plan.acceptances.clear()
        plan.contents.clear()
        await publish(MemoryStore(engine=engine, vector_index=index, embeddings=embeddings), engine)
        ready_songs(paths["songs"], plan.songs)
    finally:
        engine.dispose()
    return changes
