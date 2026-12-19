"""个人记忆正本的快照、归档恢复及删除事务。"""

from itertools import islice

from sqlalchemy import Column, Integer, MetaData, String, Table, delete, select, update
from sqlalchemy.dialects.sqlite import insert

from src.infrastructure.persistence.transfer_business import ordered_parents

from .schema import acceptances, chunks, contents, objects

PERSONAL = ("user_private", "user_character_private")
TABLES = {"memory_objects": objects, "memory_acceptances": acceptances, "memories": contents}
INDEX_FIELDS = {"index_state", "index_config_hash"}
applied = Table(
    "personal_archive_applied",
    MetaData(),
    Column("preview_id", String, primary_key=True),
    Column("user_id", String, nullable=False),
    Column("imported_count", Integer, nullable=False),
)


def owned(table, user_id):
    return (table.c.subject_user_id == user_id) & table.c.visibility.in_(PERSONAL)


def snapshot(engine, user_id):
    with engine.connect() as db:
        db.exec_driver_sql("BEGIN")
        query = select(acceptances).join(objects, acceptances.c.object_id == objects.c.id)
        queries = {
            "memory_objects": select(objects).where(owned(objects, user_id)).order_by(objects.c.id),
            "memory_acceptances": query.where(owned(objects, user_id)).order_by(acceptances.c.id),
            "memories": select(contents).where(owned_contents(user_id)).order_by(contents.c.id),
        }
        return {
            key: [{k: v for k, v in row.items() if k not in INDEX_FIELDS} for row in db.execute(query).mappings()]
            for key, query in queries.items()
        }


def replacement(engine, user_id, incoming):
    """冻结本次替换的删除集合，续跑时不会扩大范围。"""
    with engine.connect() as db:
        db.exec_driver_sql("BEGIN")
        result = {}
        for key, table in TABLES.items():
            if table is acceptances:
                query = select(table.c.id).join(objects).where(owned(objects, user_id))
            elif table is contents:
                query = select(table.c.id).where(owned_contents(user_id))
            else:
                query = select(table.c.id).where(owned(table, user_id))
            result[key] = sorted(set(db.execute(query).scalars()) - {row["id"] for row in incoming[key]})
        result["chunks"] = [
            key
            for batch in batches(result["memories"])
            for key in db.execute(select(chunks.c.id).where(chunks.c.content_id.in_(batch))).scalars()
        ]
        return result


def delete_personal(engine, user_id, delete_vectors):
    with engine.begin() as db:
        db.exec_driver_sql("BEGIN IMMEDIATE")
        subject = owned(contents, user_id)
        personal = select(contents.c.id).where(subject)
        fragments = chunks.c.content_id.in_(personal)
        # 先提交未就绪状态。即使删除向量后进程中断，也不能再交付这些内容。
        targets = set(db.execute(personal).scalars())
        db.execute(update(contents).where(subject).values(index_state="pending"))
        db.execute(update(chunks).where(fragments).values(index_state="pending"))
    with engine.begin() as db:
        db.exec_driver_sql("BEGIN IMMEDIATE")
        current = db.execute(select(contents.c.id, contents.c.index_state).where(subject)).all()
        if {key for key, _ in current} != targets or any(state != "pending" for _, state in current):
            raise RuntimeError("personal memory changed during deletion; retry deletion")
        acceptance_ids = list(db.execute(select(contents.c.acceptance_id).where(subject).distinct()).scalars())
        removed_ids = list(db.execute(select(chunks.c.id).where(fragments)).scalars())
        delete_vectors(user_id, removed_ids)

        db.exec_driver_sql("PRAGMA defer_foreign_keys=ON")
        db.execute(delete(chunks).where(fragments))
        deleted = db.execute(delete(contents).where(subject)).rowcount
        for batch in batches(acceptance_ids):
            db.execute(
                delete(acceptances).where(
                    acceptances.c.id.in_(batch),
                    ~select(contents.c.id).where(contents.c.acceptance_id == acceptances.c.id).exists(),
                )
            )
        db.execute(
            delete(objects).where(
                owned(objects, user_id),
                ~select(acceptances.c.id).where(acceptances.c.object_id == objects.c.id).exists(),
            )
        )
        return deleted, removed_ids


def owned_contents(user_id):
    return owned(contents, user_id) & contents.c.object_id.in_(select(objects.c.id).where(owned(objects, user_id)))


def check_import(engine, payload):
    """在提交业务正本前报告已有身份冲突。"""
    with engine.connect() as db:
        db.exec_driver_sql("BEGIN")
        for key, table in TABLES.items():
            for batch in batches(payload[key]):
                _check_rows(db, table, batch, required=False)


def batches(values, size=300):
    remaining = iter(values)
    while batch := list(islice(remaining, size)):
        yield batch


def apply(engine, user_id, preview_id, payload, removed, fragments):
    with engine.begin() as db:
        db.exec_driver_sql("BEGIN IMMEDIATE")
        applied.create(db, checkfirst=True)
        rows = ordered_parents(payload["memories"], "id", "reply_to_content_id")
        recorded = db.execute(select(applied).where(applied.c.preview_id == preview_id)).mappings().one_or_none()
        if recorded is None:
            deleted = _remove(db, user_id, removed)
            for key in ("memory_objects", "memory_acceptances"):
                _insert_rows(db, TABLES[key], payload[key])
            imported = _insert_rows(db, contents, rows)
            _insert_rows(db, chunks, fragments)
            db.execute(insert(applied).values(preview_id=preview_id, user_id=user_id, imported_count=imported))
        else:
            if recorded["user_id"] != user_id:
                raise ValueError("TRANSFER_MEMORY_RECEIPT_OWNER_MISMATCH")
            deleted = []
            imported = recorded["imported_count"]
        return (*_projection(db, [row["id"] for row in rows]), imported, deleted)


def _remove(db, user_id, removed):
    deleted = []
    for batch in batches(removed.get("memories", ())):
        ids = select(contents.c.id).where(contents.c.id.in_(batch), owned(contents, user_id))
        deleted.extend(db.execute(select(chunks.c.id).where(chunks.c.content_id.in_(ids))).scalars())
        db.execute(delete(chunks).where(chunks.c.content_id.in_(ids)))
    # SQLite checks the self-reference after each statement. Deferral permits cross-batch parent chains.
    db.exec_driver_sql("PRAGMA defer_foreign_keys=ON")
    for key, table in reversed(TABLES.items()):
        for batch in batches(removed.get(key, ())):
            ownership = (
                owned(table, user_id)
                if table is not acceptances
                else table.c.object_id.in_(select(objects.c.id).where(owned(objects, user_id)))
            )
            db.execute(delete(table).where(table.c.id.in_(batch), ownership))

    return deleted


def _insert_rows(db, table, rows):
    imported = 0
    for batch in batches(rows):
        imported += db.execute(insert(table).on_conflict_do_nothing(), batch).rowcount
        _check_rows(db, table, batch, required=True)
    return imported


def _check_rows(db, table, rows, *, required):
    saved = {
        row["id"]: row
        for row in db.execute(select(table).where(table.c.id.in_([row["id"] for row in rows]))).mappings()
    }
    ignored = INDEX_FIELDS | {"term_counts", "token_count"}
    for row in rows:
        current = saved.get(row["id"])
        if current is None and not required:
            continue
        if current is None or any(current[key] != value for key, value in row.items() if key not in ignored):
            raise ValueError(f"TRANSFER_MEMORY_IDENTITY_CONFLICT: {table.name}")


def _projection(db, ids):
    nodes, fragments = [], []
    for batch in batches(ids):
        nodes.extend(dict(row) for row in db.execute(select(contents).where(contents.c.id.in_(batch))).mappings())
        fragments.extend(
            dict(row) for row in db.execute(select(chunks).where(chunks.c.content_id.in_(batch))).mappings()
        )
    return nodes, fragments


def obsolete_chunks(engine, ids):
    with engine.connect() as db:
        db.exec_driver_sql("BEGIN")
        active = {
            identity
            for batch in batches(ids)
            for identity in db.execute(select(chunks.c.id).where(chunks.c.id.in_(batch))).scalars()
        }
    return sorted(set(ids) - active)
