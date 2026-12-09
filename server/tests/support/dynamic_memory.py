"""为离线运行时验收创建一条已发布、尚未建立记忆索引的动态。"""

from pathlib import Path

from sqlalchemy import URL, create_engine
from sqlalchemy.orm import Session
from src.infrastructure.persistence.database.sql_database import DynamicComment, DynamicPost, User

PENDING_POST_ID = "offline-published-dynamic"
UNAVAILABLE_REPLY_ID = "offline-pending-reply-on-deleted-post"


def seed_pending_dynamic(database_file: Path, *, include_unavailable_reply: bool = False) -> None:
    database_file.parent.mkdir(parents=True, exist_ok=True)
    engine = create_engine(URL.create("sqlite", database=str(database_file)))
    try:
        DynamicPost.__table__.create(engine, checkfirst=True)
        if include_unavailable_reply:
            User.__table__.create(engine, checkfirst=True)
            DynamicComment.__table__.create(engine, checkfirst=True)
        with Session(engine) as db:
            if db.get(DynamicPost, PENDING_POST_ID) is None:
                db.add(
                    DynamicPost(
                        id=PENDING_POST_ID,
                        author_type="agent",
                        author_id="luotianyi",
                        visibility="global",
                        content="离线启动前已经发布的动态。",
                        reply_status="not_applicable",
                        memory_status="pending",
                        status="published",
                    )
                )
            if include_unavailable_reply and db.get(DynamicComment, UNAVAILABLE_REPLY_ID) is None:
                seed_unavailable_reply(db)
            db.commit()
    finally:
        engine.dispose()


def seed_unavailable_reply(db: Session) -> None:
    owner = User(uuid="offline-reply-owner", username="offline_reply_owner", password="unusable")
    deleted = DynamicPost(
        id="offline-deleted-post",
        author_type="agent",
        author_id="luotianyi",
        visibility="global",
        content="启动前已删除",
        reply_status="not_applicable",
        memory_status="disabled",
        status="deleted",
    )
    db.add(
        DynamicComment(
            id=UNAVAILABLE_REPLY_ID,
            dynamic_post=deleted,
            author_type="agent",
            author_id="luotianyi",
            owner_user=owner,
            content="应跳过的历史回复",
            reply_status="not_applicable",
            memory_status="pending",
            status="published",
        )
    )
