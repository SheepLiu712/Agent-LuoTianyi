"""四表结构；由显式初始化入口创建，不在 Memory 构造时变更数据库。"""

from sqlalchemy import (
    JSON,
    CheckConstraint,
    Column,
    ForeignKey,
    ForeignKeyConstraint,
    Index,
    Integer,
    MetaData,
    String,
    Table,
    Text,
    UniqueConstraint,
    event,
    inspect,
)

metadata = MetaData()
objects = Table(
    "memory_objects",
    metadata,
    Column("id", String, primary_key=True),
    Column("kind", String, nullable=False),
    Column("source_namespace", String, nullable=False),
    Column("source_record_id", String, nullable=False),
    Column("owner_character_id", String, nullable=False, index=True),
    Column("subject_user_id", String, index=True),
    Column("visibility", String, nullable=False),
    Column("occurred_at", String),
    Column("created_at", String, nullable=False),
    UniqueConstraint("owner_character_id", "source_namespace", "source_record_id"),
)
acceptances = Table(
    "memory_acceptances",
    metadata,
    Column("id", String, primary_key=True),
    Column("owner_character_id", String, nullable=False),
    Column("source_namespace", String, nullable=False),
    Column("source_record_id", String, nullable=False),
    Column("input_kind", String, nullable=False),
    Column("object_id", String, ForeignKey(objects.c.id), nullable=False, index=True),
    Column("input_hash", String, nullable=False),
    Column("created_at", String, nullable=False),
    UniqueConstraint("owner_character_id", "source_namespace", "source_record_id"),
    UniqueConstraint("id", "object_id"),
)
contents = Table(
    "agent_memory_records",
    metadata,
    Column("id", String, primary_key=True),
    Column("object_id", String, ForeignKey(objects.c.id), nullable=False, index=True),
    Column("acceptance_id", String, nullable=False, index=True),
    Column("content_kind", String, nullable=False),
    Column("position", Integer, nullable=False),
    Column("owner_character_id", String, nullable=False, index=True),
    Column("subject_user_id", String, index=True),
    Column("visibility", String, nullable=False),
    Column("content", Text, nullable=False),
    Column("material_map", JSON, nullable=False),
    Column("reply_to_content_id", String, ForeignKey("agent_memory_records.id"), index=True),
    Column("occurred_at", String),
    Column("created_at", String, nullable=False),
    Column("index_state", String, nullable=False),
    Column("index_config_hash", String),
    ForeignKeyConstraint(["acceptance_id", "object_id"], ["memory_acceptances.id", "memory_acceptances.object_id"]),
    UniqueConstraint("acceptance_id", "position"),
    CheckConstraint("position >= 0"),
    CheckConstraint("index_state IN ('pending', 'ready')"),
    CheckConstraint("reply_to_content_id IS NULL OR reply_to_content_id != id"),
    CheckConstraint("(content_kind = 'comment') = (reply_to_content_id IS NOT NULL)"),
)
chunks = Table(
    "memory_chunks",
    metadata,
    Column("id", String, primary_key=True),
    Column("content_id", String, ForeignKey(contents.c.id), nullable=False, index=True),
    Column("position", Integer, nullable=False),
    Column("start_offset", Integer, nullable=False),
    Column("end_offset", Integer, nullable=False),
    Column("chunk_text", Text, nullable=False),
    Column("term_counts", JSON, nullable=False),
    Column("token_count", Integer, nullable=False),
    Column("index_config_hash", String, nullable=False),
    Column("index_state", String, nullable=False),
    UniqueConstraint("content_id", "position"),
    CheckConstraint("position >= 0 AND start_offset >= 0 AND end_offset > start_offset"),
    CheckConstraint("token_count >= 0"),
    CheckConstraint("index_state IN ('pending', 'ready')"),
)


# 常规文本检索只需要读取下列索引列，不回表读取正文与材料。
o, c, f = objects.c, contents.c, chunks.c
search_indexes = (
    Index("ix_memory_scope", o.visibility, o.owner_character_id, o.subject_user_id, o.kind, o.id),
    Index("ix_memory_object_kind", o.kind, o.visibility, o.subject_user_id),
    Index(
        "ix_memory_node_scope", c.object_id, c.visibility, c.owner_character_id, c.subject_user_id, c.index_state, c.id
    ),
    Index("ix_memory_fragment_scope", f.content_id, f.index_state, f.id),
)


def _foreign_keys(dbapi_connection, connection_record, connection_proxy):
    cursor = dbapi_connection.cursor()
    cursor.execute("PRAGMA foreign_keys=ON")
    cursor.close()


def enable_foreign_keys(engine):
    if engine.dialect.name != "sqlite":
        raise ValueError("memory storage requires SQLite")
    if not event.contains(engine, "checkout", _foreign_keys):
        event.listen(engine, "checkout", _foreign_keys)


def check_schema(engine, *, allow_missing=False):
    inspector = inspect(engine)
    existing = set(inspector.get_table_names())
    for table in metadata.sorted_tables:
        if table.name not in existing:
            if allow_missing:
                continue
            raise RuntimeError("memory schema missing; run explicit initialization")
        actual = {column["name"] for column in inspector.get_columns(table.name)}
        if actual != set(table.c.keys()):
            raise RuntimeError(f"memory schema requires explicit migration: {table.name}")


def initialize_schema(engine):
    """仅初始化新结构；已有旧表必须由迁移工具转换，不能原地伪装升级。"""
    enable_foreign_keys(engine)
    check_schema(engine, allow_missing=True)
    metadata.create_all(engine)
    prepare_search_indexes(engine)


def prepare_search_indexes(engine):
    """已有同版正本显式补建检索索引，不触碰正文与向量。"""
    check_schema(engine)
    for index in search_indexes:
        index.create(engine, checkfirst=True)
