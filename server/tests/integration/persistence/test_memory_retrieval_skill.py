"""授权范围内的排序去重与当前歌曲资源查询。"""

import asyncio
import json
import logging
from concurrent.futures import ThreadPoolExecutor
from types import SimpleNamespace

import pytest
from support.skill_support import invocation

from src.agent.memory.contracts import MemoryAccess, MemoryQuery
from src.agent.skills.expression.singing import SingingSkill
from src.agent.skills.memory_retrieval import MemoryRetrievalSkill
from src.infrastructure.persistence.database.vector_store import ChromaVectorStore
from tests.integration.agent.test_contextual_song_selection import write_song
from tests.integration.persistence.test_memory_v1_write import (  # noqa: F401
    NOW,
    citywalk_input,
    song_input,
    songs_backend,
    walk_material,
)


async def test_song_catalog_and_segments_reflect_actual_resources_without_submitting_tasks(tmp_path):
    name, alias = "歌甲", "歌甲别名"
    config = write_song(tmp_path / "songs", name, [], description="介绍")
    data = json.loads(config.read_text(encoding="utf-8"))
    data["aliases"] = [alias]
    data["segments"][0]["lyrics"] = [{"duration": 1, "content": "正确歌词"}]
    config.write_text(json.dumps(data, ensure_ascii=False), encoding="utf-8")
    singing = SingingSkill({"characters": {"luotianyi": {"resource_path": str(tmp_path / "songs")}}})
    manager = singing._singing._get_manager("luotianyi")
    (candidate,) = singing.catalog(invocation())
    prepared = await singing.prepare_segment(invocation(), candidate.song_id, ())
    assert (prepared.song_id, prepared.segment_id) == (name, "副歌")
    assert singing.matching_song_ids(invocation(), alias) == (name,)
    assert singing.song_information(invocation(), song_id=alias, segment_id="副歌")[2] == "正确歌词"
    assert singing.song_information(invocation(), song_id="歌甲", segment_id="缺失唱段") is None
    assert singing.song_information(invocation(), song_id="完全不同的歌") is None
    assert manager.wishlist.get_all() == {}
    tasks = singing.learning_tasks()
    assert tasks.request(invocation(), song_id="想学的歌")
    assert not tasks.request(invocation(), song_id="想学的歌")
    assert len(manager.wishlist.get_all()) == 1
    config.with_suffix(".mp3").unlink()
    assert singing.catalog(invocation()) == ()
    assert singing.song_information(invocation(), song_id="歌甲")[1] == ()


async def test_production_vector_adapter_does_not_turn_backend_failure_into_empty_memory():
    store = object.__new__(ChromaVectorStore)
    store._closed = False
    store.logger = logging.getLogger(__name__)

    async def embed(texts):
        return [[1.0] for text in texts]

    store._embedding_function = SimpleNamespace(aembed_documents=embed)
    store._embedding_slots = asyncio.Semaphore(1)
    with ThreadPoolExecutor(max_workers=1) as executor:
        store._executor = executor
        store.collection = SimpleNamespace(query=lambda **kwargs: {"ids": []})
        assert await store.search("u", "空库") == []

        def fail(**kwargs):
            raise RuntimeError("向量服务不可用")

        store.collection = SimpleNamespace(query=fail)
        with pytest.raises(RuntimeError, match="向量服务不可用"):
            await store.search("u", "查询")


async def test_public_song_knowledge_is_available_without_a_singing_resource(songs_backend, tmp_path):
    memory, _, _, _ = songs_backend
    access = MemoryAccess("luotianyi", None)
    await memory.write(access, song_input())
    retrieval = MemoryRetrievalSkill(memory=memory)
    singing = SingingSkill({"characters": {"luotianyi": {"resource_path": str(tmp_path / "empty-catalog")}}})
    trusted = invocation(user_id=None)
    found = await retrieval.search_memory(
        trusted,
        query=MemoryQuery("枫叶飘过春风", NOW, "UTC", ("public",), kinds=("song",)),
        max_candidates=1,
        association="context",
    )
    assert [item.content_kind for item in found.items] == ["lyrics", "song_identity", "introduction"]
    assert found.items[0].materials[0].text == "枫叶飘过春风"
    assert singing.catalog(trusted) == ()
    assert singing.song_information(trusted, song_id="纸飞机") is None
    assert singing.song_information(trusted, song_id="完全未知的歌") is None


async def test_complete_citywalk_through_skill_with_no_candidate_limit(songs_backend):
    memory, _, _, _ = songs_backend
    observation = walk_material("book", "书店\n买了绘本")
    saved = await memory.write(MemoryAccess("luotianyi", None), citywalk_input("walk", "report", observation))
    retrieval = MemoryRetrievalSkill(memory=memory)
    found = await retrieval.search_memory(
        invocation(user_id=None),
        query=MemoryQuery("", NOW, "Asia/Shanghai", ("character",), object_ref=saved.object_ref),
        max_candidates=None,
        association="complete_object",
    )
    assert [material.text for item in found.items for material in item.materials] == [observation.text]
