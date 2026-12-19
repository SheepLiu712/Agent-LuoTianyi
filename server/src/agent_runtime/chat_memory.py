"""从运行配置装配统一记忆及独立索引。"""

import json
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

from sqlalchemy import URL, create_engine
from sqlalchemy.pool import NullPool

from src.agent.memory import Memory, MemorySearchConfig
from src.agent.memory._profile import UserProfileUpdater
from src.infrastructure.config.public_aliases import load_public_aliases
from src.infrastructure.persistence.memory.chroma_index import ChromaMemoryIndex, IndexConfig, initialize_index
from src.infrastructure.persistence.memory.errors import IndexConfigurationConflict
from src.infrastructure.persistence.memory.schema import initialize_schema
from src.infrastructure.persistence.memory.store import MemoryStore
from src.infrastructure.persistence.song_knowledge import SongRows, open_song_database, song_database_path
from src.utils.server_paths import resolve_server_path
from src.utils.startup_timing import startup_phase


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
    song_database = config.get("song_database")
    song_database_path(song_database)
    return Memory(
        store=open_chat_memory_store(config, embeddings, create=True, song_database=song_database, database=database),
        public_aliases=aliases,
        character_ids=character_ids,
        search_config=search_config,
        reranker=reranker,
        dynamic_permissions=database.dynamic_store,
        **profile_args,
    )


def open_chat_memory_store(config, embeddings, *, song_database=None, create=False, database=None):
    """业务库没有历史时才允许初始化空目录。"""
    index_config = IndexConfig(embedding_model=embeddings.model, **config["index"])
    directory = resolve_server_path(config["index_directory"])
    canonical = directory / "memory.sqlite"
    if directory.exists() and not directory.is_dir():
        raise IndexConfigurationConflict("新版记忆索引路径必须是目录")
    receipt, verified = directory / "migration.json", directory / "migration.verified"
    if receipt.exists() or verified.exists():
        if not receipt.is_file() or not verified.is_file():
            raise IndexConfigurationConflict("记忆迁移未完成，请离线执行迁移核验")
        plan_hash = json.loads(receipt.read_text(encoding="utf-8"))["plan_hash"]
        if not plan_hash or verified.read_text(encoding="utf-8") != plan_hash:
            raise IndexConfigurationConflict("记忆迁移核验结果与计划不符")
    empty = not directory.exists() or not any(directory.iterdir())
    if empty and create:
        if database is not None and database.has_memory_source_data():
            raise IndexConfigurationConflict(
                f"业务库已有历史数据，记忆目录为空或不存在：{directory}。"
                "请检查 agent_runtime.chat_memory.index_directory，或运行 scripts/migrate_memory_v1.py 迁移。"
            )
        vector_index = initialize_index(directory, index_config)
    else:
        with startup_phase("memory.vector.open"):
            vector_index = _open_existing_index(directory, canonical, index_config)

    engine = create_engine(URL.create("sqlite", database=str(canonical)), poolclass=NullPool)
    if empty:
        initialize_schema(engine)
    songs = SongRows(open_song_database(song_database)) if song_database is not None else None

    def load_store():
        return MemoryStore(engine=engine, embeddings=embeddings, vector_index=vector_index, songs=songs)

    if not create or empty:
        return load_store()
    # 已有向量图的磁盘预热与 SQLite 关键词索引构建相互独立。
    with ThreadPoolExecutor(max_workers=1, thread_name_prefix="memory-prewarm") as pool:
        ready = pool.submit(_warm_vector_index, directory, vector_index)
        with startup_phase("memory.sql.read_ahead"):
            _read_sequentially(canonical)
        with startup_phase("memory.store"):
            store = load_store()
        ready.result()
    return store


def _read_sequentially(path: Path) -> None:
    """顺序读入系统页缓存，固定缓冲区，避免把整个文件复制到 Python 内存。"""
    block = bytearray(1024 * 1024)
    with path.open("rb", buffering=0) as stream:
        while stream.readinto(block):
            pass


def _warm_vector_index(directory: Path, vector_index: ChromaMemoryIndex) -> None:
    # Chroma 首次 count 会长时间占用解释器。先在可释放解释器锁的文件读取阶段预热。
    with startup_phase("memory.vector.read_ahead"):
        chroma = directory / "chroma"
        _read_sequentially(chroma / "chroma.sqlite3")
        for segment in chroma.iterdir():
            if segment.is_symlink() or not segment.is_dir():
                continue
            for path in segment.iterdir():
                if path.suffix in {".bin", ".pickle"} and not path.is_symlink() and path.is_file():
                    _read_sequentially(path)
    with startup_phase("memory.vector.prewarm"):
        vector_index.prewarm()


def _open_existing_index(directory, canonical, index_config):
    if not canonical.is_file() or not (directory / "index.json").is_file():
        raise IndexConfigurationConflict("新版记忆正本或索引清单缺失，请核对目录并离线迁移或重建")
    if not (directory / "chroma" / "chroma.sqlite3").is_file():
        raise IndexConfigurationConflict("新版记忆向量索引缺失，请离线重建")
    return ChromaMemoryIndex(directory, index_config)
