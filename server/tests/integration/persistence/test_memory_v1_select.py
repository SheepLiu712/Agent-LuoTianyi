"""从真实 SQLite 正本检查回复前的独立权限复核、整理与预算。"""

import asyncio
import json
from dataclasses import asdict, replace
from datetime import timedelta
from unittest.mock import AsyncMock

import httpx
import pytest
from sqlalchemy import delete, event, update

from src.agent.memory import Memory, MemorySearchConfig, serialize_candidates
from src.agent.memory.contracts import (
    ExcludedMemory,
    MemoryAccess,
    MemoryBudget,
    MemoryCandidates,
    MemoryNodeRef,
    MemorySelectionContext,
    MemorySourceRef,
)
from src.infrastructure.models.rerank import BailianRerankInterface, RerankHit, RerankModule
from src.infrastructure.observability import ObservabilityService, get_observability_service, set_observability_service
from src.infrastructure.persistence.database.sql_database import DynamicComment, DynamicPost
from src.infrastructure.persistence.memory.schema import acceptances, chunks, contents, objects
from tests.integration.agent.test_dynamic_operations import db_manager  # noqa: F401
from tests.integration.persistence.test_memory_v1_search import (
    fact,
    indexed_comment,
    indexed_dynamic_thread,
    query,
    texts,
)
from tests.integration.persistence.test_memory_v1_write import (
    ACCESS,
    NOW,
    citywalk_input,
    dynamic_input,
    round_input,
    song_input,
    songs_backend,  # noqa: F401
    walk_material,
)  # noqa: F401
from tests.integration.persistence.test_memory_v1_write import setup as database  # noqa: F401

CONTEXT = MemorySelectionContext("准备回复答辩安排", (), (), "")
BUDGET = MemoryBudget(10, 20_000)


@pytest.fixture
def backend(database):  # noqa: F811
    original, engine, _ = database
    interface = AsyncMock()

    async def rank(_query, documents):
        return tuple(RerankHit(index, 1.0 / (index + 1)) for index in range(len(documents)))

    interface.rerank.side_effect = rank

    def configure(*, dynamic_permissions=None, provider=interface, **limits):
        return Memory(
            store=original._store,
            character_ids=frozenset({"luotianyi", "other"}),
            search_config=MemorySearchConfig(count_tokens=len, **limits),
            reranker=RerankModule("Memory", provider),
            dynamic_permissions=dynamic_permissions,
        )

    return configure, engine, interface.rerank


@pytest.mark.asyncio
async def test_select_merges_batches_and_uses_sql_order_and_message_sources(backend):
    configure, _, rerank = backend
    memory = configure()
    value = round_input()
    first, second, *rest = value.materials
    second = replace(second, occurred_at=NOW + timedelta(seconds=1))
    await memory.write(ACCESS, replace(value, materials=(first, second, *rest)))
    other = await memory.write(ACCESS, fact("slides", "答辩幻灯片共五页"))
    full = await memory.search(ACCESS, query(), max_candidates=5)
    rerank.assert_not_awaited()
    by_kind = {item.content_kind: item for item in full.items}
    user, character, statement = (by_kind[kind] for kind in ("user_turn", "character_turn", "statement"))
    context = MemorySelectionContext("准备回复", (first,), (first.source_ref,), "用户正在准备毕业答辩")
    result = await memory.select(
        ACCESS, (MemoryCandidates((character,)), MemoryCandidates((user, character, statement))), context, BUDGET
    )
    assert texts(result) == [second.text, *[entry.text for entry in rest], "答辩幻灯片共五页"]
    assert result.items[0].materials[0].speaker == second.speaker
    assert result.items[0].materials[0].speaker_id == second.speaker_id
    assert result.items[0].materials[0].occurred_at == second.occurred_at
    assert result.items[1].object.ref == other.object_ref
    assert result.excluded == (ExcludedMemory(character.materials[0].content_ref, "duplicate"),)
    rerank.assert_awaited_once()
    model_query, documents = rerank.call_args.args
    assert json.loads(model_query) == {
        "reply_text": "准备回复",
        "recent_materials": [{"speaker": "user", "text": first.text}],
        "user_profile": "用户正在准备毕业答辩",
    }
    assert [item["text"] for item in json.loads(documents[0])] == [second.text, *[entry.text for entry in rest]]


@pytest.mark.asyncio
async def test_context_already_has_entire_side_or_round(backend):
    configure, _, rerank = backend
    memory = configure()
    value = round_input()
    await memory.write(ACCESS, value)
    batch = await memory.search(ACCESS, query(), max_candidates=1)
    user_only = replace(CONTEXT, present_source_refs=tuple(entry.source_ref for entry in value.materials[:2]))
    result = await memory.select(ACCESS, (batch,), user_only, BUDGET)
    assert texts(result) == [entry.text for entry in value.materials[2:]]
    assert [entry.reason for entry in result.excluded] == ["already_in_context"]
    full = replace(CONTEXT, present_source_refs=tuple(entry.source_ref for entry in value.materials))
    rerank.reset_mock()
    result = await memory.select(ACCESS, (batch,), full, BUDGET)
    assert not result.items and result.token_count == 0
    assert [entry.reason for entry in result.excluded] == ["already_in_context", "already_in_context"]
    rerank.assert_not_awaited()


@pytest.mark.asyncio
@pytest.mark.parametrize("reverse", [False, True])
async def test_duplicate_prefix_merges_before_present_sources_in_either_batch_order(backend, reverse):
    configure, _, rerank = backend
    memory = configure()
    value = round_input()
    await memory.write(ACCESS, value)
    batch = await memory.search(ACCESS, query(), max_candidates=1)
    full = next(item for item in batch.items if item.content_kind == "user_turn")
    prefix = MemoryCandidates((replace(full, materials=full.materials[:1], truncated=True),), True, ("token_limit",))
    batches = (prefix, MemoryCandidates((full,)))
    context = replace(CONTEXT, present_source_refs=(value.materials[0].source_ref,))
    result = await memory.select(ACCESS, batches[::-1] if reverse else batches, context, BUDGET)
    assert texts(result) == [value.materials[1].text]
    assert result.excluded == (ExcludedMemory(full.materials[0].content_ref, "duplicate"),)
    assert result.source_truncated and not result.items[0].source_truncated
    assert [entry["text"] for entry in json.loads(rerank.call_args.args[1][0])] == [value.materials[1].text]


@pytest.mark.asyncio
async def test_merged_rerank_payload_is_bounded_before_calling_model(backend):
    configure, _, rerank = backend
    memory = configure()
    for key in ("one", "two"):
        await memory.write(ACCESS, fact(key, f"答辩材料 {key} " + "保留全部正文" * 30))
    found = await memory.search(ACCESS, query(), max_candidates=5, association="none")
    left, right = (MemoryCandidates((item,)) for item in found.items)
    await memory.select(ACCESS, (left, right), CONTEXT, BUDGET)
    model_query, docs = rerank.call_args.args
    single_limit = len(model_query) + max(map(len, docs))
    bounded = configure(max_rerank_input_tokens=single_limit)
    rerank.reset_mock()
    await bounded.select(ACCESS, (left,), CONTEXT, BUDGET)
    rerank.assert_awaited_once()
    rerank.reset_mock()
    result = await bounded.select(ACCESS, (left, right), CONTEXT, BUDGET)
    assert texts(result) == texts(right)
    assert result.excluded == (ExcludedMemory(left.items[0].materials[0].content_ref, "budget"),)
    assert rerank.call_args.args == (model_query, (docs[1],))

    # 多次命中的旧话题优先于只命中一次的新话题。
    result = await bounded.select(ACCESS, (left,) * 16 + (right,), CONTEXT, BUDGET)
    assert texts(result) == texts(left)
    rerank.reset_mock()
    long_query = replace(CONTEXT, reply_text="长" * single_limit)
    empty = await bounded.select(ACCESS, (left, right), long_query, BUDGET)
    assert not empty.items and [entry.reason for entry in empty.excluded] == ["budget", "budget"]
    rerank.assert_not_awaited()

    # 新候选自身可容纳时，上一轮的引用不能挤掉新内容或导致回复失败。
    old = right.items[0].materials[0].content_ref
    fresh = left.items[0].materials[0].content_ref
    context = replace(CONTEXT, previous_content_refs=(fresh, old))
    selected = await bounded.select(ACCESS, (left,), context, BUDGET)
    assert texts(selected) == texts(left)
    assert selected.excluded == (ExcludedMemory(old, "budget"),)
    rerank.assert_awaited_once()


@pytest.mark.asyncio
async def test_seventeen_inputs_keep_whole_facts_and_skip_oversized_group(backend):
    configure, _, rerank = backend
    memory = configure()
    for index in range(17):
        await memory.write(ACCESS, fact(f"topic-{index}", f"答辩{index:02}" + "材料" * (300 if index == 16 else 30)))
    found = await memory.search(ACCESS, query(), max_candidates=40, association="reply")
    batches = tuple(MemoryCandidates((item,)) for item in sorted(found.items, key=lambda i: i.materials[0].text))
    assert len(batches) == 17
    bounded = configure(max_rerank_input_tokens=300)
    result = await bounded.select(ACCESS, batches, CONTEXT, BUDGET)
    model_query, docs = rerank.call_args.args
    assert len(model_query) + sum(map(len, docs)) <= 300
    assert texts(result) == texts(batches[14]) + texts(batches[15])
    assert len([item for item in result.excluded if item.reason == "budget"]) == 15


@pytest.mark.asyncio
async def test_search_truncation_is_not_restored_after_context_dedup(backend):
    configure, _, rerank = backend
    memory = configure()
    await memory.write(ACCESS, round_input())
    full = await memory.search(ACCESS, query(), max_candidates=1)
    user = next(item for item in full.items if item.content_kind == "user_turn")
    first, second = user.materials
    cut_user = replace(user, materials=(first, replace(second, text="帮我")), truncated=True)
    limit = len(serialize_candidates(MemoryCandidates((cut_user,), True, ("token_limit",))))
    clipped = await configure(max_returned_tokens=limit).search(ACCESS, query(), max_candidates=1)
    assert clipped.items == (cut_user,)
    context = replace(CONTEXT, present_source_refs=(MemorySourceRef("chat_message", "u1"),))
    result = await memory.select(ACCESS, (clipped,), context, BUDGET)
    assert texts(result) == ["帮我"]
    assert result.source_truncated and result.items[0].source_truncated
    assert "检查讲稿" not in rerank.call_args.args[1][0]
    node_limited = await configure(max_returned_nodes=1).search(ACCESS, query(), max_candidates=1)
    result = await memory.select(ACCESS, (node_limited,), CONTEXT, BUDGET)
    assert result.source_truncated and not result.items[0].source_truncated
    empty = await configure(max_returned_tokens=100).search(ACCESS, query(), max_candidates=1)
    rerank.reset_mock()
    result = await memory.select(ACCESS, (empty,), CONTEXT, BUDGET)
    assert empty.truncated and result.source_truncated and not result.items and result.token_count == 0
    rerank.assert_not_awaited()


@pytest.mark.asyncio
async def test_rank_then_apply_independent_whole_unit_budgets(backend):
    configure, _, rerank = backend
    memory = configure()
    round_result = await memory.write(ACCESS, round_input())
    short = await memory.write(ACCESS, fact("short", "答辩"))
    irrelevant = await memory.write(ACCESS, fact("irrelevant", "答辩文档测试"))
    batch = await memory.search(ACCESS, query(), max_candidates=5, association="none")
    order = list(dict.fromkeys(item.object.ref for item in batch.items))
    rerank.side_effect = None
    rerank.return_value = (
        RerankHit(order.index(short.object_ref), 0.2),
        RerankHit(order.index(round_result.object_ref), 0.9),
    )
    roomy = await memory.select(ACCESS, (batch,), CONTEXT, BUDGET)
    assert [item.object.ref for item in roomy.items] == [round_result.object_ref, short.object_ref]
    assert roomy.excluded == (ExcludedMemory(MemoryNodeRef("content", irrelevant.memory_ids[0]), "irrelevant"),)
    item_limited = await memory.select(ACCESS, (batch,), CONTEXT, MemoryBudget(1, BUDGET.max_tokens))
    assert item_limited.items == roomy.items[:1]
    assert ExcludedMemory(MemoryNodeRef("content", short.memory_ids[0]), "budget") in item_limited.excluded
    selected_text = json.dumps(
        {"items": [asdict(roomy.items[1])], "source_truncated": False},
        ensure_ascii=False,
        separators=(",", ":"),
        default=lambda d: d.isoformat(),
    )
    token_limited = await memory.select(ACCESS, (batch,), CONTEXT, MemoryBudget(10, len(selected_text)))
    assert token_limited.items == roomy.items[1:]
    assert token_limited.token_count == len(selected_text)
    assert {item.content_ref.node_id for item in token_limited.excluded if item.reason == "budget"} == set(
        round_result.memory_ids
    )
    tiny = await memory.select(ACCESS, (batch,), CONTEXT, MemoryBudget(10, 1))
    assert not tiny.items and tiny.token_count == 0


@pytest.mark.asyncio
@pytest.mark.parametrize("action", ["remove_content", "revoke_content", "remove_object", "revoke_object"])
async def test_select_rechecks_current_content_and_object_without_cascade(backend, action):
    configure, engine, rerank = backend
    memory = configure()
    written = await memory.write(ACCESS, round_input())
    batch = await memory.search(ACCESS, query(), max_candidates=1)
    user_id, character_id = written.memory_ids
    table, target = (contents, user_id) if action.endswith("content") else (objects, written.object_ref.node_id)
    remove = action.startswith("remove")
    decision = delete(table) if remove else update(table).values(subject_user_id="another-user")
    with engine.begin() as conn:
        if remove:
            ids = (user_id,) if table is contents else written.memory_ids
            conn.execute(delete(chunks).where(chunks.c.content_id.in_(ids)))
        if action == "remove_object":
            conn.execute(delete(contents).where(contents.c.object_id == target))
            conn.execute(delete(acceptances).where(acceptances.c.object_id == target))
        conn.execute(decision.where(table.c.id == target))
    result = await memory.select(ACCESS, (batch,), CONTEXT, BUDGET)
    reason = "unavailable" if remove else "access_revoked"
    assert ExcludedMemory(MemoryNodeRef("content", user_id), reason) in result.excluded
    if table is objects:
        assert not result.items
        assert ExcludedMemory(MemoryNodeRef("content", character_id), reason) in result.excluded
        rerank.assert_not_awaited()
    else:
        assert texts(result) == ["好", "到时候一起检查"]
        assert not result.items[0].source_truncated
        assert "周五答辩" not in rerank.call_args.args[1][0]


@pytest.mark.asyncio
async def test_select_batches_more_than_999_content_refs_and_rechecks_latest_rights(backend):
    configure, engine, _ = backend
    memory = configure()
    revoked = await memory.write(ACCESS, round_input())
    kept = await memory.write(ACCESS, fact("kept", "仍可交付的答辩安排"))
    round_batch = await memory.search(ACCESS, query("", object_ref=revoked.object_ref), max_candidates=2)
    fact_batch = await memory.search(ACCESS, query("", object_ref=kept.object_ref), max_candidates=1)
    template = fact_batch.items[0]
    missing_refs = [MemoryNodeRef("content", f"!removed-{index:04}") for index in range(1000)]
    stale = tuple(
        replace(template, materials=(replace(template.materials[0], content_ref=ref),)) for ref in missing_refs
    )

    with engine.begin() as db:
        user_side, character_side = revoked.memory_ids
        db.execute(delete(chunks).where(chunks.c.content_id == user_side))
        db.execute(delete(contents).where(contents.c.id == user_side))
        db.execute(update(contents).where(contents.c.id == character_side).values(subject_user_id="another-user"))

    def check_sqlite_variable_limit(_conn, _cursor, _sql, parameters, _context, _executemany):
        # 当前 SQLite 的编译上限可能更高，为查询施加历史 SQLite 的 999 参数上限。
        assert len(parameters) <= 999

    event.listen(engine, "before_cursor_execute", check_sqlite_variable_limit)
    try:
        result = await memory.select(ACCESS, (MemoryCandidates(stale), round_batch, fact_batch), CONTEXT, BUDGET)
    finally:
        event.remove(engine, "before_cursor_execute", check_sqlite_variable_limit)

    assert texts(result) == ["仍可交付的答辩安排"]
    assert result.excluded[: len(missing_refs)] == tuple(ExcludedMemory(ref, "unavailable") for ref in missing_refs)
    assert set(result.excluded[len(missing_refs) :]) == {
        ExcludedMemory(MemoryNodeRef("content", user_side), "unavailable"),
        ExcludedMemory(MemoryNodeRef("content", character_side), "access_revoked"),
    }


@pytest.mark.asyncio
async def test_select_reads_candidate_and_owner_at_one_time_during_revoke(backend):
    configure, engine, _ = backend
    memory = configure()
    with engine.connect() as db:
        assert db.exec_driver_sql("PRAGMA journal_mode=WAL").scalar_one() == "wal"
    written = await memory.write(ACCESS, fact("hit", "答辩"))
    batch = await memory.search(ACCESS, query(), max_candidates=1)
    revoked = False

    def revoke_after_content_read(_conn, _cursor, sql, _parameters, _context, _executemany):
        nonlocal revoked
        if revoked or f"WHERE {contents.name}.id IN (" not in sql:
            return
        revoked = True
        with engine.begin() as db:
            db.execute(
                update(objects).where(objects.c.id == written.object_ref.node_id).values(subject_user_id="another-user")
            )

    event.listen(engine, "after_cursor_execute", revoke_after_content_read)
    try:
        current = await memory.select(ACCESS, (batch,), CONTEXT, BUDGET)
    finally:
        event.remove(engine, "after_cursor_execute", revoke_after_content_read)

    assert revoked and texts(current) == ["答辩"]
    latest = await memory.select(ACCESS, (batch,), CONTEXT, BUDGET)
    assert not latest.items
    assert latest.excluded == (ExcludedMemory(MemoryNodeRef("content", written.memory_ids[0]), "access_revoked"),)


@pytest.mark.asyncio
async def test_select_rejects_invalid_arguments_and_candidate_identity_before_model(backend):
    configure, _, rerank = backend
    memory = configure()
    await memory.write(ACCESS, round_input())
    batch = await memory.search(ACCESS, query(), max_candidates=1)
    first, second = batch.items
    for access, candidates, context, budget, error in (
        ("invalid", (batch,), CONTEXT, BUDGET, TypeError),
        (MemoryAccess("", None), (batch,), CONTEXT, BUDGET, ValueError),
        (ACCESS, [batch], CONTEXT, BUDGET, TypeError),
        (ACCESS, (batch,), {}, BUDGET, TypeError),
        (ACCESS, (batch,), replace(CONTEXT, reply_text=" "), BUDGET, ValueError),
        (ACCESS, (batch,), replace(CONTEXT, present_source_refs=("u1",)), BUDGET, TypeError),
        (ACCESS, (batch,), replace(CONTEXT, complete_chat_rounds="false"), BUDGET, TypeError),
        (ACCESS, (batch,), CONTEXT, MemoryBudget(True, 100), ValueError),
        (ACCESS, (batch,), CONTEXT, MemoryBudget(1, 0), ValueError),
    ):
        with pytest.raises(error):
            await memory.select(access, candidates, context, budget)
    for malformed in (
        replace(first, materials=()),
        replace(first, materials=first.materials + second.materials),
        replace(first, object=replace(first.object, ref=first.materials[0].content_ref)),
        replace(first, object=replace(first.object, ref=MemoryNodeRef("object", "wrong-parent"))),
        replace(first, content_kind="statement"),
    ):
        with pytest.raises(ValueError):
            await memory.select(ACCESS, (MemoryCandidates((malformed,)),), CONTEXT, BUDGET)
    rerank.assert_not_awaited()


@pytest.mark.asyncio
async def test_missing_reranker_does_not_fall_back_to_recall_order(database):  # noqa: F811
    memory, _, _ = database
    await memory.write(ACCESS, round_input())
    reader = Memory(
        store=memory._store,
        character_ids=frozenset({ACCESS.character_id}),
        search_config=MemorySearchConfig(count_tokens=len),
    )
    batch = await reader.search(ACCESS, query(), max_candidates=1)
    with pytest.raises(RuntimeError, match="requires a reranker"):
        await reader.select(ACCESS, (batch,), CONTEXT, BUDGET)


async def test_select_deduplicates_real_lyric_windows_without_restoring_truncation(songs_backend):  # noqa: F811
    original, _, _, _ = songs_backend
    lyrics = "北斗星下的纸飞机" * 100
    await original.write(ACCESS, song_input(lyrics=lyrics))
    request = query("北斗星下的纸飞机", kinds=("song",))
    direct = await original.search(ACCESS, request, max_candidates=6, association="none")
    windows = tuple(item for item in direct.items if item.content_kind == "lyrics")
    assert len(windows) > 1
    assert {item.materials[0].text for item in windows} == {lyrics}

    interface = AsyncMock()
    interface.rerank.return_value = (RerankHit(0, 1.0),)
    memory = Memory(
        store=original._store,
        character_ids=frozenset({"luotianyi"}),
        search_config=MemorySearchConfig(len, max_returned_tokens=500),
        reranker=RerankModule("Memory", interface),
    )
    clipped = await memory.search(ACCESS, request, max_candidates=1)
    assert clipped.truncated and clipped.items[0].content_kind == "lyrics"
    material = clipped.items[0].materials[0]
    assert len(material.text) < len(lyrics)
    result = await memory.select(ACCESS, (clipped, clipped), CONTEXT, BUDGET)
    assert result.source_truncated
    assert result.items[0].source_truncated
    assert result.items[0].materials == (material,)
    selected = await memory.select(ACCESS, (MemoryCandidates(windows),), CONTEXT, BUDGET)
    assert len(selected.items[0].materials) == 1
    assert selected.items[0].materials[0].text == lyrics


@pytest.mark.parametrize(("limit", "expected"), [(1100, True), (100, False)])
async def test_complete_citywalk_truncation_survives_selection_in_cross_report_order(backend, limit, expected):
    configure, _, rerank = backend
    memory = configure(max_returned_nodes=2, max_returned_tokens=limit)
    long_stop = walk_material("long", "买了一束橙色桂花" * 150, NOW + timedelta(minutes=2))
    saved = await memory.write(ACCESS, citywalk_input("walk", "b", long_stop))
    await memory.write(
        ACCESS,
        citywalk_input(
            "walk",
            "a",
            walk_material("first", "先经过书店"),
            walk_material("last", "走回家", NOW + timedelta(minutes=3)),
        ),
    )
    search = query("", object_ref=saved.object_ref)
    batch = await memory.search(ACCESS, search, association="complete_object")
    assert bool(batch.items) is expected
    assert batch.truncation_reasons == ("token_limit", "node_limit")
    rerank.assert_not_awaited()
    result = await memory.select(ACCESS, (replace(batch, items=batch.items[::-1]),), CONTEXT, BUDGET)
    assert result.source_truncated
    assert texts(result) == texts(batch)
    if expected:
        assert len(batch.items) == 2 and batch.items[-1].truncated
        assert 0 < len(texts(batch)[-1]) < len(long_stop.text)
        assert long_stop.text.startswith(texts(batch)[-1])
    else:
        rerank.assert_not_awaited()


@pytest.mark.asyncio
async def test_select_keeps_shared_root_once_and_rechecks_each_comment(backend, db_manager):  # noqa: F811
    configure, _, rerank = backend
    memory = configure(dynamic_permissions=db_manager.dynamic_store)
    access, _, post_id, _ = await indexed_dynamic_thread(memory, db_manager)
    first, _ = await indexed_comment(memory, db_manager, post_id, access, "南京博物院")
    await indexed_comment(
        memory, db_manager, post_id, access, "苏州博物馆", speaker="character", when=NOW + timedelta(seconds=1)
    )
    first_batch = await memory.search(access, query("南京"), max_candidates=1)
    second_batch = await memory.search(access, query("苏州"), max_candidates=1)
    assert texts(first_batch) == ["南京博物院", "周末计划"]
    assert texts(second_batch) == ["苏州博物馆", "周末计划"]
    clipped = replace(
        second_batch.items[0],
        materials=(replace(second_batch.items[0].materials[0], text="苏州"),),
        truncated=True,
    )
    second_batch = replace(second_batch, items=(clipped, second_batch.items[1]))
    result = await memory.select(access, (second_batch, first_batch), CONTEXT, BUDGET)
    assert texts(result) == ["周末计划", "南京博物院", "苏州"]
    assert result.source_truncated and result.items[0].source_truncated
    assert [material.speaker for material in result.items[0].materials] == ["character", "user", "character"]
    assert [item.reason for item in result.excluded] == ["duplicate"]

    await indexed_comment(memory, db_manager, post_id, access, "后来添加")
    with db_manager.open_sql_session() as db:
        db.get(DynamicComment, first).status = "deleted"
        db.commit()
    result = await memory.select(access, (first_batch, second_batch), CONTEXT, BUDGET)
    assert texts(result) == ["周末计划", "苏州"]
    assert {item.reason for item in result.excluded} == {"unavailable", "duplicate"}

    rerank.reset_mock()
    with db_manager.open_sql_session() as db:
        db.get(DynamicPost, post_id).status = "deleted"
        db.commit()
    result = await memory.select(access, (first_batch, second_batch), CONTEXT, BUDGET)
    assert not result.items
    assert {item.reason for item in result.excluded} == {"unavailable"}
    rerank.assert_not_awaited()


@pytest.mark.asyncio
@pytest.mark.parametrize("revoke_root", [True, False])
async def test_select_rechecks_dynamic_sources_after_async_rerank(backend, db_manager, revoke_root):  # noqa: F811
    configure, _, rerank = backend
    memory = configure(dynamic_permissions=db_manager.dynamic_store)
    access, other, post_id, root = await indexed_dynamic_thread(memory, db_manager)
    deleted, _ = await indexed_comment(memory, db_manager, post_id, access, "即将删除的评论")
    await indexed_comment(memory, db_manager, post_id, access, "保留的评论", speaker="character")
    batch = await memory.search(access, query("", object_ref=root.object_ref), max_candidates=3)
    assert set(texts(batch)) == {"周末计划", "即将删除的评论", "保留的评论"}
    started, release = asyncio.Event(), asyncio.Event()

    async def controlled_rank(_query, documents):
        assert len(documents) == 1 and "即将删除的评论" in documents[0]
        started.set()
        await release.wait()
        return (RerankHit(0, 1),)

    rerank.side_effect = controlled_rank
    selection = asyncio.create_task(memory.select(access, (batch,), CONTEXT, BUDGET))
    try:
        await asyncio.wait_for(started.wait(), timeout=5)
        with db_manager.open_sql_session() as db:
            if revoke_root:
                row = db.get(DynamicPost, post_id)
                row.visibility, row.owner_user_id = "private", other
            else:
                db.get(DynamicComment, deleted).status = "deleted"
            db.commit()
    finally:
        release.set()
    result = await selection
    assert texts(result) == ([] if revoke_root else ["周末计划", "保留的评论"])
    assert {item.reason for item in result.excluded} == ({"access_revoked"} if revoke_root else {"unavailable"})


@pytest.mark.asyncio
async def test_select_deduplicates_two_characters_accepting_the_same_public_root(backend, db_manager):  # noqa: F811
    configure, _, rerank = backend
    memory = configure(dynamic_permissions=db_manager.dynamic_store)
    access, _, post_id, first = await indexed_dynamic_thread(memory, db_manager)
    second = await memory.write(
        MemoryAccess("other", access.user_id),
        replace(dynamic_input(post_id, "周末计划", speaker="character"), owner_character_id="other"),
    )
    assert first.object_ref != second.object_ref
    await indexed_comment(memory, db_manager, post_id, access, "第一条评论")
    batches = tuple(
        [
            await memory.search(access, query("", object_ref=anchor), max_candidates=5)
            for anchor in (first.object_ref, second.object_ref)
        ]
    )
    result = await memory.select(access, batches, CONTEXT, BUDGET)
    assert texts(result) == ["周末计划", "第一条评论"]
    assert len(result.items) == 1
    assert result.items[0].materials[1].speaker_id == access.user_id
    assert [item.reason for item in result.excluded] == ["duplicate"]
    assert rerank.call_args.args[1][0].count("周末计划") == 1


@pytest.mark.asyncio
async def test_reply_reranks_direct_side_and_fills_only_remaining_budget(backend):
    configure, _, rerank = backend
    memory = configure()
    value = round_input()
    await memory.write(ACCESS, value)
    batch = await memory.search(ACCESS, query(), max_candidates=1, association="reply")
    assert len(batch.items) == 1
    direct = texts(batch)
    context = replace(CONTEXT, complete_chat_rounds=True)
    full = await memory.select(ACCESS, (batch,), context, BUDGET)
    assert [m["text"] for m in json.loads(rerank.call_args.args[1][0])] == direct
    assert texts(full) == [entry.text for entry in value.materials]
    limited = await memory.select(ACCESS, (batch,), context, MemoryBudget(10, full.token_count - 1))
    assert texts(limited) == direct
    recent = next(entry for entry in value.materials if entry.text not in direct)
    filtered = await memory.select(ACCESS, (batch,), replace(context, present_source_refs=(recent.source_ref,)), BUDGET)
    assert texts(filtered) == [entry.text for entry in value.materials if entry != recent]


@pytest.mark.asyncio
async def test_reply_never_evicts_another_hit_to_complete_a_round(backend):
    configure, _, _ = backend
    memory = configure()
    await memory.write(ACCESS, round_input())
    hit = await memory.search(ACCESS, query(), max_candidates=1, association="reply")
    await memory.write(ACCESS, fact("slides", "答辩幻灯片共五页"))
    other = await memory.search(ACCESS, query(kinds=("fact",)), max_candidates=1, association="reply")
    batches = (hit, other)
    direct = await memory.select(ACCESS, batches, CONTEXT, BUDGET)
    assert len(direct.items) == 2
    result = await memory.select(
        ACCESS, batches, replace(CONTEXT, complete_chat_rounds=True), MemoryBudget(2, direct.token_count)
    )
    assert result.items == direct.items and result.token_count == direct.token_count
    assert [x.reason for x in result.excluded] == ["budget"]


@pytest.mark.asyncio
async def test_reply_does_not_expand_previous_only_or_restore_clipped_peer(backend):
    configure, _, _ = backend
    memory = configure()
    value = round_input()
    await memory.write(ACCESS, value)
    batch = await memory.search(ACCESS, query(), max_candidates=1)
    by_kind = {item.content_kind: item for item in batch.items}
    user, character = by_kind["user_turn"], by_kind["character_turn"]
    context = replace(CONTEXT, complete_chat_rounds=True)
    previous = replace(context, previous_content_refs=(user.materials[0].content_ref,))
    carried = await memory.select(ACCESS, (), previous, BUDGET)
    assert texts(carried) == [entry.text for entry in user.materials]
    clipped = replace(character, materials=character.materials[:1], truncated=True)
    supplied = MemoryCandidates((user, clipped), True, ("token_limit",))
    recent = replace(context, present_source_refs=(value.materials[2].source_ref,))
    result = await memory.select(ACCESS, (supplied,), recent, BUDGET)
    assert texts(result) == texts(carried)
    assert result.source_truncated


@pytest.mark.asyncio
async def test_identical_documents_share_scoring_but_preserve_original_objects_and_metrics(
    backend, tmp_path, monkeypatch
):
    configure, _, _ = backend
    provider = BailianRerankInterface(
        dict(endpoint="https://example.test/rank", model="rank", api_key="test", timeout_seconds=2)
    )
    memory = configure(provider=provider)
    for key, text in (("one", "答辩同文"), ("two", "答辩同文"), ("other", "答辩不同")):
        await memory.write(ACCESS, fact(key, text))
    batch = await memory.search(ACCESS, query(), max_candidates=5)
    same = [i for i in batch.items if i.materials[0].text == "答辩同文"]
    (other,) = [i for i in batch.items if i not in same]
    batch = replace(batch, items=(same[0], other, same[1]))
    assert "counts" not in serialize_candidates(batch)
    sent = []

    def send(request):
        payload = json.loads(request.content)
        docs = payload["input"]["documents"]
        sent.append([json.loads(doc)[0]["text"] for doc in docs])
        assert payload["parameters"]["top_n"] == 2
        return httpx.Response(
            200,
            json={
                "request_id": "bill-1",
                "usage": {"total_tokens": 71},
                "output": {"results": [{"index": 0, "relevance_score": 0.75}]},
            },
        )

    client = httpx.AsyncClient
    monkeypatch.setattr(httpx, "AsyncClient", lambda **kw: client(transport=httpx.MockTransport(send), **kw))
    previous = get_observability_service()
    store = ObservabilityService({"db_path": str(tmp_path / "metrics.sqlite")})
    set_observability_service(store)
    try:
        result = await memory.select(ACCESS, (batch,), CONTEXT, BUDGET)
        assert sent == [["答辩同文", "答辩不同"]]
        assert [i.object.ref for i in result.items] == [i.object.ref for i in same]
        assert result.excluded == (ExcludedMemory(other.materials[0].content_ref, "irrelevant"),)
        summary = store.get_llm_summary()["rerank"]
        (row,) = summary["recent"]
        assert (row["grouped"], row["documents"], row["duplicates"], row["direct"]) == (3, 2, 1, 3)
        assert (row["selected"], row["materials"], row["original_ranks"]) == (2, 2, [1, 3])
        assert row["prompt_chars"] == result.token_count
        assert row["request_id"] == "bill-1" and summary["input_tokens"] == 71
        assert "答辩" not in json.dumps(summary, ensure_ascii=False)
    finally:
        set_observability_service(previous)
        store.close()


@pytest.mark.asyncio
async def test_reused_scores_neither_expand_input_budget_nor_bypass_final_limit(backend):
    configure, _, rerank = backend
    memory = configure()
    for key in ("one", "two"):
        await memory.write(ACCESS, fact(key, "答辩同文"))
    batch = await memory.search(ACCESS, query(), max_candidates=2)
    first, second = batch.items
    limited = await memory.select(ACCESS, (batch,), CONTEXT, MemoryBudget(1, 20000))
    assert [item.object.ref for item in limited.items] == [first.object.ref]
    assert limited.excluded == (ExcludedMemory(second.materials[0].content_ref, "budget"),)
    model_query, (doc,) = rerank.call_args.args
    bounded = configure(max_rerank_input_tokens=len(model_query) + len(doc))
    result = await bounded.select(ACCESS, (batch,), CONTEXT, BUDGET)
    assert [item.object.ref for item in result.items] == [first.object.ref]
    assert result.excluded == limited.excluded
    assert rerank.await_count == 2
