"""通过 HTTP 回执验证 v2 归档索引失败后的恢复与账号隔离。"""

import asyncio

import pytest

from src.agent.memory.contracts import MemoryAccess
from tests.integration.application import test_user_data_transfer as shared
from tests.integration.persistence.test_memory_v1_search import query, texts

transfer = shared.transfer


@pytest.mark.parametrize("failure", ["embedding", "chroma"])
def test_v2_receipt_repairs_projection_and_preserves_other_account(transfer, monkeypatch, failure):
    shared.seed_native(transfer)
    exported = transfer.client.get("/user/data/export?scope=memory", headers=transfer.headers("alice"))
    assert exported.status_code == 200, exported.text
    view = shared.preview(transfer, exported.content)

    def unavailable(*_args):
        raise OSError("projection unavailable")

    if failure == "embedding":
        transfer.embedder.failure = OSError("embedding unavailable")
    with monkeypatch.context() as patch:
        if failure == "chroma":
            patch.setattr(transfer.memory.record_store._vector_index, "upsert", unavailable)
        failed = shared.commit(transfer, view)
    assert failed.status_code == 200, failed.text
    phase = failed.json()
    assert (phase["success"], phase["committed"], phase["failed_phase"]) == (False, True, "index")
    assert shared.commit(transfer, view, status_only=True).json() == phase

    transfer.embedder.failure = None
    repaired = shared.commit(transfer, view).json()
    assert repaired["success"] and repaired["imported"]["memories"] == 1
    repeated = shared.commit(transfer, shared.preview(transfer, exported.content)).json()
    assert repeated["success"] and repeated["skipped"]["memories"] == 1
    for user in ("alice", "bob"):
        found = asyncio.run(transfer.memory.search(MemoryAccess("luotianyi", user), query("薄荷"), max_candidates=5))
        assert texts(found) == ["用户喜欢薄荷"]
