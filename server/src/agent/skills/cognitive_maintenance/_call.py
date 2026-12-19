"""通话维护的内部实现，保留批次冻结及进度提交规则。"""

from __future__ import annotations

import asyncio
import json
import logging
import re
from dataclasses import replace
from hashlib import sha256

from src.agent.memory import Memory
from src.agent.memory.contracts import ProfileHistory
from src.agent.skills.cognitive.call_settlement import render_call_turns
from src.agent.skills.contracts import SkillInvocation
from src.domain.call import CallFinalSnapshot
from src.domain.call.contracts import CallMaintenanceSnapshot
from src.infrastructure.persistence.call_maintenance import CallMaintenanceBatch
from src.utils.owned_operation import complete_owned

from ._parallel import parallel_results
from ._profile import apply_frozen_profile, propose_profile


class _WorkingConversation:
    def __init__(self, snapshot) -> None:
        self._snapshot = snapshot

    def read(self):
        return self._snapshot


class _CallMaintenance:
    def __init__(self, memory: Memory, batches=None) -> None:
        self._memory = memory
        self._batches = batches

    async def maintain(
        self,
        invocation: SkillInvocation,
        snapshot: CallFinalSnapshot | CallMaintenanceSnapshot,
        *,
        current_profile: str,
        settlement_input_digest: str,
    ) -> tuple[int, str | None]:
        """读取或冻结指定通话范围的画像提案。"""
        turns = tuple(turn for turn in snapshot.completed_turns if turn.turn_seq > snapshot.maintenance_turn_seq)
        lines = render_call_turns(snapshot, after_turn_seq=snapshot.maintenance_turn_seq)
        if not lines or not turns:
            return snapshot.maintenance_turn_seq, None
        maintenance_id = _maintenance_id(snapshot, turns[-1].turn_seq)
        frozen = None
        if self._batches is not None:
            frozen = await complete_owned(
                asyncio.to_thread(
                    self._batches.load,
                    call_id=_call_id(snapshot),
                    user_id=invocation.require_user_id(),
                    character_id=invocation.character_id,
                    previous_turn_seq=snapshot.maintenance_turn_seq,
                    target_turn_seq=turns[-1].turn_seq,
                )
            )
            if frozen is not None and frozen.settlement_input_digest != settlement_input_digest:
                raise ValueError("SETTLEMENT_INPUT_CONFLICT")
        if frozen is None:
            (profile,) = await parallel_results(
                propose_profile(self._memory, invocation, current_profile, ProfileHistory("", tuple(lines))),
                cancellation=invocation.cancellation,
            )
            self._check_cancelled(invocation)
            proposed = CallMaintenanceBatch(
                maintenance_id=maintenance_id,
                call_id=_call_id(snapshot),
                user_id=invocation.require_user_id(),
                character_id=invocation.character_id,
                previous_turn_seq=snapshot.maintenance_turn_seq,
                target_turn_seq=turns[-1].turn_seq,
                settlement_input_digest=settlement_input_digest,
                candidates=(),
                proposed_profile=profile,
                status="frozen",
            )
            frozen = (
                await complete_owned(asyncio.to_thread(self._batches.create_or_load, proposed))
                if self._batches is not None
                else proposed
            )
        return turns[-1].turn_seq, frozen.proposed_profile

    async def maintain_window(self, invocation, context, snapshot, *, compaction) -> bool:
        """Maintain and compact one settled prefix without shared interaction state."""
        profile_updates: list[bool] = []
        for attempt in range(2):
            try:
                await self._maintain_window_once(invocation, context, snapshot, compaction, profile_updates)
                return any(profile_updates)
            except Exception:
                logging.getLogger(__name__).warning(
                    "Call threshold maintenance failed call_id=%s attempt=%s", snapshot.call_id, attempt + 1
                )
                if attempt:
                    raise
        raise AssertionError("通话阈值维护没有完成")

    async def _maintain_window_once(self, invocation, context, snapshot, compaction, profile_updates):
        self._check_cancelled(invocation)
        call_id = snapshot.call_id
        window = context.conversation.read_working()
        bounded = _WorkingConversation(window)
        if not compaction.requires_compaction(bounded):
            return
        planned = compaction.planned_covered_entries(bounded)
        covered = {entry.entry_id for entry in planned}
        covered_turns = {_entry_turn(entry.entry_id) for entry in window.entries if entry.entry_id in covered}
        covered_turns.discard(None)
        settled = {turn.turn_seq for turn in snapshot.completed_turns}
        if not covered_turns.issubset(settled):
            return
        partial = {_entry_turn(entry.entry_id) for entry in window.entries if entry.entry_id not in covered}
        whole = covered_turns - partial
        progress = context.conversation.read_call_maintenance_progress()
        # Never advance over an earlier turn split by the compaction boundary.
        boundary = min((seq for seq in partial if seq is not None), default=float("inf"))
        target = max((seq for seq in whole if seq < boundary), default=progress)
        # A merged reply belongs to the whole batch; never compact half of it.
        crossing = [
            turn.turn_seq
            for turn in snapshot.completed_turns
            if turn.turn_seq <= target and turn.reply_turn_seq is not None and turn.reply_turn_seq > target
        ]
        if crossing:
            target = min(crossing) - 1
        safe_ids = tuple(
            entry.entry_id
            for entry in window.entries
            if (turn_seq := _entry_turn(entry.entry_id)) is not None and turn_seq <= target
        )
        if not safe_ids:
            return
        result = await compaction.compact_prefix(bounded, safe_ids, call=invocation.model_call)
        maintenance = CallMaintenanceSnapshot(
            call_id,
            tuple(turn for turn in snapshot.completed_turns if turn.turn_seq <= target),
            progress,
        )
        digest = _maintenance_digest(maintenance)
        await self._apply_pending(invocation, context, maintenance, digest, profile_updates)
        self._check_cancelled(invocation)
        await context.conversation.compact(result)

    @staticmethod
    def _read_progress(context):
        return context.conversation.read_call_maintenance_progress()

    async def _apply_pending(self, invocation, context, snapshot, digest, profile_updates: list[bool]) -> None:
        self._check_cancelled(invocation)
        previous = snapshot.maintenance_turn_seq
        target = snapshot.completed_turns[-1].turn_seq if snapshot.completed_turns else previous
        if target <= self._read_progress(context):
            return
        turn_seq, profile = await self.maintain(
            invocation,
            snapshot,
            current_profile=context.user.read().profile.description,
            settlement_input_digest=digest,
        )
        self._check_cancelled(invocation)
        profile_updates.append(await apply_frozen_profile(self._memory, invocation, context.user, profile))
        self._check_cancelled(invocation)
        if self._batches is not None:
            maintenance_id = _maintenance_id(snapshot, turn_seq)
            await complete_owned(asyncio.to_thread(self._batches.mark_completed, maintenance_id))
        if not context.conversation.advance_call_maintenance_progress(expected=previous, new=turn_seq):
            raise RuntimeError("call maintenance progress conflict")

    async def maintain_ending(self, invocation, context, snapshot):
        """Finish an interrupted threshold batch before processing the final tail."""
        call_id = _call_id(snapshot)
        settlement_input_digest = _maintenance_digest(snapshot)
        progress = self._read_progress(context)
        pending = None
        if self._batches is not None:
            batches = await complete_owned(
                asyncio.to_thread(
                    self._batches.list_for_call,
                    call_id=call_id,
                    user_id=invocation.require_user_id(),
                    character_id=invocation.character_id,
                )
            )
            for batch in batches:
                if batch.previous_turn_seq != progress or batch.settlement_input_digest == settlement_input_digest:
                    continue
                bounded = CallMaintenanceSnapshot(
                    call_id,
                    tuple(t for t in snapshot.completed_turns if t.turn_seq <= batch.target_turn_seq),
                    progress,
                )
                digest = _maintenance_digest(bounded)
                if digest != batch.settlement_input_digest:
                    raise ValueError("SETTLEMENT_INPUT_CONFLICT")
                pending = (bounded, digest)
                break
        profile_updates: list[bool] = []
        if pending is not None:
            bounded, digest = pending
            await self._apply_pending(invocation, context, bounded, digest, profile_updates)
        bounded = replace(snapshot, maintenance_turn_seq=self._read_progress(context))
        await self._apply_pending(invocation, context, bounded, _maintenance_digest(bounded), profile_updates)
        return any(profile_updates)

    @staticmethod
    def _check_cancelled(invocation):
        if invocation.cancellation.is_cancelled:
            raise asyncio.CancelledError


def _call_id(snapshot):
    return snapshot.call_id if isinstance(snapshot, CallMaintenanceSnapshot) else snapshot.terminal.call_id


def _maintenance_id(snapshot: CallMaintenanceSnapshot | CallFinalSnapshot, target: int) -> str:
    identity = f"call:{_call_id(snapshot)}:{snapshot.maintenance_turn_seq}:{target}"
    return "call-maint-v1-" + sha256(identity.encode("utf-8")).hexdigest()


def _entry_turn(entry_id):
    match = re.fullmatch(r"call-turn-(\d+)-(?:user|agent-[\w-]+)", entry_id)
    return int(match.group(1)) if match else None


def _maintenance_digest(snapshot: CallMaintenanceSnapshot | CallFinalSnapshot) -> str:
    payload = [
        str(_call_id(snapshot)),
        snapshot.maintenance_turn_seq,
        [
            [
                turn.turn_seq,
                turn.user_semantic,
                turn.reply_status.value,
                turn.formal_agent_text,
                turn.reply_turn_seq,
                turn.confirmed_agent_text,
            ]
            for turn in snapshot.completed_turns
        ],
    ]
    if isinstance(snapshot, CallFinalSnapshot):
        payload.append(
            [
                [s.response_id, s.segment_index, s.turn_seq, s.anchor_turn_seq, s.text]
                for s in snapshot.confirmed_segments
            ]
        )
    return sha256(json.dumps(payload, ensure_ascii=False, separators=(",", ":")).encode("utf-8")).hexdigest()
