"""统一存储入口内部的同步 SQL 事务，不由 Agent 直接调用。"""

from typing import cast

from sqlalchemy import Connection, Engine, select, update
from sqlalchemy.dialects.sqlite import insert

from .errors import AcceptanceConflict, IndexConfigurationConflict
from .records import AcceptanceRow, ChunkRow, ContentRow, LexicalProjection, MemorySnapshot, ObjectRow
from .schema import acceptances, check_schema, chunks, contents, enable_foreign_keys, objects


class SqlMemoryStore:
    """管理接纳正本事务及索引完成事务，仅供统一 MemoryStore 内部调用。

    内部操作为 accept 和 finish_index，均为同步阻塞方法；异步调用方
    应在线程中执行。业务结构、权限及正式材料完整性在上游保证，本类负责
    SQL 约束、接纳冲突和持久化一致性。每次操作独立管理连接与事务，异常
    向上传播且事务回滚；不执行模型请求或 Chroma 操作，也不接管引擎生命周期。
    """

    def __init__(self, engine: Engine, config_hash: str) -> None:
        """绑定已初始化的 SQLite 数据库和本次使用的索引配置摘要。

        Args:
            engine: 已完成四表初始化或迁移的 SQLAlchemy 引擎。
            config_hash: 与持久索引清单一致的配置摘要，由装配方提供。

        Raises:
            ValueError: 引擎不是 SQLite。
            RuntimeError: 缺少表或表字段与当前结构不兼容。
            IndexConfigurationConflict: 已保存的内容或片段使用不同配置。

        启用连接外键检查并读取结构及配置，不创建表、不执行迁移。
        """
        enable_foreign_keys(engine)
        check_schema(engine)
        self.engine = engine
        self.config_hash = config_hash
        with engine.connect() as db:
            self._check_config(db)

    def _check_config(self, db: Connection) -> None:
        """检查数据库已有索引摘要；存在不匹配投影时要求显式重建。"""
        bad_chunk = db.execute(
            select(chunks.c.id).where(chunks.c.index_config_hash != self.config_hash).limit(1)
        ).first()
        bad_content = db.execute(
            select(contents.c.id)
            .where(contents.c.index_config_hash.is_not(None), contents.c.index_config_hash != self.config_hash)
            .limit(1)
        ).first()
        if bad_chunk or bad_content:
            raise IndexConfigurationConflict("index configuration mismatch; explicit rebuild required")

    def accept(
        self,
        obj: ObjectRow | None,
        acceptance: AcceptanceRow,
        nodes: list[ContentRow],
        fragments: list[ChunkRow],
        dynamic_reply: tuple[str, str, str] | None = None,
    ) -> tuple[bool, list[ContentRow], list[ChunkRow]]:
        """在一个 SQL 事务中接纳对象、接纳记录、全部内容及待构建片段。

        Args:
            obj: 本次输入所属对象的完整记录。动态评论仅引用已接纳原帖，此参数为空。
            acceptance: 本次接纳身份、输入摘要及对象引用。
            nodes: 本次接纳的全部内容，非空；新记录的索引状态为 pending。
            fragments: 上述内容的全部片段，非空；使用稳定标识及当前配置摘要。

        Returns:
            (created, saved_nodes, saved_chunks)。created 仅表示是否新建接纳记录，
            不表示索引完成。返回实际持久化的内容和片段，分别按内容 position、
            内容 position 与片段 position 排序，供调用方继续或跳过索引构建。

        Raises:
            AcceptanceConflict: 对象属性冲突，或同一接纳身份的输入摘要／对象不同。
            IndexConfigurationConflict: 数据库中的索引配置不匹配。
            RuntimeError: 已保存的内容或片段标识集合与本次完整输入不一致。

        输入应由 Memory 完成结构和权限校验。相同输入重试复用原记录；本方法
        不更新既有正文。数据库约束及其他存储异常原样传播，不留下部分正本。
        """
        object_id, kind = acceptance["object_id"], acceptance["input_kind"]
        with self.engine.begin() as db:
            if kind in ("dynamic_post", "dynamic_comment"):
                db.exec_driver_sql("BEGIN IMMEDIATE")
            self._check_config(db)
            nodes = prepare_object(db, obj, acceptance, nodes, dynamic_reply)
            created = db.execute(insert(acceptances).values(**acceptance).on_conflict_do_nothing()).rowcount == 1
            saved = db.execute(select(acceptances).where(acceptances.c.id == acceptance["id"])).mappings().one()
            if saved["input_hash"] != acceptance["input_hash"] or saved["object_id"] != object_id:
                raise AcceptanceConflict("same acceptance has different input")
            if created:
                new_nodes = citywalk_new_nodes(db, object_id, nodes) if kind == "citywalk" else nodes
                if new_nodes:
                    ids = {node["id"] for node in new_nodes}
                    db.execute(insert(contents), new_nodes)
                    db.execute(insert(chunks), [row for row in fragments if row["content_id"] in ids])
            return (created, *saved_projection(db, acceptance, nodes, fragments))

    def accepted_dynamic(self, owner, namespace, record_id) -> tuple[list[ContentRow], list[ChunkRow]]:
        """按已接纳身份读取冻结正文和片段，用于复用祖先及恢复其索引。"""
        with self.engine.connect() as db:
            db.exec_driver_sql("BEGIN")
            self._check_config(db)
            node = dynamic_endpoint(db, owner, namespace, record_id)
            if node is None:
                return [], []
            fragments = db.execute(select(chunks).where(chunks.c.content_id == node["id"])).mappings()
            return [cast(ContentRow, dict(node))], [cast(ChunkRow, dict(row)) for row in fragments]

    def finish_index(self, content_ids: set[str], rows: list[LexicalProjection]) -> None:
        """原子提交指定内容的关键词投影，并将对应内容和片段标为 ready。

        Args:
            content_ids: 本次完成索引的内容标识。相同材料可由多份漫步报告引用。
            rows: 指定内容的关键词投影，每个片段恰好出现一次。

        Raises:
            ValueError: rows 为空、重复，或未精确覆盖指定内容的片段集合。
            IndexConfigurationConflict: 数据库中的索引配置不匹配。

        调用方必须先完成 Chroma 写入及核对；本方法不访问 Chroma，因此不能
        自行证明向量存在。事务失败保留此前 SQL 状态，不撤销已写入的向量；
        调用方可以使用相同片段标识完成重试。其他数据库异常原样传播。
        """
        with self.engine.begin() as db:
            self._check_config(db)
            expected = set(db.execute(select(chunks.c.id).where(chunks.c.content_id.in_(content_ids))).scalars())
            if not rows or {r["id"] for r in rows} != expected or len(rows) != len(expected):
                raise ValueError("index completion does not cover the specified contents")
            for row in rows:
                db.execute(
                    update(chunks)
                    .where(chunks.c.id == row["id"])
                    .values(term_counts=row["term_counts"], token_count=row["token_count"], index_state="ready")
                )
            db.execute(
                update(contents)
                .where(contents.c.id.in_(content_ids))
                .values(index_state="ready", index_config_hash=self.config_hash)
            )

    def snapshot(self) -> MemorySnapshot:
        """显式开启 SQLite 读事务，避免多张表读取跨越写入提交。"""
        with self.engine.connect() as db:
            db.exec_driver_sql("BEGIN")
            self._check_config(db)
            return MemorySnapshot(
                [cast(ObjectRow, dict(r)) for r in db.execute(select(objects).order_by(objects.c.id)).mappings()],
                [cast(ContentRow, dict(r)) for r in db.execute(select(contents).order_by(contents.c.id)).mappings()],
                [cast(ChunkRow, dict(r)) for r in db.execute(select(chunks).order_by(chunks.c.id)).mappings()],
            )


def prepare_object(db, obj, acceptance, nodes, dynamic_reply):
    is_comment = acceptance["input_kind"] == "dynamic_comment"
    if is_comment != (dynamic_reply is not None) or any(node["reply_to_content_id"] is not None for node in nodes):
        raise AcceptanceConflict("invalid reply relation in write batch")
    if is_comment:
        if obj is not None:
            raise AcceptanceConflict("dynamic comments only reference accepted roots")
        return resolve_dynamic_reply(db, acceptance, nodes, dynamic_reply)
    if obj is None or obj["id"] != acceptance["object_id"]:
        raise AcceptanceConflict("acceptance requires its canonical object")
    db.execute(insert(objects).values(**obj).on_conflict_do_nothing())
    check_object(db, obj)
    if obj["kind"] == "dynamic_thread":
        saved = dynamic_post_ids(db, obj["id"])
        if saved - {nodes[0]["id"]} or len(nodes) != 1 or nodes[0]["content_kind"] != "post":
            raise AcceptanceConflict("dynamic thread must have exactly one root post")
    return nodes


def dynamic_post_ids(db, object_id):
    return set(
        db.execute(
            select(contents.c.id).where(contents.c.object_id == object_id, contents.c.content_kind == "post")
        ).scalars()
    )


def dynamic_endpoint(db, owner, namespace, record_id):
    return (
        db.execute(
            select(contents)
            .join(acceptances, contents.c.acceptance_id == acceptances.c.id)
            .where(
                acceptances.c.owner_character_id == owner,
                acceptances.c.source_namespace == namespace,
                acceptances.c.source_record_id == record_id,
            )
        )
        .mappings()
        .one_or_none()
    )


def resolve_dynamic_reply(db, acceptance, nodes, link):
    owner = acceptance["owner_character_id"]
    post_id, parent_namespace, parent_id = link
    root = dynamic_endpoint(db, owner, "dynamic_post", post_id)
    parent = dynamic_endpoint(db, owner, parent_namespace, parent_id)
    if root is None or parent is None:
        raise AcceptanceConflict("dynamic root or reply target has not been accepted")
    thread_id = acceptance["object_id"]
    persisted_kind = db.execute(select(objects.c.kind).where(objects.c.id == thread_id)).scalar_one_or_none()
    if (
        persisted_kind != "dynamic_thread"
        or root["object_id"] != thread_id
        or dynamic_post_ids(db, thread_id) != {root["id"]}
    ):
        raise AcceptanceConflict("dynamic reply must belong to a thread with a unique root post")
    if len(nodes) != 1 or nodes[0]["content_kind"] != "comment":
        raise AcceptanceConflict("dynamic comment must have one content node")
    if parent["content_kind"] != {"dynamic_post": "post", "dynamic_comment": "comment"}[parent_namespace]:
        raise AcceptanceConflict("dynamic reply target kind does not match its source")
    validate_dynamic_chain(db, parent, thread_id, root["id"], nodes[0]["id"])
    return [{**nodes[0], "reply_to_content_id": parent["id"]}]


def validate_dynamic_chain(db, parent, thread_id, root_id, new_id):
    seen = {new_id}
    while parent is not None:
        parent_id = parent["id"]
        if parent_id in seen or parent["object_id"] != thread_id:
            raise AcceptanceConflict("cyclic or cross-thread dynamic reply")
        if parent_id == root_id and parent["reply_to_content_id"] is None:
            return
        if parent["content_kind"] != "comment":
            break
        seen.add(parent_id)
        parent = (
            db.execute(select(contents).where(contents.c.id == parent["reply_to_content_id"])).mappings().one_or_none()
        )
    raise AcceptanceConflict("dynamic reply chain does not terminate at the root post")


def check_song_nodes(expected, saved) -> None:
    """歌曲投影必须与冻结正本一致。"""
    fields = ("content", "content_kind", "material_map", "occurred_at")
    stored = {node["id"]: node for node in saved}
    if any(node[field] != stored[node["id"]][field] for node in expected for field in fields):
        raise AcceptanceConflict("song content projection differs from the authoritative row")


def check_object(db: Connection, obj: ObjectRow) -> None:
    stored = db.execute(select(objects).where(objects.c.id == obj["id"])).mappings().one()
    citywalk = obj["kind"] == "citywalk"
    ignored = {"created_at", "occurred_at"} if citywalk else {"created_at"}
    if any(stored[key] != value for key, value in obj.items() if key not in ignored):
        raise AcceptanceConflict("acceptance object ownership or attributes conflict")
    if citywalk and obj["occurred_at"] < stored["occurred_at"]:
        db.execute(update(objects).where(objects.c.id == obj["id"]).values(occurred_at=obj["occurred_at"]))


def citywalk_new_nodes(db: Connection, object_id: str, nodes: list[ContentRow]) -> list[ContentRow]:
    """复用已接纳材料，写入前校验整个报告及活动总结约束。"""
    summaries = {node["id"] for node in nodes if node["content_kind"] == "summary"}
    summaries.update(
        db.execute(
            select(contents.c.id).where(contents.c.object_id == object_id, contents.c.content_kind == "summary")
        ).scalars()
    )
    if len(summaries) > 1:
        raise AcceptanceConflict("citywalk event already has a different summary")
    stored = {
        row["id"]: row
        for row in db.execute(select(contents).where(contents.c.id.in_([node["id"] for node in nodes]))).mappings()
    }
    fields = ("object_id", "content_kind", "content", "occurred_at")
    if any(node[key] != stored[node["id"]][key] for node in nodes if node["id"] in stored for key in fields):
        raise AcceptanceConflict("same citywalk material has different input")
    return [node for node in nodes if node["id"] not in stored]


def saved_projection(
    db: Connection, acceptance: AcceptanceRow, nodes: list[ContentRow], fragments: list[ChunkRow]
) -> tuple[list[ContentRow], list[ChunkRow]]:
    ids = [node["id"] for node in nodes]
    kind = acceptance["input_kind"]
    scope = contents.c.id.in_(ids) if kind == "citywalk" else contents.c.acceptance_id == acceptance["id"]
    stored = {row["id"]: row for row in db.execute(select(contents).where(scope)).mappings()}
    saved_chunks = list(
        db.execute(
            select(chunks).join(contents).where(scope).order_by(contents.c.position, chunks.c.position)
        ).mappings()
    )
    if set(stored) != set(ids) or {row["id"] for row in saved_chunks} != {row["id"] for row in fragments}:
        raise RuntimeError("incomplete canonical memory acceptance")
    saved_nodes = [stored[key] for key in ids]
    if kind == "song":
        check_song_nodes(nodes, saved_nodes)
    if kind == "dynamic_comment" and nodes[0]["reply_to_content_id"] != saved_nodes[0]["reply_to_content_id"]:
        raise AcceptanceConflict("stored dynamic reply differs from its accepted parent")
    return [cast(ContentRow, dict(n)) for n in saved_nodes], [cast(ChunkRow, dict(c)) for c in saved_chunks]
