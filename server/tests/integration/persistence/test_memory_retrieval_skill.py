"""授权范围内的排序去重与当前歌曲资源查询。"""

import asyncio
import json
import logging
from concurrent.futures import ThreadPoolExecutor
from types import SimpleNamespace

import pytest
from support.skill_support import invocation

from src.agent.memory.contracts import MemoryAccess
from src.agent.memory.contracts import MemoryQuery as StructuredMemoryQuery
from src.agent.skills.expression.singing import SingingSkill
from src.agent.skills.memory_retrieval import MemoryQuery, MemoryRetrievalSkill
from src.infrastructure.persistence.database.vector_store import ChromaVectorStore
from tests.integration.agent.test_contextual_song_selection import write_song
from tests.integration.persistence import test_memory_write_skill as memory_write_tests
from tests.integration.persistence.test_memory_v1_write import (  # noqa: F401
    NOW,
    citywalk_input,
    song_input,
    songs_backend,
    walk_material,
)
from tests.integration.persistence.test_memory_write_skill import fact

setup = memory_write_tests.setup


def skill(setup, tmp_path):
    singing = SingingSkill({"characters": {"luotianyi": {"resource_path": str(tmp_path / "songs")}}})
    return (
        MemoryRetrievalSkill(
            {},
            memories={"luotianyi": setup.reader(), "miku": setup.reader("miku")},
        ),
        singing,
    )


async def test_current_character_is_not_crowded_out_and_multiple_queries_deduplicate(setup, tmp_path):
    async def search(user_id, query, k=5, **kwargs):
        values = list(setup.vectors.documents.items())
        if "ids" in kwargs:
            values = [(key, doc) for key, doc in values if key in kwargs["ids"]]
        else:
            values = [(key, doc) for key, doc in values if doc.get_metadata()["user_id"] == user_id]
        return [(doc, 0.99) for key, doc in values[:k]]

    setup.vectors.search = search
    for index in range(3):
        await setup.skill.commit_fact(invocation(), fact=fact(str(index), content=f"天依事实{index}"))
    own = await setup.skill.commit_fact(invocation("miku"), fact=fact("miku-1", content="miku事实"))
    retrieval, _ = skill(setup, tmp_path)
    result = await retrieval.search(invocation("miku"), query=MemoryQuery(("事实", "另一个线索"), limit=2))
    assert [hit.memory_record_id for hit in result.hits] == list(own.memory_ids)
    assert result.hits[0].source == "canonical_vector"
    with pytest.raises(ValueError, match="作用域"):
        MemoryQuery(("事实",), scopes=frozenset(("其他用户",)))


async def test_empty_memory_and_backend_failure_are_distinct(setup, tmp_path):
    retrieval, _ = skill(setup, tmp_path)
    assert (await retrieval.search(invocation(), query=MemoryQuery(("没有事实",)))).hits == ()

    async def unavailable(*args, **kwargs):
        raise RuntimeError("记忆后端不可用")

    setup.vectors.search = unavailable
    with pytest.raises(RuntimeError, match="记忆后端不可用"):
        await retrieval.search(invocation(), query=MemoryQuery(("事实",)))
    with pytest.raises(RuntimeError):
        await retrieval.search(invocation(user_id=None), query=MemoryQuery(("用户事实",)))


async def test_song_catalog_and_segments_reflect_actual_resources_without_submitting_tasks(setup, tmp_path):
    name, alias = "歌甲", "歌甲别名"
    config = write_song(tmp_path / "songs", name, [], description="介绍")
    data = json.loads(config.read_text(encoding="utf-8"))
    data["aliases"] = [alias]
    data["segments"][0]["lyrics"] = [{"duration": 1, "content": "正确歌词"}]
    config.write_text(json.dumps(data, ensure_ascii=False), encoding="utf-8")
    _, singing = skill(setup, tmp_path)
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


async def test_real_vector_search_reuses_embedding_and_reports_retrieval_details(setup, tmp_path, monkeypatch):
    from datetime import datetime, timezone
    from uuid import uuid4

    from src.infrastructure.models.embedding.siliconflow import SiliconFlowEmbeddings
    from src.infrastructure.observability.call_reply_timing import CallReplyTiming, reply_timing_scope

    calls = []

    async def embed(self, texts):
        calls.extend(texts)
        return [[1.0, 0.0, 0.0] for text in texts]

    monkeypatch.setattr(SiliconFlowEmbeddings, "aembed_documents", embed)
    own = await setup.skill.commit_fact(invocation(), fact=fact("own", content="用户喜欢音乐"))
    await setup.skill.commit_fact(invocation("miku"), fact=fact("other", content="其他角色的记忆"))
    store = ChromaVectorStore({"vector_store_path": str(tmp_path / "vectors"), "embedding_model": {"api_key": "test"}})
    store.collection.add(
        ids=list(setup.vectors.documents),
        documents=[d.get_content() for d in setup.vectors.documents.values()],
        metadatas=[d.get_metadata() for d in setup.vectors.documents.values()],
    )
    reader = setup.reader()
    reader.vector_store = store
    rows = []
    timing = CallReplyTiming(
        call_id=uuid4(),
        request_id="retrieval-test",
        turn_seq=1,
        recognized_at=0,
        speech_ended_at=None,
        sink=lambda **row: rows.append(row),
        wall_clock=lambda: datetime.now(timezone.utc),
    )
    calls.clear()
    try:
        with reply_timing_scope(timing):
            result = await reader.search_memory_context_for_topic("u", ["音乐"], similarity_threshold=0)
        assert len(calls) == 1
        assert {h.memory_record_id for h in result.hits} == set(own.memory_ids)
        details = {r["phase"]: r for r in rows if r["phase"].startswith("retrieval.")}
        assert details["retrieval.embedding"]["metadata"]["operation_count"] == 1
        assert details["retrieval.vector_search"]["metadata"]["operation_count"] == 2
        assert details["retrieval.queue"]["metadata"]["operation_count"] == 3
        assert set(details) == {
            "retrieval." + p
            for p in ("authorization", "queue", "embedding", "vector_search", "hydration", "materialization")
        }

        async def unavailable(*args, **kwargs):
            raise RuntimeError("向量化失败")

        monkeypatch.setattr(store._embedding_function, "aembed_documents", unavailable)
        rows.clear()
        with reply_timing_scope(timing), pytest.raises(RuntimeError, match="向量化失败"):
            await reader.search_memory_context_for_topic("u", ["音乐"])
        failed = next(r for r in rows if r["phase"] == "retrieval.embedding")
        assert failed["status"] == "error"
        assert not any(r["phase"] == "retrieval.vector_search" for r in rows)
    finally:
        store.close()


async def test_public_song_knowledge_is_available_without_a_singing_resource(songs_backend, tmp_path):
    memory, _, _, _ = songs_backend
    access = MemoryAccess("luotianyi", None)
    await memory.write(access, song_input())
    retrieval = MemoryRetrievalSkill({}, memories={}, memory=memory)
    singing = SingingSkill({"characters": {"luotianyi": {"resource_path": str(tmp_path / "empty-catalog")}}})
    trusted = invocation(user_id=None)
    found = await retrieval.search_memory(
        trusted,
        query=StructuredMemoryQuery("枫叶飘过春风", NOW, "UTC", ("public",), kinds=("song",)),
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
    retrieval = MemoryRetrievalSkill({}, memories={}, memory=memory)
    found = await retrieval.search_memory(
        invocation(user_id=None),
        query=StructuredMemoryQuery("", NOW, "Asia/Shanghai", ("character",), object_ref=saved.object_ref),
        max_candidates=None,
        association="complete_object",
    )
    assert [material.text for item in found.items for material in item.materials] == [observation.text]
