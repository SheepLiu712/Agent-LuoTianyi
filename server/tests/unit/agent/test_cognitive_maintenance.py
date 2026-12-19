from __future__ import annotations

import asyncio
from datetime import datetime, timedelta
from types import SimpleNamespace

import pytest
from support.maintenance import ProfileMemory, make_maintenance
from support.skill_support import invocation

import src.domain.agent as d
from src.agent.context import (
    ConversationCompaction,
    ConversationEntry,
    ConversationSnapshot,
    ConversationSummary,
    TextContent,
    UserContextSnapshot,
    UserProfile,
)
from src.agent.skills.cognitive_maintenance import MaintenanceRequest
from src.domain.agent.maintenance import (
    MaintenanceReason,
    MaintenanceStatus,
)
from src.infrastructure.persistence.cognitive_maintenance import CognitiveMaintenanceBatch


def entry(number: int) -> ConversationEntry:
    return ConversationEntry(
        f"e{number}",
        datetime(2026, 10, 9) + timedelta(seconds=number),
        "user" if number % 2 else "agent",
        TextContent(f"消息{number}"),
    )


class Conversation:
    def __init__(self, entries=(), progress=None, *, cas=True):
        self.snapshot = ConversationSnapshot(ConversationSummary("旧总结"), tuple(entries))
        self.progress = progress
        self.cas = cas
        self.compactions = []
        self.batch = None

    def read(self):
        return self.snapshot

    async def read_maintenance_progress(self):
        return self.progress

    async def advance_maintenance_progress(self, *, expected_entry_id, new_entry_id):
        if not self.cas or self.progress != expected_entry_id:
            return False
        self.progress = new_entry_id
        return True

    async def compact(self, value, *, call):
        self.compactions.append(value)

    async def load_cognitive_maintenance_batch(self, *, previous_progress):
        if self.batch is not None and self.batch.previous_entry_id == previous_progress:
            return self.batch
        return None

    async def create_or_load_cognitive_maintenance_batch(self, *, previous_progress, draft):
        if self.batch is None:
            self.batch = CognitiveMaintenanceBatch(
                maintenance_id="frozen-batch",
                user_id="u",
                character_id="luotianyi",
                previous_progress_key=previous_progress or "<origin>",
                previous_entry_id=previous_progress,
                target_entry_id=draft.target_entry_id,
                covered_entry_ids=draft.covered_entry_ids,
                maintained_entry_ids=draft.maintained_entry_ids,
                candidates=draft.candidates,
                proposed_profile=draft.proposed_profile,
                input_digest=draft.input_digest,
                compaction_previous_summary=draft.compaction_previous_summary,
                compaction_covered_entry_ids=draft.compaction_covered_entry_ids,
                compaction_summary=draft.compaction_summary,
                compaction_expected_count=draft.compaction_expected_count,
                created_at=datetime.now(),
            )
        return self.batch

    async def commit_cognitive_maintenance(self, *, compaction, expected_progress, new_progress, maintenance_id=None):
        if not self.cas or self.progress != expected_progress:
            return False
        if compaction is not None:
            self.compactions.append(compaction)
        self.progress = new_progress
        return True


class User:
    def __init__(self, profile="旧画像", *, fail=False):
        self.snapshot = UserContextSnapshot(profile=UserProfile(profile))
        self.fail = fail
        self.updates = []

    def read(self):
        return self.snapshot

    async def refresh_profile(self, profile):
        if self.fail:
            raise RuntimeError("profile failed")
        self.updates.append(profile)
        self.snapshot = UserContextSnapshot(profile=UserProfile(profile.description))


class Compaction:
    def __init__(self, *, required=False, keep=2, fail=False):
        self.required = required
        self.keep = keep
        self.fail = fail
        self.model_calls = 0

    def requires_compaction(self, conversation):
        return self.required

    def planned_covered_entries(self, conversation):
        snapshot = conversation.read()
        return snapshot.entries[: -self.keep] if self.keep else snapshot.entries

    async def compact(self, conversation, *, call):
        self.model_calls += 1
        if self.fail:
            raise RuntimeError("compaction failed")
        snapshot = conversation.read()
        covered = snapshot.entries[: -self.keep] if self.keep else snapshot.entries
        return ConversationCompaction(
            snapshot.summary,
            tuple(item.entry_id for item in covered),
            ConversationSummary("新总结"),
        )


def context(entries=(), progress=None, *, cas=True, profile_fail=False):
    return SimpleNamespace(
        conversation=Conversation(entries, progress, cas=cas),
        user=User(fail=profile_fail),
    )


def skill(memory=None, compaction=None):
    return make_maintenance(
        memory=memory or ProfileMemory(),
        compaction=compaction or Compaction(),
    )


@pytest.mark.asyncio
async def test_below_threshold_has_zero_model_and_persistent_side_effects():
    memory, compaction = ProfileMemory(), Compaction(required=False)
    ctx = context((entry(1),))
    report = await skill(memory, compaction).maintain(
        invocation(), request=MaintenanceRequest(reason=MaintenanceReason.COMPACTION_THRESHOLD, context=ctx)
    )

    assert report.status is MaintenanceStatus.SKIPPED
    assert memory.profile_inputs == memory.commits == []
    assert compaction.model_calls == 0
    assert ctx.conversation.progress is None


@pytest.mark.asyncio
async def test_threshold_maintains_only_covered_prefix_after_marker_then_compacts():
    memory, compaction = ProfileMemory(), Compaction(required=True, keep=2)
    ctx = context(tuple(entry(index) for index in range(1, 7)), progress="e2")
    report = await skill(memory, compaction).maintain(
        invocation(), request=MaintenanceRequest(reason=MaintenanceReason.COMPACTION_THRESHOLD, context=ctx)
    )

    assert report.maintained_entry_ids == ("e3", "e4")
    assert report.covered_entry_ids == ("e1", "e2", "e3", "e4")
    assert ctx.conversation.progress == "e4"
    assert len(ctx.conversation.compactions) == 1
    assert "消息5" not in "\n".join(memory.profile_inputs[0].recent_conversation)


@pytest.mark.asyncio
async def test_marker_outside_current_window_treats_window_as_new():
    ctx = context((entry(3), entry(4)), progress="e2")
    report = await skill().maintain(
        invocation(), request=MaintenanceRequest(reason=MaintenanceReason.INTERACTION_ENDING, context=ctx)
    )
    assert report.maintained_entry_ids == ("e3", "e4")
    assert ctx.conversation.progress == "e4"


@pytest.mark.asyncio
async def test_ending_maintains_short_dialogue_without_forced_compaction():
    memory, compaction = ProfileMemory(), Compaction(required=False)
    ctx = context((entry(1), entry(2)))
    report = await skill(memory, compaction).maintain(
        invocation(), request=MaintenanceRequest(reason=MaintenanceReason.INTERACTION_ENDING, context=ctx)
    )
    assert report.status is MaintenanceStatus.COMPLETED
    assert report.compacted is False
    assert compaction.model_calls == 0
    assert ctx.conversation.progress == "e2"


@pytest.mark.asyncio
async def test_ending_with_no_new_entries_has_no_models_or_writes():
    memory = ProfileMemory()
    ctx = context((entry(1), entry(2)), progress="e2")
    report = await skill(memory).maintain(
        invocation(), request=MaintenanceRequest(reason=MaintenanceReason.INTERACTION_ENDING, context=ctx)
    )
    assert report.status is MaintenanceStatus.SKIPPED
    assert memory.profile_inputs == memory.commits == []


@pytest.mark.asyncio
@pytest.mark.parametrize("failure", ["commit", "refresh", "compaction"])
async def test_failure_does_not_advance_progress(failure):
    memory = ProfileMemory(failures=int(failure == "commit"))
    compaction = Compaction(required=True, keep=1, fail=failure == "compaction")
    ctx = context((entry(1), entry(2)), profile_fail=failure == "refresh")
    with pytest.raises(RuntimeError):
        await skill(memory, compaction).maintain(
            invocation(), request=MaintenanceRequest(reason=MaintenanceReason.COMPACTION_THRESHOLD, context=ctx)
        )
    assert ctx.conversation.progress is None


@pytest.mark.asyncio
async def test_cas_conflict_does_not_compact_or_overwrite_progress():
    ctx = context((entry(1), entry(2)), cas=False)
    report = await skill(compaction=Compaction(required=True, keep=1)).maintain(
        invocation(), request=MaintenanceRequest(reason=MaintenanceReason.COMPACTION_THRESHOLD, context=ctx)
    )
    assert report.status is MaintenanceStatus.CONFLICT
    assert ctx.conversation.progress is None
    assert len(ctx.conversation.compactions) == 0


@pytest.mark.asyncio
async def test_retry_uses_frozen_profile_without_model_recall():
    memory, compaction = ProfileMemory(), Compaction(required=True, keep=0)
    ctx = context((entry(1), entry(2)), cas=False)
    first = await skill(memory, compaction).maintain(
        invocation(), request=MaintenanceRequest(reason=MaintenanceReason.COMPACTION_THRESHOLD, context=ctx)
    )
    assert first.status is MaintenanceStatus.CONFLICT
    assert len(memory.profile_inputs) == 1
    assert ctx.conversation.batch.candidates == []
    frozen_profile = ctx.conversation.batch.proposed_profile
    memory.proposal = "已改变的画像"
    ctx.conversation.cas = True
    second = await skill(memory, compaction).maintain(
        invocation(), request=MaintenanceRequest(reason=MaintenanceReason.COMPACTION_THRESHOLD, context=ctx)
    )
    assert second.status is MaintenanceStatus.COMPLETED
    assert len(memory.profile_inputs) == 1
    assert first.profile_updated is True
    assert second.profile_updated is False
    assert [item.description for item in memory.commits] == [frozen_profile, frozen_profile]
    assert ctx.user.read().profile.description == frozen_profile


@pytest.mark.asyncio
async def test_empty_profile_proposal_preserves_profile_and_is_reused():
    memory = ProfileMemory(proposal=None)
    ctx = context((entry(1),), cas=False)
    await skill(memory).maintain(
        invocation(), request=MaintenanceRequest(reason=MaintenanceReason.INTERACTION_ENDING, context=ctx)
    )
    assert ctx.conversation.batch.candidates == []
    ctx.conversation.cas = True
    await skill(memory).maintain(
        invocation(), request=MaintenanceRequest(reason=MaintenanceReason.INTERACTION_ENDING, context=ctx)
    )
    assert len(memory.profile_inputs) == 1
    assert memory.commits == []
    assert ctx.user.read().profile.description == "旧画像"


@pytest.mark.asyncio
async def test_cancellation_before_progress_does_not_advance_marker():
    token_invocation = invocation()
    ctx = context((entry(1),))
    memory = ProfileMemory()

    commit = memory.commit_user_profile

    async def cancel_after_commit(*args):
        result = await commit(*args)
        token_invocation.cancellation.cancel(d.CancellationReason.NO_LONGER_NEEDED)

        return result

    memory.commit_user_profile = cancel_after_commit
    with pytest.raises(asyncio.CancelledError):
        await skill(memory).maintain(
            token_invocation, request=MaintenanceRequest(reason=MaintenanceReason.INTERACTION_ENDING, context=ctx)
        )
    assert ctx.conversation.progress is None


@pytest.mark.asyncio
async def test_summary_and_profile_start_together_before_freezing_batch():
    started = {name: asyncio.Event() for name in ("summary", "profile")}
    release = asyncio.Event()

    class ParallelCompaction(Compaction):
        async def compact(self, conversation, *, call):
            started["summary"].set()
            await release.wait()
            return await super().compact(conversation, call=call)

    class ParallelMemory(ProfileMemory):
        async def propose_user_profile(self, *args, call):
            started["profile"].set()
            await release.wait()
            return await super().propose_user_profile(*args, call=call)

    memory = ParallelMemory()
    ctx = context((entry(1), entry(2), entry(3)))
    task = asyncio.create_task(
        skill(memory, ParallelCompaction(required=True, keep=1)).maintain(
            invocation(), request=MaintenanceRequest(reason=MaintenanceReason.COMPACTION_THRESHOLD, context=ctx)
        )
    )
    try:
        await asyncio.wait_for(asyncio.gather(*(event.wait() for event in started.values())), 1)
        assert ctx.conversation.batch is None
        assert memory.commits == []
    finally:
        release.set()
        result = await task
    assert result.maintained_entry_ids == ("e1", "e2")
    assert "消息3" not in "\n".join(memory.profile_inputs[0].recent_conversation)
    assert ctx.conversation.progress == "e2"


@pytest.mark.asyncio
@pytest.mark.parametrize("failure", ["summary", "profile", "cancel"])
async def test_parallel_generation_failure_drains_siblings_without_freezing(failure):
    started = {name: asyncio.Event() for name in ("summary", "profile")}
    finished = set()
    cleanup_started, cleanup_release = asyncio.Event(), asyncio.Event()

    async def generate(name):
        started[name].set()
        try:
            await asyncio.gather(*(event.wait() for event in started.values()))
            if failure == name:
                raise RuntimeError(name)
            await asyncio.Event().wait()
        finally:
            if name != failure:
                cleanup_started.set()
                await cleanup_release.wait()
            finished.add(name)

    class FailingCompaction(Compaction):
        async def compact(self, conversation, *, call):
            return await generate("summary")

    class FailingMemory(ProfileMemory):
        async def propose_user_profile(self, *args, call):
            return await generate("profile")

    memory = FailingMemory()
    ctx = context((entry(1), entry(2)))
    task = asyncio.create_task(
        skill(memory, FailingCompaction(required=True, keep=0)).maintain(
            invocation(), request=MaintenanceRequest(reason=MaintenanceReason.INTERACTION_ENDING, context=ctx)
        )
    )
    try:
        await asyncio.wait_for(asyncio.gather(*(event.wait() for event in started.values())), 1)
        if failure == "cancel":
            task.cancel()
        await asyncio.wait_for(cleanup_started.wait(), 1)
        assert not task.done()
        if failure == "cancel":
            task.cancel()
            await asyncio.sleep(0)
            assert not task.done()
    finally:
        cleanup_release.set()
        with pytest.raises(asyncio.CancelledError if failure == "cancel" else RuntimeError):
            await task
    assert finished == set(started)
    assert ctx.conversation.batch is None and ctx.conversation.progress is None
    assert memory.commits == [] and ctx.user.updates == []
