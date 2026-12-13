"""统一存储入口内部的同步 SQL 事务，不由 Agent 直接调用。"""

from collections.abc import Iterator
from contextlib import contextmanager
from dataclasses import replace
from threading import Lock
from typing import cast
from weakref import finalize

from sqlalchemy import Connection, Engine, LargeBinary, case, event, or_, select, update
from sqlalchemy.dialects.sqlite import insert

from src.utils.startup_timing import startup_phase

from ._visibility import CHUNK_NUMBER, SPECIAL_KINDS, VisibilityIndex
from .errors import AcceptanceConflict, IndexConfigurationConflict
from .records import (
    AcceptanceRow,
    ChunkRow,
    ContentRow,
    LexicalProjection,
    MemorySnapshot,
    ObjectRow,
    ReadyChunk,
    SearchScope,
    SearchSnapshot,
)
from .schema import acceptances, check_schema, chunks, contents, enable_foreign_keys, objects

SQLITE_IN_LIMIT = 999


def _rows_by_ids(db: Connection, column, ids: set[str]) -> list[dict]:
    ordered_ids = sorted(ids)
    rows = []
    for offset in range(0, len(ordered_ids), SQLITE_IN_LIMIT):
        batch = ordered_ids[offset : offset + SQLITE_IN_LIMIT]
        rows.extend(dict(row) for row in db.execute(select(column.table).where(column.in_(batch))).mappings())
    return sorted(rows, key=lambda row: row["id"])


def _ready_chunks(db: Connection, ids: set[str] | None = None, *, visibility=None) -> Iterator[ReadyChunk]:
    f = chunks.c
    statement = select(
        CHUNK_NUMBER, f.id, f.content_id, f.chunk_text, f.term_counts.cast(LargeBinary), f.token_count
    ).where(f.index_state == "ready")
    if ids is not None:
        statement = statement.where(f.id.in_(ids))
    # 关键词统计按片段标识更新，最终同分由评分器按标识排序。
    for number, key, node, text, terms, count in db.execute(statement):
        if visibility is not None:
            key = visibility.canonical_id(number, key)
        yield ReadyChunk(key, node, text, terms, count)


def _visible(columns, scope: SearchScope, dynamic):
    terms = [] if dynamic is None else [dynamic]
    if "public" in scope.scopes:
        terms.append(columns.visibility == "public")
    owner = columns.owner_character_id == scope.character_id
    if "character" in scope.scopes:
        terms.append((columns.visibility == "character_private") & owner)
    if "user" in scope.scopes and scope.user_id is not None:
        subject = columns.subject_user_id == scope.user_id
        terms.extend(
            (
                (columns.visibility == "user_private") & subject,
                (columns.visibility == "user_character_private") & subject & owner,
            )
        )
    return or_(*terms)


def _objects_in_scope(scope: SearchScope):
    o = objects.c
    condition = _visible(o, scope, o.kind == "dynamic_thread")
    if scope.object_id is not None:
        condition &= o.id == scope.object_id
    # 精确事件与对象先判断可访问性，类型不符仍由上层按原契约处理。
    if scope.kinds and scope.object_id is None and scope.event_id is None:
        condition &= o.kind.in_(scope.kinds)
    if scope.song_id is not None:
        condition &= (o.kind == "song") & (o.source_record_id == scope.song_id)
    if scope.event_id is not None:
        condition &= (o.kind == "citywalk") & (o.source_record_id == scope.event_id)
    return condition


def _data_version(db):
    return db.info.setdefault("memory_connection", object()), db.exec_driver_sql("PRAGMA data_version").scalar_one()


class PinnedConnection:
    """由调用方保证串行访问。SQLite 的 data_version 只能在同一物理连接上跨事务比较。"""

    def __init__(self, engine: Engine):
        self.connection = engine.connect()
        if engine.url.database not in (None, "", ":memory:"):
            self.connection.detach()
        close = finalize(self, self.connection.close)
        event.listen(engine, "engine_disposed", lambda _: close(), once=True)

    @contextmanager
    def begin(self):
        with self.connection.begin():
            yield self.connection


class SqlMemoryStore:
    """管理接纳正本事务及索引完成事务，仅供统一 MemoryStore 内部调用。

    读写操作均为同步阻塞方法；异步调用方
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
        self.writer: Engine | PinnedConnection = engine
        self.index_lock = Lock()
        self.visibility = VisibilityIndex()
        self._song_version = None
        self._public_songs: SearchSnapshot | None = None
        self.config_hash = config_hash
        with engine.connect() as db:
            with startup_phase("memory.config"):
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
        with self.writer.begin() as db:
            db.exec_driver_sql("BEGIN IMMEDIATE")
            # 两个写入端可能同时在空库启动，首批提交后以已有片段绑定配置。
            bound = db.scalar(select(chunks.c.index_config_hash).limit(1))
            if bound not in (None, self.config_hash) or any(
                r["index_config_hash"] != self.config_hash for r in fragments
            ):
                raise IndexConfigurationConflict("index configuration mismatch; explicit rebuild required")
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
            saved, projected = saved_projection(db, acceptance, nodes, fragments)
            if any(r["index_config_hash"] != self.config_hash for r in projected) or any(
                n["index_config_hash"] not in (None, self.config_hash) for n in saved
            ):
                raise IndexConfigurationConflict("index configuration mismatch; explicit rebuild required")
            if kind == "song":
                self._public_songs = None
            self.visibility.dirty_contents.update(n["id"] for n in saved if n["index_state"] != "ready")
            return created, saved, projected

    def finish_index(self, content_ids: set[str], rows: list[LexicalProjection]) -> list[ReadyChunk]:
        """原子提交本批片段的关键词投影；内容的所有片段就绪后才标为 ready。

        Args:
            content_ids: 本次完成索引的内容标识。相同材料可由多份漫步报告引用。
            rows: 本批片段的关键词投影，每个片段恰好出现一次。

        Raises:
            ValueError: rows 为空、重复，或包含不属于指定内容的片段。
            IndexConfigurationConflict: 数据库中的索引配置不匹配。

        调用方必须先完成 Chroma 写入及核对；本方法不访问 Chroma，因此不能
        自行证明向量存在。事务失败保留此前 SQL 状态，不撤销已写入的向量；
        调用方可以使用相同片段标识完成重试。其他数据库异常原样传播。
        """
        with self.writer.begin() as db:
            db.exec_driver_sql("BEGIN IMMEDIATE")
            ids = {row["id"] for row in rows}
            query = select(chunks.c.id).where(
                chunks.c.content_id.in_(content_ids),
                chunks.c.id.in_(ids),
                chunks.c.index_config_hash == self.config_hash,
            )
            expected = set(db.execute(query).scalars())
            if not rows or ids != expected or len(rows) != len(expected):
                raise ValueError("index completion does not cover the specified contents")
            for row in rows:
                db.execute(
                    update(chunks)
                    .where(chunks.c.id == row["id"])
                    .values(term_counts=row["term_counts"], token_count=row["token_count"], index_state="ready")
                )
            db.execute(
                update(contents)
                .where(
                    contents.c.id.in_(content_ids),
                    ~select(chunks.c.id)
                    .where(chunks.c.content_id == contents.c.id, chunks.c.index_state != "ready")
                    .exists(),
                )
                .values(index_state="ready", index_config_hash=self.config_hash)
            )

            self.visibility.dirty_contents.update(content_ids)
            self._public_songs = None
            return list(_ready_chunks(db, ids))

    @contextmanager
    def _read(self) -> Iterator[Connection]:
        """显式开启 SQLite 读事务，避免多张表读取跨越写入提交。"""
        with self.engine.connect() as db:
            db.exec_driver_sql("BEGIN")
            yield db

    def search_snapshot(self, scope: SearchScope, full: bool) -> SearchSnapshot:
        """普通文本检索在同一读事务内合并共享歌曲与本次授权的候选。"""
        if full or not scope.ranked_without_date or scope.object_id or scope.song_id or scope.event_id:
            with self._read() as db:
                return self._read_projection(db, scope, full)
        with self.index_lock, self.writer.begin() as db:
            db.exec_driver_sql("BEGIN")
            return self._compact_snapshot(db, scope)

    def _compact_snapshot(self, db, scope):
        # 在读取版本号前固定 SQLite 快照，避免检查版本与加载数据跨越另一连接的提交。
        db.scalar(select(objects.c.id).limit(1))
        version = _data_version(db)
        if version != self._song_version:
            self._public_songs = None
            self._song_version = version

        if not scope.kinds or "dynamic_thread" in scope.kinds:
            snapshot = self._read_projection(db, replace(scope, kinds=("dynamic_thread",)), False)
        else:
            snapshot = SearchSnapshot([], [], [], set())

        # 歌曲按写入契约只有公开范围。缓存仅保存公开投影，不保存用户、动态权限或排名。
        if "public" in scope.scopes and (not scope.kinds or "song" in scope.kinds):
            if self._public_songs is None:
                public = replace(scope, user_id=None, scopes=("public",), kinds=("song",))
                self._public_songs = self._read_projection(db, public, False)
            snapshot.objects.extend(self._public_songs.objects)
            snapshot.contents.extend(self._public_songs.contents)
            snapshot.chunks.extend(self._public_songs.chunks)

        if not scope.kinds or set(scope.kinds).difference(SPECIAL_KINDS):
            self.visibility.sync(db, version)
            return replace(snapshot, static_hits=self.visibility.hits(scope))
        return snapshot

    @staticmethod
    def _read_projection(db, scope, full):
        o, c, f = objects.c, contents.c, chunks.c
        owners = select(o.id, o.kind, o.source_record_id, o.owner_character_id, o.subject_user_id, o.visibility)
        nodes = select(
            c.id,
            c.object_id,
            c.owner_character_id,
            c.subject_user_id,
            c.visibility,
            c.content_kind,
            c.index_state,
            c.occurred_at,
            c.position,
            case((c.content_kind.in_(("song_identity", "lyrics")), c.content)).label("content"),
            case((c.content_kind.in_(("comment", "summary", "observation")), c.material_map)).label("material_map"),
        )
        if full:
            owners, nodes = select(objects), select(contents)
        owners = owners.where(_objects_in_scope(scope))
        # 动态帖子保留到业务授权阶段；普通节点按正本可见性缩小范围。
        nodes = nodes.where(
            c.object_id.in_(owners.with_only_columns(o.id)), _visible(c, scope, c.content_kind == "post")
        )
        fragments = select(f.id, f.content_id, f.index_state).where(f.content_id.in_(nodes.with_only_columns(c.id)))

        def read(statement):
            result = db.execute(statement)
            keys = tuple(result.keys())
            return [dict(zip(keys, row)) for row in result]

        return SearchSnapshot(read(owners), read(nodes), read(fragments), set())

    def snapshot(self) -> MemorySnapshot:
        with self._read() as db:
            return MemorySnapshot(
                [cast(ObjectRow, dict(r)) for r in db.execute(select(objects).order_by(objects.c.id)).mappings()],
                [cast(ContentRow, dict(r)) for r in db.execute(select(contents).order_by(contents.c.id)).mappings()],
                [cast(ChunkRow, dict(r)) for r in db.execute(select(chunks).order_by(chunks.c.id)).mappings()],
            )

    def sync_keywords(self, index, previous, before_replace=None):
        """自身提交由写入路径增量维护。其他连接提交或底层重连后，在一致快照内同步。"""
        with self.writer.begin() as db:
            db.exec_driver_sql("BEGIN")
            version = _data_version(db)
            if previous != version:
                if before_replace is not None:
                    before_replace()
                with startup_phase("memory.visibility"):
                    self.visibility.sync(db, version)
                with startup_phase("memory.bm25"):
                    index.replace_snapshot(
                        _ready_chunks(db, visibility=self.visibility), verify_text=previous is not None
                    )
            return version

    def resolve_ranked(self, ranked: list[str]) -> list[str]:
        """融合完成后只为命中片段读取内容标识；已删除的片段不能再交付。"""
        f = chunks.c
        nodes = {}
        with self._read() as db:
            for start in range(0, len(ranked), SQLITE_IN_LIMIT):
                batch = ranked[start : start + SQLITE_IN_LIMIT]
                nodes.update(db.execute(select(f.id, f.content_id).where(f.id.in_(batch))).all())
        return [nodes[key] for key in ranked if key in nodes]

    def verify_ready(self, content_ids: set[str]) -> None:
        """交付前只读正本及片段状态，缺失或未完成均拒绝交付。"""
        c, f = contents.c, chunks.c
        statement = select(c.id, c.index_state, f.index_state, c.index_config_hash, f.index_config_hash).join(
            chunks, f.content_id == c.id
        )
        ids = sorted(content_ids)
        with self._read() as db:
            for offset in range(0, len(ids), SQLITE_IN_LIMIT):
                batch = ids[offset : offset + SQLITE_IN_LIMIT]
                rows = db.execute(statement.where(c.id.in_(batch))).all()
                if {row[0] for row in rows} != set(batch):
                    raise IndexConfigurationConflict("content or projection missing")
                if any(row[1] != "ready" or row[2] != "ready" for row in rows):
                    raise IndexConfigurationConflict("content or projection pending")
                if any(row[3] != self.config_hash or row[4] != self.config_hash for row in rows):
                    raise IndexConfigurationConflict("index configuration mismatch; explicit rebuild required")

    def read_contents_and_objects(self, content_ids: set[str]) -> tuple[list[ObjectRow], list[ContentRow]]:
        """在选择复核的同一读事务内读取候选及其实际所属对象。"""
        with self._read() as db:
            nodes = cast(list[ContentRow], _rows_by_ids(db, contents.c.id, content_ids))
            owners = {row["object_id"] for row in nodes}
            return cast(list[ObjectRow], _rows_by_ids(db, objects.c.id, owners)), nodes

    def read_recalled(self, content_ids: set[str], *, include_related: bool, event_id: str | None) -> MemorySnapshot:
        """从新读事务取得命中、关联材料及同一时点的片段状态。"""
        with self._read() as db:
            nodes = cast(list[ContentRow], _rows_by_ids(db, contents.c.id, content_ids))
            object_ids = {row["object_id"] for row in nodes}
            owner_ids = object_ids
            if event_id is not None:
                event_rows = db.execute(
                    select(objects.c.id).where(objects.c.kind == "citywalk", objects.c.source_record_id == event_id)
                ).scalars()
                owner_ids = object_ids.union(event_rows)
            owners = cast(list[ObjectRow], _rows_by_ids(db, objects.c.id, owner_ids))
            if include_related:
                nodes = cast(list[ContentRow], _rows_by_ids(db, contents.c.object_id, object_ids))
            fragments = cast(list[ChunkRow], _rows_by_ids(db, chunks.c.content_id, {row["id"] for row in nodes}))
            return MemorySnapshot(owners, nodes, fragments)

    def read_content_projections(self, content_ids: set[str]) -> tuple[list[ContentRow], list[ChunkRow]]:
        """读取归档恢复内容及全部对应片段，供索引核验。"""
        with self._read() as db:
            nodes = cast(list[ContentRow], _rows_by_ids(db, contents.c.id, content_ids))
            fragments = cast(list[ChunkRow], _rows_by_ids(db, chunks.c.content_id, content_ids))
            return nodes, fragments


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
