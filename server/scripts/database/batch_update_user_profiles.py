import argparse
import asyncio
import os
import sys
from pathlib import Path

SERVER_ROOT = Path(__file__).resolve().parents[2]
if str(SERVER_ROOT) not in sys.path:
    sys.path.append(str(SERVER_ROOT))

# 直接执行脚本时，先将服务端目录加入模块搜索路径。
from src.agent.memory import Memory  # noqa: E402
from src.agent.memory._profile import UserProfileUpdater  # noqa: E402
from src.agent.memory.contracts import MemoryAccess, ProfileHistory  # noqa: E402
from src.agent_runtime.character_registry import CharacterRegistry  # noqa: E402
from src.domain.model_call import ModelCall  # noqa: E402
from src.infrastructure.models.service import LLMService  # noqa: E402
from src.infrastructure.persistence.database.redis_buffer import RedisBuffer  # noqa: E402
from src.infrastructure.persistence.database.services.user_store import UserStore  # noqa: E402
from src.infrastructure.persistence.database.sql_database import Conversation, User, init_sql_db  # noqa: E402
from src.utils.helpers import load_config  # noqa: E402


def _chunk_items(items, chunk_size: int):
    for index in range(0, len(items), chunk_size):
        yield items[index : index + chunk_size]


def _format_conversation(conversation: Conversation) -> str:
    timestamp = conversation.timestamp.strftime("%Y-%m-%d %H:%M:%S") if conversation.timestamp else "N/A"
    source = conversation.source or "unknown"
    conv_type = conversation.type or "unknown"
    content = conversation.content or ""
    return f"[{timestamp}] {source}/{conv_type}: {content}"


def _build_history(conversations: list[Conversation], batch_index: int, batch_count: int) -> ProfileHistory:
    return ProfileHistory(
        summary=f"第 {batch_index}/{batch_count} 组用户对话，共 {len(conversations)} 条。",
        recent_conversation=tuple(_format_conversation(conversation) for conversation in conversations),
    )


async def _update_one_user(
    sessions,
    memory: Memory,
    access: MemoryAccess,
    username: str,
    batch_size: int,
) -> bool:
    with sessions() as session:
        conversations = (
            session.query(Conversation)
            .filter(Conversation.user_id == access.user_id)
            .order_by(Conversation.timestamp.asc(), Conversation.uuid.asc())
            .all()
        )

    if not conversations:
        print(f"[{username}] no conversations, skip")
        return False

    batch_count = (len(conversations) + batch_size - 1) // batch_size
    call = ModelCall.task(access.user_id)
    current_profile = await memory.get_user_profile(access)
    updated = False

    print(f"[{username}] conversations={len(conversations)}, batches={batch_count}")
    for batch_index, batch in enumerate(_chunk_items(conversations, batch_size), start=1):
        history = _build_history(batch, batch_index, batch_count)
        proposal = await memory.propose_user_profile(access, history, current_profile, call=call)
        if proposal is None:
            print(f"[{username}] batch {batch_index}/{batch_count}: no update")
            continue

        committed = await memory.commit_user_profile(access, proposal)
        current_profile = committed.profile
        updated = updated or committed.status == "updated"
        print(f"[{username}] batch {batch_index}/{batch_count}: {committed.status}")

    print(f"[{username}] final description length={len(current_profile.description)}")
    return updated


async def main(argv: list[str] | None = None) -> None:
    parser = argparse.ArgumentParser(description="Batch update user descriptions from conversation history.")
    parser.add_argument("--batch-size", type=int, default=200, help="Number of conversations per update batch.")
    parser.add_argument("--username", type=str, default=None, help="Only update a single username.")
    args = parser.parse_args(argv)

    config = load_config("config/config.json", default_config={})
    database = config.get("database", {})
    sessions = init_sql_db(database.get("sql_db_folder", "data/database"), database.get("sql_db_file", "luotianyi.db"))
    runtime = config.get("agent_runtime", {})
    character_id = CharacterRegistry(runtime.get("character_registry", {})).default_character_id
    profile_config = runtime.get("skills", {}).get("cognitive_maintenance", {}).get("user_profile", {})
    llm_service = LLMService(config.get("llm_service", {}))
    llm_module = llm_service.register_llm_module("batch_user_profile_update", profile_config.get("llm_module", {}))
    memory = Memory(
        character_ids=frozenset({character_id}),
        profile_store=UserStore(database.get("user_store", {}), sessions, RedisBuffer()),
        profile_updaters={character_id: UserProfileUpdater(llm_module)},
    )

    with sessions() as session:
        query = session.query(User.uuid, User.username).order_by(User.username.asc())
        if args.username:
            query = query.filter(User.username == args.username)
        users = query.all()
    print(f"Found {len(users)} users to process.")

    for index, (user_id, username) in enumerate(users, start=1):
        print(f"\n[{index}/{len(users)}] processing {username}")
        try:
            await _update_one_user(
                sessions, memory, MemoryAccess(character_id, user_id), username, max(1, args.batch_size)
            )
        except Exception as exc:
            print(f"[{username}] failed: {exc}")


if __name__ == "__main__":
    os.chdir(SERVER_ROOT)
    asyncio.run(main())
