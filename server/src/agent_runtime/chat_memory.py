"""从开发运行配置装配正式轮次记忆及独立索引。"""

from sqlalchemy import URL, create_engine
from sqlalchemy.pool import NullPool

from src.agent.memory import Memory, MemorySearchConfig
from src.agent.memory._profile import UserProfileUpdater
from src.infrastructure.config.public_aliases import load_public_aliases
from src.infrastructure.persistence.memory.chroma_index import IndexConfig, initialize_index
from src.infrastructure.persistence.memory.schema import initialize_schema
from src.infrastructure.persistence.memory.store import MemoryStore
from src.infrastructure.persistence.song_knowledge import SongRows, open_song_database
from src.utils.server_paths import resolve_server_path


def _reply_counter(config):
    if "reply_tokenizer_file" in config:
        from tokenizers import Tokenizer

        tokenizer = Tokenizer.from_file(str(resolve_server_path(config["reply_tokenizer_file"])))
        tokenizer.no_truncation()
        tokenizer.no_padding()
        return lambda text: len(tokenizer.encode(text, add_special_tokens=False).ids)
    return len


def build_chat_memory(config, *, llm_service, database, character_ids, profile_config=None, count_tokens=None):
    updaters = {
        character_id: UserProfileUpdater(
            llm_service.register_llm_module(
                f"skill.cognitive_maintenance.profile.{character_id}", profile_config["llm_module"]
            )
        )
        for character_id in character_ids
        if profile_config is not None
    }
    profile_args = {
        "profile_store": getattr(database, "user_store", None),
        "profile_updaters": updaters,
    }
    if config is None:
        return Memory(character_ids=character_ids, **profile_args)
    return _build_indexed_memory(config, llm_service, database, character_ids, profile_args, count_tokens)


def _build_indexed_memory(config, llm_service, database, character_ids, profile_args, count_tokens):
    """配置存在时完整装配，任何依赖或索引配置错误直接传播。"""
    if not isinstance(config, dict):
        raise TypeError("agent_runtime.chat_memory 必须是对象")
    aliases = load_public_aliases(config.get("public_aliases_file"))
    if database.chat_rounds is None:
        raise RuntimeError("正式轮次记忆需要聊天轮次存储")
    if database.dynamic_store is None:
        raise RuntimeError("动态记忆需要正式动态权限读取")
    search_config = MemorySearchConfig(count_tokens=count_tokens or _reply_counter(config), **config["search"])
    max_candidates = config["max_candidates"]
    if type(max_candidates) is not int or not 0 < max_candidates <= search_config.max_candidates_limit:
        raise ValueError("chat_memory.max_candidates 超出检索容量")
    embeddings = llm_service.register_embedding_module("chat_memory", config)
    reranker = llm_service.register_rerank_module("chat_memory", config)
    index_config = IndexConfig(embedding_model=embeddings.model, **config["index"])
    directory = resolve_server_path(config["index_directory"])
    directory.mkdir(parents=True, exist_ok=True)
    # 旧记忆表在聊天业务库中仍供其他技能使用，第一版索引和正本同目录独立持久化。
    engine = create_engine(URL.create("sqlite", database=str(directory / "memory.sqlite")), poolclass=NullPool)
    initialize_schema(engine)
    vector_index = initialize_index(directory, index_config)
    songs = SongRows(open_song_database(config.get("song_database")))
    return Memory(
        store=MemoryStore(engine=engine, embeddings=embeddings, vector_index=vector_index, songs=songs),
        public_aliases=aliases,
        character_ids=character_ids,
        search_config=search_config,
        reranker=reranker,
        dynamic_permissions=database.dynamic_store,
        **profile_args,
    )
