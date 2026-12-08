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
        obj: ObjectRow,
        acceptance: AcceptanceRow,
        nodes: list[ContentRow],
        fragments: list[ChunkRow],
    ) -> tuple[bool, list[ContentRow], list[ChunkRow]]:
        """在一个 SQL 事务中接纳对象、接纳记录、全部内容及待构建片段。

        Args:
            obj: 本次输入所属对象的完整记录。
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
        with self.engine.begin() as db:
            self._check_config(db)
            # INSERT 首先取得 SQLite 写锁；唯一接纳约束使跨实例并发重试收敛。
            db.execute(insert(objects).values(**obj).on_conflict_do_nothing())
            saved_object = db.execute(select(objects).where(objects.c.id == obj["id"])).mappings().one()
            if any(saved_object[k] != v for k, v in obj.items() if k != "created_at"):
                raise AcceptanceConflict("acceptance object ownership or attributes conflict")
            created = db.execute(insert(acceptances).values(**acceptance).on_conflict_do_nothing()).rowcount == 1
            saved = db.execute(select(acceptances).where(acceptances.c.id == acceptance["id"])).mappings().one()
            if saved["input_hash"] != acceptance["input_hash"] or saved["object_id"] != obj["id"]:
                raise AcceptanceConflict("same acceptance has different input")
            if created:
                db.execute(insert(contents), nodes)
                db.execute(insert(chunks), fragments)
            saved_nodes = (
                db.execute(
                    select(contents).where(contents.c.acceptance_id == acceptance["id"]).order_by(contents.c.position)
                )
                .mappings()
                .all()
            )
            saved_chunks = (
                db.execute(
                    select(chunks)
                    .join(contents)
                    .where(contents.c.acceptance_id == acceptance["id"])
                    .order_by(contents.c.position, chunks.c.position)
                )
                .mappings()
                .all()
            )
            if {n["id"] for n in saved_nodes} != {n["id"] for n in nodes} or {c["id"] for c in saved_chunks} != {
                c["id"] for c in fragments
            }:
                raise RuntimeError("incomplete canonical memory acceptance")
            if obj["kind"] == "song":
                check_song_nodes(nodes, saved_nodes)
            return (
                created,
                [cast(ContentRow, dict(n)) for n in saved_nodes],
                [cast(ChunkRow, dict(c)) for c in saved_chunks],
            )

    def finish_index(self, acceptance_id: str, rows: list[LexicalProjection]) -> None:
        """原子提交一次接纳的关键词投影，并将其全部内容和片段标为 ready。

        Args:
            acceptance_id: 已持久化的接纳记录标识，不是原始业务来源标识。
            rows: 该次接纳全部片段的关键词投影，每个片段恰好出现一次。

        Raises:
            ValueError: rows 为空、重复，或未精确覆盖此次接纳的片段集合。
            IndexConfigurationConflict: 数据库中的索引配置不匹配。

        调用方必须先完成 Chroma 写入及核对；本方法不访问 Chroma，因此不能
        自行证明向量存在。事务失败保留此前 SQL 状态，不撤销已写入的向量；
        调用方可以使用相同片段标识完成重试。其他数据库异常原样传播。
        """
        with self.engine.begin() as db:
            self._check_config(db)
            expected = set(
                db.execute(
                    select(chunks.c.id).join(contents).where(contents.c.acceptance_id == acceptance_id)
                ).scalars()
            )
            if not rows or {r["id"] for r in rows} != expected or len(rows) != len(expected):
                raise ValueError("index completion does not cover the acceptance")
            for row in rows:
                db.execute(
                    update(chunks)
                    .where(chunks.c.id == row["id"])
                    .values(term_counts=row["term_counts"], token_count=row["token_count"], index_state="ready")
                )
            db.execute(
                update(contents)
                .where(contents.c.acceptance_id == acceptance_id)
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


def check_song_nodes(expected, saved) -> None:
    """歌曲投影必须与冻结正本一致。"""
    fields = ("content", "content_kind", "material_map", "occurred_at")
    stored = {node["id"]: node for node in saved}
    if any(node[field] != stored[node["id"]][field] for node in expected for field in fields):
        raise AcceptanceConflict("song content projection differs from the authoritative row")
