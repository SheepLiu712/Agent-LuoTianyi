"""用隔离 SQL、媒体及向量故障证明本人迁移、幂等与补偿边界。"""

from hashlib import sha256
from io import BytesIO
from types import SimpleNamespace
from uuid import uuid4

import pytest
from PIL import Image
from sqlalchemy import create_engine, event
from sqlalchemy.orm import sessionmaker
from support.audio_samples import recorded_aac_bytes

from src.domain.agent import MediaRef
from src.infrastructure.media import FilesystemMediaResolver, PermanentMediaStore, parse_m4a_audio
from src.infrastructure.media.media_resolver import MediaResolutionError
from src.infrastructure.persistence.database import vector_store as stores
from src.infrastructure.persistence.database.sql_database import (
    AgentMemoryRecord,
    Base,
    Conversation,
    ConversationContext,
    MemoryEventBatch,
    User,
)
from src.infrastructure.persistence.transfer_projections import TransferProjections
from src.infrastructure.persistence.user_data_transfer import TransferConflict, UserDataRepository, dump_json

_NOW = "2026-11-19T12:00:00"


def _conversation(identity="chat", *, user="a", timestamp=_NOW, metadata=None, kind="text", character="luotianyi"):
    return {
        "uuid": identity,
        "user_id": user,
        "character_id": character,
        "timestamp": timestamp,
        "source": "user",
        "type": kind,
        "content": f"消息 {identity}",
        "meta_data": metadata or {},
    }


def _context(*, progress=None, count=1, summary="原生摘要", character="luotianyi"):
    return {
        "character_id": character,
        "context_summary": summary,
        "context_memory_count": count,
        "maintenance_entry_id": progress,
        "updated_at": _NOW,
    }


def _payload(*, scope="all", user="a", conversations=None, contexts=None, maintenance=None):
    return {
        "format": "agentluo-data",
        "version": 2,
        "scope": scope,
        "source_user_id": user,
        "source_format": "native",
        "exported_at": _NOW,
        "conversations": conversations or [],
        "memories": [],
        "contexts": contexts or [],
        "profile": {"description": "画像", "preferences": {"tone": "温柔"}} if scope != "chat" else {},
        "media": [],
        "memory_objects": [],
        "memory_acceptances": [],
        "chat_rounds": [],
        "chat_maintenance": [],
        "call_sessions": [],
        "call_maintenance": [],
        "dynamic_posts": [],
        "dynamic_comments": [],
        "memory_maintenance": maintenance or [],
        "warnings": [],
    }


def _maintenance(identity="maintenance", user="a", *, candidates="[]"):
    return {"identity": identity, "subject_user_id": user, "envelope": "{}", "candidates": candidates}


def _snapshot(repo, user="a", scope="all"):
    result = repo.snapshot(user, scope)
    result.pop("exported_at")
    return result


def _png():
    output = BytesIO()
    Image.new("RGB", (2, 2), color="pink").save(output, format="PNG")
    return output.getvalue()


def _media_payload(ids, *, data=None, kind="image", duration_ms=None, mode_scope="all"):
    data = _png() if data is None else data
    mime = "image/png" if kind == "image" else "audio/mp4"
    conversations = [
        _conversation(
            f"message-{index}",
            kind=kind,
            metadata={
                "media_id": identity,
                "mime_type": mime,
                **({"duration_ms": duration_ms} if kind == "audio" else {}),
            },
        )
        for index, identity in enumerate(ids)
    ]
    payload = _payload(scope=mode_scope, conversations=conversations)
    payload["media"] = [
        {
            "id": identity,
            "kind": kind,
            "mime_type": mime,
            "duration_ms": duration_ms,
            "path": f"media/{identity}/content.bin",
            "sha256": sha256(data).hexdigest(),
            "data": data,
        }
        for identity in ids
    ]
    return payload


@pytest.fixture
def state(tmp_path):
    engine = create_engine(f"sqlite:///{tmp_path / 'transfer.sqlite'}")

    @event.listens_for(engine, "connect")
    def foreign_keys(connection, record):
        connection.execute("PRAGMA foreign_keys=ON")

    Base.metadata.create_all(engine)
    sessions = sessionmaker(bind=engine, autoflush=False)
    with sessions.begin() as db:
        db.add_all(
            [
                User(
                    uuid=user,
                    username=user,
                    password=f"password-{user}",
                    auth_token=f"token-{user}",
                    affection_score=17,
                )
                for user in ("a", "b")
            ]
        )
    config = {"root": str(tmp_path / "media"), "max_bytes": 6 * 1024 * 1024}
    media = PermanentMediaStore(config)
    resolver = FilesystemMediaResolver(config)
    yield SimpleNamespace(
        repo=UserDataRepository(sessions),
        sessions=sessions,
        engine=engine,
        media=media,
        resolver=resolver,
        projection=TransferProjections(media, resolver),
        media_root=tmp_path / "media",
        tmp_path=tmp_path,
    )
    engine.dispose()


def test_snapshot_contains_only_owner_and_scope_without_legacy_memory(state):
    state.repo.apply("a", _payload(conversations=[_conversation()], maintenance=[_maintenance()]), mode="merge")
    state.repo.apply("b", _payload(user="b", maintenance=[_maintenance("other", "b")]), mode="merge")
    with state.sessions.begin() as db:
        db.add(
            AgentMemoryRecord(
                id="legacy",
                owner_character_id="luotianyi",
                subject_user_id="a",
                memory_type="user_fact",
                visibility="private",
                source="test",
                content="旧记忆",
            )
        )
    exported = state.repo.snapshot("a")
    assert exported["version"] == 2 and {row["uuid"] for row in exported["conversations"]} == {"chat"}
    assert [row["identity"] for row in exported["memory_maintenance"]] == ["maintenance"]
    assert exported["memories"] == exported["memory_objects"] == exported["memory_acceptances"] == []
    assert "memory_edges" not in exported and "旧记忆" not in dump_json(exported)
    assert "password-a" not in dump_json(exported) and "token-a" not in dump_json(exported)
    assert state.repo.snapshot("a", "chat")["memory_maintenance"] == []
    assert state.repo.snapshot("a", "memory")["conversations"] == []
    assert state.repo.snapshot("a", "memory")["contexts"] == []


def test_v2_business_identity_conflict_rolls_back_prior_chat_insert(state):
    state.repo.apply("a", _payload(maintenance=[_maintenance()]), mode="merge")
    before = _snapshot(state.repo)
    incoming = _payload(conversations=[_conversation("new")], maintenance=[_maintenance(candidates='["changed"]')])
    with pytest.raises(ValueError, match="TRANSFER_BUSINESS_IDENTITY_CONFLICT"):
        state.repo.apply("a", incoming, mode="merge")
    assert _snapshot(state.repo) == before


def test_duplicate_merge_ignores_transfer_origins_cache_paths_and_history_marker(state):
    row = _conversation(metadata={"semantic": "same", "image_client_path": "cache-before"})
    payload = _payload(conversations=[row])
    assert state.repo.apply("a", payload, mode="merge")[0] == {"conversations": 1, "memories": 0}
    original = _snapshot(state.repo)
    row["meta_data"].update(
        {
            "_transfer_origin": {"user_id": "original", "id": "source"},
            "_transfer_media_origin": {"user_id": "original", "id": "media"},
            "_transfer_history_only": True,
            "image_server_path": "C:/untrusted",
            "image_client_path": "cache-after",
        }
    )
    assert state.repo.apply("a", payload, mode="merge")[1] == {"conversations": 1, "memories": 0}
    assert _snapshot(state.repo) == original


@pytest.mark.parametrize("scope", ["chat", "memory"])
def test_replace_changes_only_requested_scope_and_preserves_other_user_and_credentials(state, scope):
    state.repo.apply("a", _payload(conversations=[_conversation()], maintenance=[_maintenance()]), mode="merge")
    state.repo.apply(
        "b",
        _payload(
            user="b",
            conversations=[_conversation("b-chat", user="b")],
            maintenance=[_maintenance("b-maintenance", "b")],
        ),
        mode="merge",
    )
    other = _snapshot(state.repo, "b")
    incoming = (
        _payload(scope="chat", conversations=[_conversation("new-chat")])
        if scope == "chat"
        else _payload(scope="memory", maintenance=[_maintenance("new-maintenance")])
    )
    state.repo.apply("a", incoming, mode="replace")
    after = _snapshot(state.repo)
    assert {r["uuid"] for r in after["conversations"]} == ({"new-chat"} if scope == "chat" else {"chat"})
    assert {r["identity"] for r in after["memory_maintenance"]} == (
        {"new-maintenance"} if scope == "memory" else {"maintenance"}
    )
    assert _snapshot(state.repo, "b") == other
    with state.sessions() as db:
        user = db.get(User, "a")
        assert (user.password, user.auth_token, user.affection_score) == ("password-a", "token-a", 17)


def test_native_merge_preserves_unmaintained_context_and_marks_new_rows_history_only(state):
    payload = _payload(
        scope="chat",
        conversations=[
            _conversation("maintained", timestamp="2026-11-19T10:00:00"),
            _conversation("pending", timestamp="2026-11-19T11:00:00"),
        ],
        contexts=[_context(progress="maintained", count=1)],
    )
    state.repo.apply("a", payload, mode="merge")
    before = _snapshot(state.repo)["contexts"]
    incoming = _payload(
        scope="chat",
        conversations=[_conversation("imported")],
        contexts=[_context(progress="imported", summary="不覆盖")],
    )
    state.repo.apply("a", incoming, mode="merge")
    assert _snapshot(state.repo)["contexts"] == before
    with state.sessions() as db:
        row = db.get(Conversation, "imported")
        assert '"_transfer_history_only":true' in row.meta_data
        context = db.query(ConversationContext).filter_by(user_id="a").one()
        assert (context.maintenance_entry_id, context.context_memory_count) == ("maintained", 1)
    assert state.repo.apply("a", incoming, mode="merge")[1]["conversations"] == 1
    assert _snapshot(state.repo)["contexts"] == before


@pytest.mark.parametrize("mode", ["merge", "replace"])
def test_native_new_context_restores_source_progress_and_ignores_external_history_in_count(state, mode):
    payload = _payload(
        scope="chat",
        conversations=[
            _conversation("mapped-maintained"),
            _conversation("mapped-pending", timestamp="2026-11-19T12:01:00"),
            _conversation("external", timestamp="2026-11-19T12:02:00", metadata={"_transfer_external": True}),
        ],
        contexts=[_context(progress="mapped-maintained", count=2)],
    )
    state.repo.apply("a", payload, mode=mode)
    context = _snapshot(state.repo)["contexts"][0]
    assert (context["maintenance_entry_id"], context["context_memory_count"], context["context_summary"]) == (
        "mapped-maintained",
        2,
        "原生摘要",
    )
    assert state.repo.snapshot("a")["conversations"][-1]["meta_data"]["_transfer_external"] is True


def test_external_merge_leaves_existing_context_and_watermark_unchanged(state):
    state.repo.apply("a", _payload(scope="chat", conversations=[_conversation()], contexts=[_context()]), mode="merge")
    before = _snapshot(state.repo)["contexts"]
    external = _payload(scope="chat", conversations=[_conversation("external", metadata={"_transfer_external": True})])
    state.repo.apply("a", external, mode="merge")
    assert _snapshot(state.repo)["contexts"] == before


def test_external_only_new_account_has_no_active_context_entries(state):
    payload = _payload(scope="chat", conversations=[_conversation(metadata={"_transfer_external": True})])
    state.repo.apply("a", payload, mode="merge")
    context = state.repo.snapshot("a")["contexts"][0]
    assert context["context_memory_count"] == 0 and context["maintenance_entry_id"] is None


def test_context_progress_cannot_reference_another_users_conversation(state):
    state.repo.apply(
        "b", _payload(user="b", scope="chat", conversations=[_conversation("b-chat", user="b")]), mode="merge"
    )
    with pytest.raises(TransferConflict, match="CONTEXT_PROGRESS_OUTSIDE_SCOPE"):
        state.repo.apply(
            "a",
            _payload(scope="chat", conversations=[_conversation()], contexts=[_context(progress="b-chat")]),
            mode="merge",
        )
    assert state.repo.snapshot("a")["conversations"] == []


async def test_sql_commit_failure_after_media_publish_rolls_back(state):
    payload = _media_payload([str(uuid4())])
    before = _snapshot(state.repo)
    plan = await state.projection.prepare("a", payload)

    def fail_commit(session):
        raise OSError("SQL commit unavailable")

    event.listen(state.sessions.class_, "before_commit", fail_commit)
    try:
        with pytest.raises(OSError, match="SQL commit unavailable"):
            state.repo.apply(
                "a",
                payload,
                mode="replace",
                publish=plan.publish,
                receipt={"preview_id": "failed-sql", "backup_id": "recover-before-replace"},
            )
    finally:
        event.remove(state.sessions.class_, "before_commit", fail_commit)
    assert state.repo.receipt("a", "failed-sql") is None
    plan.rollback()
    assert _snapshot(state.repo) == before
    assert not list(state.media_root.iterdir())


@pytest.mark.parametrize(
    "problem", ["checksum", "invalid-content", "server-path", "escaped-id", "too-large", "not-referenced"]
)
async def test_media_prevalidation_rejects_bad_input_without_writes(state, problem):
    identity = str(uuid4())
    payload = _media_payload([identity])
    media = payload["media"][0]
    if problem == "checksum":
        media["sha256"] = "0" * 64
    elif problem == "invalid-content":
        media.update(data=b"not an image", sha256=sha256(b"not an image").hexdigest())
    elif problem == "server-path":
        media["path"] = "C:/server/private.bin"
    elif problem == "escaped-id":
        media["id"] = "../private"
        payload["conversations"][0]["meta_data"]["media_id"] = "../private"
    elif problem == "too-large":
        state.media.max_bytes = len(_png()) - 1
    else:
        payload["conversations"] = []
    with pytest.raises((ValueError, MediaResolutionError)):
        await state.projection.prepare("a", payload)
    assert not list(state.media_root.iterdir())


async def test_media_publication_failure_removes_first_new_file_and_sql_rows(state, monkeypatch):
    identities = [str(uuid4()), str(uuid4())]
    payload = _media_payload(identities)
    plan = await state.projection.prepare("a", payload)
    original = state.media.publish_transfer
    calls = []

    def publish(item):
        calls.append(item)
        if len(calls) == 2:
            raise OSError("disk full")
        return original(item)

    monkeypatch.setattr(state.media, "publish_transfer", publish)
    with pytest.raises(OSError, match="disk full"):
        state.repo.apply("a", payload, mode="merge", publish=plan.publish)
    plan.rollback()
    assert not list(state.media_root.iterdir()) and state.repo.snapshot("a")["conversations"] == []


async def test_actual_image_and_audio_round_trip_rebinds_owner_and_preserves_bytes(state):
    audio = recorded_aac_bytes()
    duration = parse_m4a_audio(audio).duration_ms
    for kind, content in (("image", _png()), ("audio", audio)):
        source_id, target_id = str(uuid4()), str(uuid4())
        source_ref = MediaRef(media_id=source_id)
        prepared = state.media.prepare_transfer(
            media_ref=source_ref,
            owner_user_id="a",
            data=content,
            kind=kind,
            mime_type="image/png" if kind == "image" else "audio/mp4",
            duration_ms=duration if kind == "audio" else None,
        )
        state.media.publish_transfer(prepared)
        payload = _media_payload(
            [source_id], data=content, kind=kind, duration_ms=duration if kind == "audio" else None
        )
        files = state.projection.export_media("a", payload)
        descriptor = payload["media"][0]
        assert files[descriptor["path"]].read() == content and "data" not in descriptor
        # 应用层负责身份映射；archive path 继续作为原包键，不成为本地路径。
        payload["conversations"][0]["meta_data"]["media_id"] = target_id
        descriptor.update(id=target_id, data=files[descriptor["path"]])
        plan = await state.projection.prepare("b", payload)
        plan.publish()
        plan.finish()
        actual = state.resolver.resolve(MediaRef(media_id=target_id), owner_user_id="b", expected_kind=kind)
        assert actual.data == content
        with pytest.raises(MediaResolutionError):
            state.resolver.resolve(MediaRef(media_id=target_id), owner_user_id="a", expected_kind=kind)


def test_missing_media_exports_explicit_descriptor_warning_without_reading_legacy_path(state):
    identity = str(uuid4())
    payload = _media_payload([identity])
    payload["conversations"][0]["meta_data"]["image_server_path"] = "C:/must-not-open"
    assert state.projection.export_media("a", payload) == {}
    assert payload["media"][0]["path"] is None and payload["media"][0]["sha256"] is None
    assert payload["warnings"]


def test_export_cannot_read_other_owners_media(state):
    identity = str(uuid4())
    state.media.persist_image(
        media_ref=MediaRef(media_id=identity), owner_user_id="b", data=_png(), mime_type="image/png"
    )
    with pytest.raises(MediaResolutionError):
        state.projection.export_media("a", _media_payload([identity]))


async def test_total_media_budget_is_enforced_before_publication(state, monkeypatch):
    from src.infrastructure.persistence import transfer_projections

    payload = _media_payload([str(uuid4()), str(uuid4())])
    monkeypatch.setattr(transfer_projections, "_MAX_EXPANDED_BYTES", len(_png()))
    with pytest.raises(ValueError, match="TRANSFER_MEDIA_TOTAL_TOO_LARGE"):
        await state.projection.prepare("a", payload)
    assert not list(state.media_root.iterdir())


def test_corrupt_stored_checksum_becomes_missing_media_warning_not_exported_bytes(state):
    identity = str(uuid4())
    state.media.persist_image(
        media_ref=MediaRef(media_id=identity), owner_user_id="a", data=_png(), mime_type="image/png"
    )
    metadata_file = state.media_root / identity / "metadata.json"
    metadata_file.write_text(
        dump_json(
            {
                "media_kind": "image",
                "mime_type": "image/png",
                "owner_user_id": "a",
                "sha256": "0" * 64,
            }
        ),
        encoding="utf-8",
    )
    payload = _media_payload([identity])
    assert state.projection.export_media("a", payload) == {}
    assert payload["warnings"] and payload["media"][0]["path"] is None


@pytest.mark.parametrize("mode", ["merge", "replace"])
def test_authoritative_receipt_commits_with_sql_and_is_user_scoped(state, mode):
    payload = _payload(conversations=[_conversation()])
    payload["warnings"] = ["测试迁移警告"]
    calls = []

    def publish():
        calls.append("publish")
        assert state.repo.receipt("a", "preview") is None

    imported, skipped = state.repo.apply(
        "a",
        payload,
        mode=mode,
        publish=publish,
        receipt={"preview_id": "preview", "backup_id": "backup"},
    )
    result = state.repo.receipt("a", "preview")
    assert calls == ["publish"]
    assert result["committed"] is True and result["failed_phase"] is None
    assert result["imported"] == imported and result["skipped"] == skipped
    assert result["backup_id"] == "backup" and result["warnings"] == payload["warnings"]
    assert set(result) == {"success", "committed", "failed_phase", "imported", "skipped", "backup_id", "warnings"}
    assert state.repo.receipt("b", "preview") is None
    assert state.repo.receipt("a", "missing") is None
    assert "data_transfer_commit" not in dump_json(state.repo.snapshot("a"))


def test_publish_failure_does_not_leave_sql_receipt_or_imported_rows(state):
    def fail_publish():
        raise OSError("projection failed")

    with pytest.raises(OSError, match="projection failed"):
        state.repo.apply(
            "a",
            _payload(conversations=[_conversation()]),
            mode="merge",
            publish=fail_publish,
            receipt={"preview_id": "not-committed", "backup_id": None},
        )
    assert state.repo.receipt("a", "not-committed") is None
    assert state.repo.snapshot("a")["conversations"] == []


def test_memory_replace_preserves_previous_receipts_and_other_users_memory_events(state):
    state.repo.apply("a", _payload(maintenance=[_maintenance()]), mode="merge", receipt={"preview_id": "first"})
    original = state.repo.receipt("a", "first")
    with state.sessions.begin() as db:
        db.add(MemoryEventBatch(identity="other-event", subject_user_id="b", envelope="{}", candidates="[]"))
    state.repo.apply("a", _payload(scope="memory"), mode="replace", receipt={"preview_id": "second"})
    assert state.repo.receipt("a", "first") == original
    assert state.repo.receipt("a", "second")["committed"] is True
    with state.sessions() as db:
        assert db.get(MemoryEventBatch, "other-event").candidates == "[]"


def test_receipt_kind_collision_cannot_expose_or_change_normal_memory_batch(state):
    with state.sessions.begin() as db:
        db.add(
            MemoryEventBatch(
                identity="data-transfer-commit:collision",
                subject_user_id="a",
                envelope='{"kind":"other"}',
                candidates="[]",
            )
        )
    with pytest.raises(TransferConflict, match="TRANSFER_RECEIPT_INVALID"):
        state.repo.receipt("a", "collision")
    assert state.repo.receipt("b", "collision") is None
    with state.sessions() as db:
        assert db.get(MemoryEventBatch, "data-transfer-commit:collision").candidates == "[]"


def test_real_chroma_lists_all_pages_including_embeddings_and_deletes_only_owner(state, monkeypatch):
    monkeypatch.setattr(stores, "_USER_RECORD_PAGE_SIZE", 2)
    store = stores.ChromaVectorStore(
        {
            "vector_store_path": str(state.tmp_path / "real-vectors"),
            "embedding_model": {"api_key": "test-no-network"},
        }
    )
    identities = [f"vector-{index}" for index in range(5)]
    try:
        store.collection.add(
            ids=identities + ["other"],
            documents=["事实"] * 6,
            metadatas=[{"user_id": "a"}] * 5 + [{"user_id": "b"}],
            embeddings=[[1.0, 0.25]] * 6,
        )
        snapshot = store.list_user_documents("a")
        assert {row["id"] for row in snapshot} == set(identities)
        assert all(row["embedding"] == [1.0, 0.25] and row["content"] == "事实" for row in snapshot)
        assert store.delete_user_records_strict("a") == 5
        assert store.list_user_documents("a") == []
        assert [row["id"] for row in store.list_user_documents("b")] == ["other"]
        docs = [stores.Document(row["content"], row["metadata"], id=row["id"]) for row in snapshot]
        store.upsert_documents(docs, identities, embeddings=[row["embedding"] for row in snapshot])
        assert len(store.list_user_documents("a")) == 5
    finally:
        store.close()
