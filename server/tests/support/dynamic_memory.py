"""为离线运行时验收创建一条已发布、尚未建立记忆索引的动态。"""

from pathlib import Path

from sqlalchemy import URL, create_engine
from sqlalchemy.orm import Session
from src.infrastructure.persistence.database.sql_database import DynamicPost

PENDING_POST_ID = "offline-published-dynamic"


def seed_pending_dynamic(database_file: Path) -> None:
    database_file.parent.mkdir(parents=True, exist_ok=True)
    engine = create_engine(URL.create("sqlite", database=str(database_file)))
    try:
        DynamicPost.__table__.create(engine, checkfirst=True)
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
                db.commit()
    finally:
        engine.dispose()
