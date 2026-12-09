"""
动态存储层：基于 SQL 数据库的动态（朋友圈）持久化存储。
封装对 DynamicPost、DynamicComment、DynamicReadState 表的操作。
"""

from __future__ import annotations

import json
from datetime import datetime, timezone
from typing import TYPE_CHECKING, Any, Callable, Dict, Optional

from sqlalchemy import and_, func, or_, select
from sqlalchemy.exc import IntegrityError
from sqlalchemy.orm import Session

from src.domain.dynamic_access import DynamicCommentAccess, DynamicPostAccess, DynamicSourceUnavailable
from src.infrastructure.persistence.database.redis_buffer import RedisBuffer
from src.infrastructure.persistence.database.sql_database import (
    DynamicComment,
    DynamicPost,
    DynamicReadState,
)
from src.infrastructure.persistence.database.sql_writer import run_sql_write
from src.utils.logger import get_logger

if TYPE_CHECKING:
    from src.infrastructure.persistence.database.services.user_store import UserStore

logger = get_logger(__name__)


def _dynamic_is_visible_to_user(dynamic: DynamicPost, user_id: str | None) -> bool:
    if dynamic.status != "published":
        return False
    return dynamic.visibility == "global" or (
        dynamic.visibility == "private" and user_id is not None and dynamic.owner_user_id == user_id
    )


def _visible_comment_thread(character_id: str):
    return and_(
        DynamicPost.status == "published",
        or_(
            DynamicPost.visibility == "global",
            and_(
                DynamicPost.visibility == "private",
                DynamicPost.owner_user_id == DynamicComment.owner_user_id,
                or_(DynamicPost.author_type != "agent", DynamicPost.author_id == character_id),
            ),
        ),
    )


class DynamicStore:
    """基于 SQL 数据库的动态存储系统。封装对 DynamicPost、DynamicComment、DynamicReadState 的操作。"""

    def __init__(
        self,
        config: Dict[str, Any],
        sql_session_factory: Callable[[], Session],
        redis_buffer: RedisBuffer,
        user_store: "UserStore",
    ):
        self.config = config
        self.logger = get_logger(__name__)
        self.sql_session_factory = sql_session_factory
        self.user_store = user_store
        _ = redis_buffer  # not used now, but kept for consistency with other stores

    def _get_session(self) -> Session:
        return self.sql_session_factory()

    # ── 静态工具方法 ─────────────────────────────────────────

    @staticmethod
    def _format_timestamp(value: datetime | None) -> Optional[str]:
        if value is None:
            return None
        return value.strftime("%Y-%m-%d %H:%M:%S")

    @staticmethod
    def _encode_page_cursor(timestamp: datetime, object_id: str) -> str:
        return f"{timestamp.isoformat()}|{object_id}"

    @staticmethod
    def _decode_page_cursor(cursor: str | None) -> tuple[datetime, str] | None:
        raw = str(cursor or "").strip()
        if not raw or "|" not in raw:
            return None
        timestamp_raw, object_id = raw.split("|", 1)
        try:
            return datetime.fromisoformat(timestamp_raw), object_id
        except ValueError:
            return None

    @staticmethod
    def _author_display_name(author_type: str, author_id: str, user_names: dict[str, str]) -> str:
        if author_type == "user":
            return user_names.get(author_id, "用户")
        if author_type == "agent":
            return "洛天依" if author_id == "luotianyi" else author_id
        if author_type == "system":
            return "系统"
        return author_id or "未知"

    # ── 内部查询工具 ─────────────────────────────────────────

    def _load_user_names(self, db: Session, user_ids: set[str]) -> dict[str, str]:
        return self.user_store.load_user_names_in_session(db, user_ids)

    def _get_or_create_dynamic_read_state(self, db: Session, user_id: str) -> DynamicReadState:
        state = db.query(DynamicReadState).filter(DynamicReadState.user_id == user_id).first()
        if state is not None:
            return state
        state = DynamicReadState(user_id=user_id)
        db.add(state)
        db.flush()
        return state

    def _get_user_preferences(self, db: Session, user_id: str) -> dict[str, Any]:
        return self.user_store.get_user_preferences_in_session(db, user_id)

    def _get_user_description(self, db: Session, user_id: str) -> str:
        return self.user_store.get_user_description_in_session(db, user_id)

    # ── 序列化方法 ───────────────────────────────────────────

    def _serialize_dynamic_post(
        self,
        dynamic: DynamicPost,
        user_names: dict[str, str],
        comment_count: int = 0,
    ) -> dict[str, Any]:
        image_refs: list[Any] = []
        if dynamic.image_refs:
            try:
                image_refs = json.loads(dynamic.image_refs)
            except json.JSONDecodeError:
                image_refs = []
        return {
            "id": dynamic.id,
            "author_type": dynamic.author_type,
            "author_id": dynamic.author_id,
            "author_name": self._author_display_name(dynamic.author_type, dynamic.author_id, user_names),
            "owner_user_id": dynamic.owner_user_id,
            "visibility": dynamic.visibility,
            "content": dynamic.content,
            "image_refs": image_refs,
            "source_type": dynamic.source_type,
            "source_id": dynamic.source_id,
            "allow_comment": bool(dynamic.allow_comment),
            "memory_policy": dynamic.memory_policy,
            "memory_status": dynamic.memory_status,
            "memory_error": dynamic.memory_error,
            "reply_status": dynamic.reply_status,
            "reply_error": dynamic.reply_error,
            "status": dynamic.status,
            "created_at": self._format_timestamp(dynamic.created_at),
            "updated_at": self._format_timestamp(dynamic.updated_at),
            "comment_count": comment_count,
            "cursor": self._encode_page_cursor(dynamic.created_at, dynamic.id),
        }

    def _serialize_dynamic_comment(
        self,
        comment: DynamicComment,
        user_names: dict[str, str],
    ) -> dict[str, Any]:
        return {
            "id": comment.id,
            "dynamic_id": comment.dynamic_id,
            "author_type": comment.author_type,
            "author_id": comment.author_id,
            "author_name": self._author_display_name(comment.author_type, comment.author_id, user_names),
            "owner_user_id": comment.owner_user_id,
            "parent_comment_id": comment.parent_comment_id,
            "content": comment.content,
            "memory_policy": comment.memory_policy,
            "memory_status": comment.memory_status,
            "memory_error": comment.memory_error,
            "reply_status": comment.reply_status,
            "reply_error": comment.reply_error,
            "status": comment.status,
            "created_at": self._format_timestamp(comment.created_at),
            "updated_at": self._format_timestamp(comment.updated_at),
            "cursor": self._encode_page_cursor(comment.created_at, comment.id),
        }

    def _list_thread_comments(self, db: Session, dynamic_id: str, user_id: str) -> list[dict[str, Any]]:
        rows = (
            self._readable_comments(db, user_id, dynamic_id)
            .order_by(DynamicComment.created_at.asc(), DynamicComment.id.asc())
            .all()
        )
        user_ids = {row.author_id for row in rows if row.author_type == "user"}
        user_names = self._load_user_names(db, user_ids)
        return [self._serialize_dynamic_comment(row, user_names) for row in rows]

    # ── 动态创建与查询 ───────────────────────────────────────

    def get_dynamic_by_source(
        self,
        *,
        author_type: str,
        author_id: str,
        source_type: str,
        source_id: str,
    ) -> Optional[dict[str, Any]]:
        db = self._get_session()
        try:
            dynamic = (
                db.query(DynamicPost)
                .filter(
                    DynamicPost.author_type == author_type,
                    DynamicPost.author_id == author_id,
                    DynamicPost.source_type == source_type,
                    DynamicPost.source_id == source_id,
                    DynamicPost.status == "published",
                )
                .order_by(DynamicPost.created_at.asc(), DynamicPost.id.asc())
                .first()
            )
            if dynamic is None:
                return None
            user_names = self._load_user_names(
                db,
                {dynamic.author_id} if dynamic.author_type == "user" else set(),
            )
            return self._serialize_dynamic_post(dynamic, user_names=user_names)
        finally:
            db.close()

    def create_dynamic(
        self,
        *,
        author_type: str,
        author_id: str,
        content: str,
        owner_user_id: str | None = None,
        visibility: str = "private",
        source_type: str = "user_post",
        source_id: str | None = None,
        allow_comment: bool = True,
        image_refs: list[Any] | None = None,
        memory_policy: str = "candidate",
        memory_status: str | None = None,
        reply_status: str | None = None,
        idempotent_by_source: bool = False,
    ) -> tuple[bool, str, Optional[dict[str, Any]]]:
        normalized_content = str(content or "").strip()
        validation_error = self._validate_dynamic_input(normalized_content, visibility, owner_user_id)
        if validation_error:
            return False, validation_error, None

        db = self._get_session()
        try:
            if idempotent_by_source and source_id:
                db.connection().exec_driver_sql("BEGIN IMMEDIATE")
                existing = self._find_source_dynamic(db, author_type, author_id, source_type, source_id)
                if existing is not None:
                    if existing.owner_user_id != owner_user_id:
                        return False, "动态来源已绑定其他用户", None
                    return self._existing_dynamic_result(db, existing)

            image_refs_raw = json.dumps(image_refs or [], ensure_ascii=False) if image_refs is not None else None
            memory_status, reply_status = self._default_dynamic_statuses(
                memory_policy,
                author_type,
                memory_status,
                reply_status,
            )

            created = run_sql_write(
                lambda: self._create_dynamic_in_session(
                    db=db,
                    author_type=author_type,
                    author_id=author_id,
                    owner_user_id=owner_user_id,
                    visibility=visibility,
                    content=normalized_content,
                    image_refs=image_refs_raw,
                    source_type=source_type,
                    source_id=source_id,
                    allow_comment=allow_comment,
                    memory_policy=memory_policy,
                    memory_status=memory_status,
                    reply_status=reply_status,
                )
            )
            if created is None:
                return False, "动态创建失败", None
            user_names = self._load_user_names(db, {created.author_id} if created.author_type == "user" else set())
            return True, "ok", self._serialize_dynamic_post(created, user_names=user_names, comment_count=0)
        except IntegrityError as e:
            db.rollback()
            if idempotent_by_source and source_id:
                existing = self._find_source_dynamic(
                    db,
                    author_type,
                    author_id,
                    source_type,
                    source_id,
                    owner_user_id=owner_user_id,
                    match_owner=True,
                )
                if existing is not None:
                    return self._existing_dynamic_result(db, existing)
            self.logger.error(f"Failed to create dynamic due to an integrity constraint: {e}")
            return False, "动态创建失败", None
        except Exception as e:
            self.logger.error(f"Failed to create dynamic: {e}")
            db.rollback()
            return False, "动态创建失败", None
        finally:
            db.close()

    @staticmethod
    def _validate_dynamic_input(content: str, visibility: str, owner_user_id: str | None) -> str:
        if not content:
            return "动态内容不能为空"
        if visibility not in {"private", "global"}:
            return "动态可见性无效"
        if visibility == "private" and not owner_user_id:
            return "私有动态必须绑定所属用户"
        return ""

    @staticmethod
    def _default_dynamic_statuses(memory_policy, author_type, memory_status, reply_status):
        return (
            memory_status if memory_status is not None else ("pending" if memory_policy == "candidate" else "disabled"),
            reply_status if reply_status is not None else ("pending" if author_type == "user" else "not_applicable"),
        )

    @staticmethod
    def _find_source_dynamic(
        db,
        author_type,
        author_id,
        source_type,
        source_id,
        *,
        owner_user_id=None,
        match_owner=False,
    ):
        query = db.query(DynamicPost).filter(
            DynamicPost.author_type == author_type,
            DynamicPost.author_id == author_id,
            DynamicPost.source_type == source_type,
            DynamicPost.source_id == source_id,
            DynamicPost.status == "published",
        )
        if match_owner:
            query = query.filter(DynamicPost.owner_user_id == owner_user_id)
        return query.order_by(DynamicPost.created_at.asc(), DynamicPost.id.asc()).first()

    def _existing_dynamic_result(self, db, dynamic):
        user_names = self._load_user_names(
            db,
            {dynamic.author_id} if dynamic.author_type == "user" else set(),
        )
        return True, "dynamic already exists", self._serialize_dynamic_post(dynamic, user_names=user_names)

    def _create_dynamic_in_session(self, *, db, **values):
        owner_user_id = values["owner_user_id"]
        if owner_user_id and not self.user_store.user_exists_in_session(db, owner_user_id):
            return None
        created = DynamicPost(**values, status="published")
        db.add(created)
        db.flush()
        if values["author_type"] != "user":
            self._clamp_dynamic_read_states(db, created.created_at or datetime.now())
        db.commit()
        return created

    def _clamp_dynamic_read_states(self, db, created_at):
        for user_id in self.user_store.list_user_ids_in_session(db):
            state = self._get_or_create_dynamic_read_state(db, user_id)
            if state.last_read_dynamic_at is not None and state.last_read_dynamic_at > created_at:
                state.last_read_dynamic_at = created_at

    def list_dynamics_for_user(
        self,
        user_id: str,
        *,
        limit: int = 20,
        cursor: str | None = None,
    ) -> dict[str, Any]:
        page_size = min(max(int(limit or 20), 1), 100)
        db = self._get_session()
        try:
            query = (
                db.query(DynamicPost)
                .filter(DynamicPost.status == "published")
                .filter(or_(DynamicPost.visibility == "global", DynamicPost.owner_user_id == user_id))
            )
            decoded_cursor = self._decode_page_cursor(cursor)
            if decoded_cursor is not None:
                cursor_time, cursor_id = decoded_cursor
                query = query.filter(
                    or_(
                        DynamicPost.created_at < cursor_time,
                        and_(DynamicPost.created_at == cursor_time, DynamicPost.id < cursor_id),
                    )
                )
            rows = query.order_by(DynamicPost.created_at.desc(), DynamicPost.id.desc()).limit(page_size + 1).all()
            has_more = len(rows) > page_size
            page_rows = rows[:page_size]
            user_names = self._load_user_names(
                db,
                {row.author_id for row in page_rows if row.author_type == "user"},
            )
            dynamic_ids = [row.id for row in page_rows]
            comment_counts: dict[str, int] = {}
            if dynamic_ids:
                counts = (
                    db.query(DynamicComment.dynamic_id, func.count(DynamicComment.id))
                    .filter(DynamicComment.dynamic_id.in_(dynamic_ids))
                    .filter(DynamicComment.status == "published")
                    .filter(DynamicComment.owner_user_id == user_id)
                    .group_by(DynamicComment.dynamic_id)
                    .all()
                )
                comment_counts = {dynamic_id: count for dynamic_id, count in counts}
            items = [self._serialize_dynamic_post(row, user_names, comment_counts.get(row.id, 0)) for row in page_rows]
            next_cursor = items[-1]["cursor"] if has_more and items else None
            return {"items": items, "has_more": has_more, "next_cursor": next_cursor}
        finally:
            db.close()

    def get_dynamic_by_id_for_user(self, user_id: str, dynamic_id: str) -> Optional[DynamicPost]:
        db = self._get_session()
        try:
            dynamic = db.query(DynamicPost).filter(DynamicPost.id == dynamic_id).first()
            if dynamic is None or not _dynamic_is_visible_to_user(dynamic, user_id):
                return None
            db.expunge(dynamic)
            return dynamic
        finally:
            db.close()

    @staticmethod
    def _thread_access(post, user_id, character_id) -> DynamicPostAccess:
        if post is None or post.status == "deleted":
            return "unavailable"
        if not _dynamic_is_visible_to_user(post, user_id):
            return "access_revoked"
        if post.visibility == "global":
            return "global"
        if post.author_type == "agent" and post.author_id != character_id:
            return "access_revoked"
        return "private"

    @classmethod
    def _readable_thread(cls, db, user_id, character_id, dynamic_id):
        post = db.get(DynamicPost, dynamic_id)
        return post if cls._thread_access(post, user_id, character_id) in ("global", "private") else None

    @staticmethod
    def _readable_comments(db, user_id, dynamic_id):
        return db.query(DynamicComment).filter(
            DynamicComment.dynamic_id == dynamic_id,
            DynamicComment.owner_user_id == user_id,
            DynamicComment.status == "published",
        )

    def read_memory_permissions(
        self, user_id: str | None, character_id: str, post_id: str, comment_ids: set[str]
    ) -> tuple[DynamicPostAccess, dict[str, DynamicCommentAccess]]:
        """查询指定来源的状态与权限，不读取评论正文。"""
        with self._get_session() as db:
            db.connection().exec_driver_sql("BEGIN")
            post = db.get(DynamicPost, post_id)
            mode = self._thread_access(post, user_id, character_id)
            if mode in ("global", "private") and post.author_type == "system":
                return "access_revoked", {}
            if mode not in ("global", "private") or not comment_ids:
                return mode, {}
            rows = db.query(DynamicComment.id, DynamicComment.status, DynamicComment.owner_user_id).filter(
                DynamicComment.dynamic_id == post_id, DynamicComment.id.in_(comment_ids)
            )
            states: dict[str, DynamicCommentAccess] = dict.fromkeys(comment_ids, "unavailable")
            for identifier, status, owner_id in rows:
                if status != "deleted":
                    states[identifier] = (
                        "allowed" if status == "published" and owner_id == user_id else "access_revoked"
                    )
            return mode, states

    def read_memory_chain(self, user_id, character_id, target_kind, target_id):
        """读取正式目标及其直接父链，按根帖到目标的顺序返回。"""
        with self._get_session() as db:
            db.connection().exec_driver_sql("BEGIN")
            if target_kind == "post":
                post = self._readable_thread(db, user_id, character_id, target_id)
                if post is None or post.author_type == "system":
                    raise DynamicSourceUnavailable("动态不存在、无权读取或未纳入长期记忆")
                return (self._memory_material(post),)
            if target_kind != "comment":
                raise ValueError("未知动态目标类型")
            target = db.get(DynamicComment, target_id)
            if target is None:
                raise DynamicSourceUnavailable("评论不存在或无权读取")
            post = self._readable_thread(db, user_id, character_id, target.dynamic_id)
            if post is None:
                raise DynamicSourceUnavailable("动态不存在或无权读取")
            if post.author_type == "system":
                raise DynamicSourceUnavailable("系统公告线程不进入长期记忆")
            comments = self._readable_comments(db, user_id, post.id)
            chain = self._memory_comment_chain(comments, target_id)
            return tuple(self._memory_material(row) for row in (post, *chain))

    @staticmethod
    def _memory_comment_chain(comments, target_id):
        chain = []
        seen = set()
        while target_id is not None:
            if target_id in seen:
                raise ValueError("动态评论父链存在循环")
            seen.add(target_id)
            row = comments.filter(DynamicComment.id == target_id).one_or_none()
            if row is None:
                raise DynamicSourceUnavailable("评论或父评论不存在或无权读取")
            chain.append(row)
            target_id = row.parent_comment_id
        return tuple(reversed(chain))

    @staticmethod
    def _memory_material(row):
        post = isinstance(row, DynamicPost)
        return {
            "id": row.id,
            "kind": "post" if post else "comment",
            "author_type": row.author_type,
            "author_id": row.author_id,
            "owner_user_id": row.owner_user_id,
            "visibility": row.visibility if post else "private",
            "content": row.content,
            "occurred_at": row.created_at.astimezone(timezone.utc),
            "parent_comment_id": None if post else row.parent_comment_id,
        }

    def read_memory_status(self, target_kind: str, target_id: str) -> str | None:
        model = {"post": DynamicPost, "comment": DynamicComment}[target_kind]
        with self._get_session() as db:
            return db.query(model.memory_status).filter(model.id == target_id).scalar()

    def pending_character_memory(self, character_id: str) -> tuple[tuple[str, str, str | None], ...]:
        """列出待索引标识，由恢复流程核验发布状态及线程权限。"""
        with self._get_session() as db:
            return tuple(
                (kind, identifier, user_id)
                for kind, model in (("post", DynamicPost), ("comment", DynamicComment))
                for identifier, user_id in (
                    db.query(model.id, model.owner_user_id)
                    .filter(
                        model.author_type == "agent",
                        model.author_id == character_id,
                        model.memory_status == "pending",
                    )
                    .order_by(model.created_at, model.id)
                )
            )

    def skip_unavailable_memory(self, target_kind: str, target_id: str, reason: str) -> None:
        model = {"post": DynamicPost, "comment": DynamicComment}[target_kind]
        with self._get_session() as db:
            db.query(model).filter(model.id == target_id, model.memory_status == "pending").update(
                {"memory_status": "ignored", "memory_error": reason}, synchronize_session=False
            )
            db.commit()

    def disable_legacy_system_comment_memory(self) -> None:
        """结清旧版本为系统公告评论登记的待索引状态。"""
        with self._get_session() as db:
            system_threads = select(DynamicPost.id).where(DynamicPost.author_type == "system")
            db.query(DynamicComment).filter(
                DynamicComment.dynamic_id.in_(system_threads), DynamicComment.memory_status == "pending"
            ).update(
                {"memory_policy": "disabled", "memory_status": "disabled", "memory_error": None},
                synchronize_session=False,
            )
            db.commit()

    def read_thread(self, user_id: str | None, character_id: str, dynamic_id: str):
        with self._get_session() as db:
            db.connection().exec_driver_sql("BEGIN")
            post = self._readable_thread(db, user_id, character_id, dynamic_id)
            if post is None:
                raise DynamicSourceUnavailable("动态不存在或无权读取")
            comments = (
                self._readable_comments(db, user_id, dynamic_id)
                .order_by(DynamicComment.created_at, DynamicComment.id)
                .all()
            )
            user_ids = {row.author_id for row in (post, *comments) if row.author_type == "user"}
            names = self._load_user_names(db, user_ids)
            return self._serialize_dynamic_post(post, names), [
                self._serialize_dynamic_comment(row, names) for row in comments
            ]

    def create_agent_reply(self, *, identity, character_id, dynamic_id, owner_user_id, parent_comment_id, content):
        def existing():
            with self._get_session() as db:
                row = db.get(DynamicComment, identity)
                if row is None:
                    return None
                if (row.author_id, row.dynamic_id, row.owner_user_id, row.parent_comment_id) != (
                    character_id,
                    dynamic_id,
                    owner_user_id,
                    parent_comment_id,
                ):
                    raise ValueError("动态回复提交身份与目标冲突")
                return row.id

        identifier = existing()
        if identifier is not None:
            return identifier, False
        ok, _, item = self.create_dynamic_comment(
            dynamic_id=dynamic_id,
            author_type="agent",
            author_id=character_id,
            owner_user_id=owner_user_id,
            parent_comment_id=parent_comment_id,
            content=content,
            memory_policy="candidate",
            memory_status="pending",
            reply_status="not_applicable",
            comment_id=identity,
        )
        if ok and item:
            return item["id"], True
        identifier = existing()
        if identifier is not None:
            return identifier, False
        raise RuntimeError("动态回复未成功提交")

    # ── 评论创建与查询 ───────────────────────────────────────

    def list_dynamic_comments_for_user(
        self,
        user_id: str,
        dynamic_id: str,
        *,
        limit: int = 100,
        cursor: str | None = None,
    ) -> tuple[bool, str, dict[str, Any]]:
        page_size = min(max(int(limit or 100), 1), 200)
        db = self._get_session()
        try:
            dynamic = db.query(DynamicPost).filter(DynamicPost.id == dynamic_id).first()
            if dynamic is None or not _dynamic_is_visible_to_user(dynamic, user_id):
                return False, "动态不存在或无权访问", {"items": [], "has_more": False, "next_cursor": None}

            query = (
                db.query(DynamicComment)
                .filter(DynamicComment.dynamic_id == dynamic_id)
                .filter(DynamicComment.owner_user_id == user_id)
                .filter(DynamicComment.status == "published")
            )
            decoded_cursor = self._decode_page_cursor(cursor)
            if decoded_cursor is not None:
                cursor_time, cursor_id = decoded_cursor
                query = query.filter(
                    or_(
                        DynamicComment.created_at > cursor_time,
                        and_(DynamicComment.created_at == cursor_time, DynamicComment.id > cursor_id),
                    )
                )
            rows = query.order_by(DynamicComment.created_at.asc(), DynamicComment.id.asc()).limit(page_size + 1).all()
            has_more = len(rows) > page_size
            page_rows = rows[:page_size]
            user_names = self._load_user_names(
                db,
                {row.author_id for row in page_rows if row.author_type == "user"},
            )
            items = [self._serialize_dynamic_comment(row, user_names) for row in page_rows]
            next_cursor = items[-1]["cursor"] if has_more and items else None
            return True, "ok", {"items": items, "has_more": has_more, "next_cursor": next_cursor}
        finally:
            db.close()

    def create_dynamic_comment(
        self,
        *,
        dynamic_id: str,
        author_type: str,
        author_id: str,
        owner_user_id: str,
        content: str,
        parent_comment_id: str | None = None,
        memory_policy: str = "candidate",
        memory_status: str | None = None,
        reply_status: str | None = None,
        comment_id: str | None = None,
    ) -> tuple[bool, str, Optional[dict[str, Any]]]:
        normalized_content = str(content or "").strip()
        if not normalized_content:
            return False, "评论内容不能为空", None

        db = self._get_session()
        try:
            if memory_status is None:
                memory_status = "pending" if memory_policy == "candidate" else "disabled"
            if reply_status is None:
                reply_status = "pending" if author_type == "user" else "not_applicable"
            created = run_sql_write(
                lambda: self._create_comment_in_session(
                    db=db,
                    id=comment_id,
                    dynamic_id=dynamic_id,
                    author_type=author_type,
                    author_id=author_id,
                    owner_user_id=owner_user_id,
                    parent_comment_id=parent_comment_id,
                    content=normalized_content,
                    memory_policy=memory_policy,
                    memory_status=memory_status,
                    reply_status=reply_status,
                )
            )
            if created is None:
                return False, "评论创建失败", None
            user_names = self._load_user_names(db, {created.author_id} if created.author_type == "user" else set())
            return True, "ok", self._serialize_dynamic_comment(created, user_names)
        except Exception as e:
            self.logger.error(f"Failed to create dynamic comment: {e}")
            db.rollback()
            return False, "评论创建失败", None
        finally:
            db.close()

    def _create_comment_in_session(self, *, db, **values):
        dynamic = db.query(DynamicPost).filter(DynamicPost.id == values["dynamic_id"]).first()
        if not self._can_comment(dynamic, values["author_type"], values["owner_user_id"]):
            return None
        if not self._valid_parent_comment(
            db,
            values["parent_comment_id"],
            values["dynamic_id"],
            values["owner_user_id"],
        ):
            return None
        if not self.user_store.user_exists_in_session(db, values["owner_user_id"]):
            return None
        if dynamic.author_type == "system":
            values.update(memory_policy="disabled", memory_status="disabled")
        created = DynamicComment(**values, status="published")
        db.add(created)
        db.flush()
        db.commit()
        return created

    @staticmethod
    def _can_comment(dynamic, author_type, owner_user_id):
        if dynamic is None or dynamic.status != "published" or not dynamic.allow_comment:
            return False
        if author_type == "user" and not _dynamic_is_visible_to_user(dynamic, owner_user_id):
            return False
        return dynamic.visibility != "private" or dynamic.owner_user_id == owner_user_id

    @staticmethod
    def _valid_parent_comment(db, parent_comment_id, dynamic_id, owner_user_id):
        if not parent_comment_id:
            return True
        parent = db.query(DynamicComment).filter(DynamicComment.id == parent_comment_id).first()
        return parent is not None and parent.dynamic_id == dynamic_id and parent.owner_user_id == owner_user_id

    # ── 未读状态 ─────────────────────────────────────────────

    def get_dynamic_unread_status(self, user_id: str) -> dict[str, Any]:
        db = self._get_session()
        try:
            state = self._get_or_create_dynamic_read_state(db, user_id)
            db.commit()
            unread_dynamic_count = (
                db.query(func.count(DynamicPost.id))
                .filter(DynamicPost.status == "published")
                .filter(DynamicPost.author_type != "user")
                .filter(or_(DynamicPost.visibility == "global", DynamicPost.owner_user_id == user_id))
                .filter(
                    DynamicPost.created_at > state.last_read_dynamic_at
                    if state.last_read_dynamic_at is not None
                    else True
                )
                .scalar()
                or 0
            )
            unread_comment_count = (
                db.query(func.count(DynamicComment.id))
                .filter(DynamicComment.status == "published")
                .filter(DynamicComment.owner_user_id == user_id)
                .filter(DynamicComment.author_type != "user")
                .filter(
                    DynamicComment.created_at > state.last_read_comment_at
                    if state.last_read_comment_at is not None
                    else True
                )
                .scalar()
                or 0
            )
            total = unread_dynamic_count + unread_comment_count
            return {
                "has_unread": total > 0,
                "unread_count": total,
                "unread_dynamic_count": unread_dynamic_count,
                "unread_comment_count": unread_comment_count,
                "last_read_dynamic_at": self._format_timestamp(state.last_read_dynamic_at),
                "last_read_comment_at": self._format_timestamp(state.last_read_comment_at),
            }
        finally:
            db.close()

    def mark_dynamic_read(self, user_id: str) -> dict[str, Any]:
        db = self._get_session()
        try:
            now = datetime.now()

            def _write() -> DynamicReadState:
                state = self._get_or_create_dynamic_read_state(db, user_id)
                state.last_read_dynamic_at = now
                state.last_read_comment_at = now
                db.commit()
                return state

            state = run_sql_write(_write)
            return {
                "ok": True,
                "last_read_dynamic_at": self._format_timestamp(state.last_read_dynamic_at),
                "last_read_comment_at": self._format_timestamp(state.last_read_comment_at),
            }
        except Exception as e:
            self.logger.error(f"Failed to mark dynamic read for user {user_id}: {e}")
            db.rollback()
            return {"ok": False}
        finally:
            db.close()

    # ── 待回复队列 ───────────────────────────────────────────

    def list_pending_dynamic_posts_for_reply(self, *, limit: int = 20) -> list[dict[str, Any]]:
        page_size = min(max(int(limit or 20), 1), 200)
        db = self._get_session()
        try:
            rows = (
                db.query(DynamicPost)
                .filter(DynamicPost.author_type == "user")
                .filter(DynamicPost.status == "published")
                .filter(DynamicPost.reply_status == "pending")
                .filter(
                    or_(
                        DynamicPost.visibility == "global",
                        and_(DynamicPost.visibility == "private", DynamicPost.owner_user_id.is_not(None)),
                    )
                )
                .order_by(DynamicPost.created_at.asc(), DynamicPost.id.asc())
                .limit(page_size)
                .all()
            )
            user_names = self._load_user_names(db, {row.author_id for row in rows})
            items = []
            for row in rows:
                item = self._serialize_dynamic_post(row, user_names, 0)
                uid = row.owner_user_id or row.author_id
                item["username"] = user_names.get(row.author_id, "")
                item["user_description"] = self._get_user_description(db, uid) or ""
                item["preferences"] = self._get_user_preferences(db, uid)
                item["thread_comments"] = self._list_thread_comments(db, row.id, uid)
                items.append(item)
            return items
        finally:
            db.close()

    def list_pending_dynamic_comments_for_reply(
        self, *, character_id: str = "luotianyi", limit: int = 20
    ) -> list[dict[str, Any]]:
        page_size = min(max(int(limit or 20), 1), 200)
        db = self._get_session()
        try:
            rows = (
                db.query(DynamicComment, DynamicPost)
                .join(DynamicPost, DynamicComment.dynamic_id == DynamicPost.id)
                .filter(DynamicComment.author_type == "user")
                .filter(DynamicComment.status == "published")
                .filter(DynamicComment.reply_status == "pending")
                .filter(_visible_comment_thread(character_id))
                .order_by(DynamicComment.created_at.asc(), DynamicComment.id.asc())
                .limit(page_size)
                .all()
            )
            user_ids = {comment.author_id for comment, _ in rows if comment.author_type == "user"}
            user_names = self._load_user_names(db, user_ids)
            items = []
            for comment, dynamic in rows:
                item = self._serialize_dynamic_comment(comment, user_names)
                item["dynamic"] = self._serialize_dynamic_post(dynamic, user_names, 0)
                item["username"] = user_names.get(comment.author_id, "")
                item["user_description"] = self._get_user_description(db, comment.owner_user_id) or ""
                item["preferences"] = self._get_user_preferences(db, comment.owner_user_id)
                item["thread_comments"] = self._list_thread_comments(db, dynamic.id, comment.owner_user_id)
                items.append(item)
            return items
        finally:
            db.close()

    def update_dynamic_post_reply_state(
        self,
        dynamic_id: str,
        *,
        status: str,
        error: str | None = None,
    ) -> bool:
        db = self._get_session()
        try:

            def _write() -> bool:
                row = db.query(DynamicPost).filter(DynamicPost.id == dynamic_id).first()
                if row is None:
                    return False
                row.reply_status = status
                row.reply_error = error
                db.commit()
                return True

            return bool(run_sql_write(_write))
        except Exception as e:
            self.logger.error(f"Failed to update dynamic post reply state for {dynamic_id}: {e}")
            db.rollback()
            return False
        finally:
            db.close()

    def update_dynamic_comment_reply_state(
        self,
        comment_id: str,
        *,
        status: str,
        error: str | None = None,
    ) -> bool:
        db = self._get_session()
        try:

            def _write() -> bool:
                row = db.query(DynamicComment).filter(DynamicComment.id == comment_id).first()
                if row is None:
                    return False
                row.reply_status = status
                row.reply_error = error
                db.commit()
                return True

            return bool(run_sql_write(_write))
        except Exception as e:
            self.logger.error(f"Failed to update dynamic comment reply state for {comment_id}: {e}")
            db.rollback()
            return False
        finally:
            db.close()

    # ── 待记忆队列 ───────────────────────────────────────────

    def list_pending_dynamic_posts_for_memory(self, *, limit: int = 20) -> list[dict[str, Any]]:
        page_size = min(max(int(limit or 20), 1), 200)
        db = self._get_session()
        try:
            rows = (
                db.query(DynamicPost)
                .filter(DynamicPost.author_type == "user")
                .filter(DynamicPost.status == "published")
                .filter(DynamicPost.memory_policy == "candidate")
                .filter(DynamicPost.memory_status == "pending")
                .order_by(DynamicPost.created_at.asc(), DynamicPost.id.asc())
                .limit(page_size)
                .all()
            )
            user_names = self._load_user_names(db, {row.author_id for row in rows})
            items = []
            for row in rows:
                item = self._serialize_dynamic_post(row, user_names, 0)
                item["username"] = user_names.get(row.author_id, "")
                items.append(item)
            return items
        finally:
            db.close()

    def list_pending_dynamic_comments_for_memory(
        self, *, character_id: str = "luotianyi", limit: int = 20
    ) -> list[dict[str, Any]]:
        page_size = min(max(int(limit or 20), 1), 200)
        db = self._get_session()
        try:
            rows = (
                db.query(DynamicComment, DynamicPost)
                .join(DynamicPost, DynamicComment.dynamic_id == DynamicPost.id)
                .filter(DynamicComment.author_type == "user")
                .filter(DynamicComment.status == "published")
                .filter(DynamicPost.author_type != "system", _visible_comment_thread(character_id))
                .filter(DynamicComment.memory_policy == "candidate")
                .filter(DynamicComment.memory_status == "pending")
                .order_by(DynamicComment.created_at.asc(), DynamicComment.id.asc())
                .limit(page_size)
                .all()
            )
            user_names = self._load_user_names(db, {comment.author_id for comment, _ in rows})
            items = []
            for comment, dynamic in rows:
                item = self._serialize_dynamic_comment(comment, user_names)
                item["dynamic"] = self._serialize_dynamic_post(dynamic, user_names, 0)
                item["username"] = user_names.get(comment.author_id, "")
                item["thread_comments"] = self._list_thread_comments(db, dynamic.id, comment.owner_user_id)
                items.append(item)
            return items
        finally:
            db.close()

    def update_dynamic_post_memory_state(
        self,
        dynamic_id: str,
        *,
        status: str,
        error: str | None = None,
    ) -> bool:
        db = self._get_session()
        try:

            def _write() -> bool:
                row = db.query(DynamicPost).filter(DynamicPost.id == dynamic_id).first()
                if row is None:
                    return False
                row.memory_status = status
                row.memory_error = error
                db.commit()
                return True

            return bool(run_sql_write(_write))
        except Exception as e:
            self.logger.error(f"Failed to update dynamic post memory state for {dynamic_id}: {e}")
            db.rollback()
            return False
        finally:
            db.close()

    def update_dynamic_comment_memory_state(
        self,
        comment_id: str,
        *,
        status: str,
        error: str | None = None,
    ) -> bool:
        db = self._get_session()
        try:

            def _write() -> bool:
                row = db.query(DynamicComment).filter(DynamicComment.id == comment_id).first()
                if row is None:
                    return False
                row.memory_status = status
                row.memory_error = error
                db.commit()
                return True

            return bool(run_sql_write(_write))
        except Exception as e:
            self.logger.error(f"Failed to update dynamic comment memory state for {comment_id}: {e}")
            db.rollback()
            return False
        finally:
            db.close()

    # ── 管理接口 ─────────────────────────────────────────────

    def admin_list_dynamics(
        self,
        *,
        limit: int = 100,
        cursor: str | None = None,
        owner_user_id: str | None = None,
        author_type: str | None = None,
        source_type: str | None = None,
        status: str | None = None,
        created_after: datetime | None = None,
        created_before: datetime | None = None,
    ) -> dict[str, Any]:
        page_size = min(max(int(limit or 100), 1), 500)
        db = self._get_session()
        try:
            query = db.query(DynamicPost)
            if owner_user_id:
                query = query.filter(DynamicPost.owner_user_id == owner_user_id)
            if author_type:
                query = query.filter(DynamicPost.author_type == author_type)
            if source_type:
                query = query.filter(DynamicPost.source_type == source_type)
            if status:
                query = query.filter(DynamicPost.status == status)
            if created_after:
                query = query.filter(DynamicPost.created_at >= created_after)
            if created_before:
                query = query.filter(DynamicPost.created_at <= created_before)
            decoded_cursor = self._decode_page_cursor(cursor)
            if decoded_cursor is not None:
                cursor_time, cursor_id = decoded_cursor
                query = query.filter(
                    or_(
                        DynamicPost.created_at < cursor_time,
                        and_(DynamicPost.created_at == cursor_time, DynamicPost.id < cursor_id),
                    )
                )
            rows = query.order_by(DynamicPost.created_at.desc(), DynamicPost.id.desc()).limit(page_size + 1).all()
            has_more = len(rows) > page_size
            page_rows = rows[:page_size]
            user_names = self._load_user_names(db, {row.author_id for row in page_rows if row.author_type == "user"})
            dynamic_ids = [row.id for row in page_rows]
            comment_counts: dict[str, int] = {}
            if dynamic_ids:
                counts = (
                    db.query(DynamicComment.dynamic_id, func.count(DynamicComment.id))
                    .filter(DynamicComment.dynamic_id.in_(dynamic_ids))
                    .filter(DynamicComment.status == "published")
                    .group_by(DynamicComment.dynamic_id)
                    .all()
                )
                comment_counts = {dynamic_id: count for dynamic_id, count in counts}
            items = [self._serialize_dynamic_post(row, user_names, comment_counts.get(row.id, 0)) for row in page_rows]
            next_cursor = items[-1]["cursor"] if has_more and items else None
            return {"items": items, "has_more": has_more, "next_cursor": next_cursor}
        finally:
            db.close()

    def admin_list_dynamic_comments(
        self,
        dynamic_id: str,
        *,
        limit: int = 200,
        owner_user_id: str | None = None,
        created_after: datetime | None = None,
        created_before: datetime | None = None,
    ) -> dict[str, Any]:
        page_size = min(max(int(limit or 200), 1), 500)
        db = self._get_session()
        try:
            query = db.query(DynamicComment).filter(DynamicComment.dynamic_id == dynamic_id)
            if owner_user_id:
                query = query.filter(DynamicComment.owner_user_id == owner_user_id)
            if created_after:
                query = query.filter(DynamicComment.created_at >= created_after)
            if created_before:
                query = query.filter(DynamicComment.created_at <= created_before)
            rows = query.order_by(DynamicComment.created_at.asc(), DynamicComment.id.asc()).limit(page_size).all()
            user_names = self._load_user_names(db, {row.author_id for row in rows if row.author_type == "user"})
            items = [self._serialize_dynamic_comment(row, user_names) for row in rows]
            return {"items": items}
        finally:
            db.close()
