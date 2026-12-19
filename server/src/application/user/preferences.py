"""偏好用例。提交和查询不依赖在线 Stage，只有已确认变更才刷新交互。"""

import asyncio
import hashlib
import json
import time
from collections import Counter

from src.agent.preference_review import check_platform
from src.domain.model_call import ModelCall
from src.domain.preferences import CHARACTER, ORDINARY, ReviewError, candidates
from src.utils.logger import get_logger

logger = get_logger(__name__)
MESSAGES = {
    "BLOCKED": "本次内容未通过审核，未保存任何修改",
    "TEMPORARY": "服务暂时不可用，未保存",
    "CONFIGURATION": "审核服务配置异常，未保存",
    "INVALID_RESULT": "审核结果不完整，未保存",
    "CONFLICT": "设置已变化，请重新读取并核对草稿",
    "REUSED": "请求编号已用于其他操作",
    "PROCESSING": "正在处理，请查询本次结果",
    "UNAVAILABLE": "无法确认本次结果，请重新读取生效值",
    "INVALID": "请只提交有变化的非空内容",
    "CLEARED": "已清除",
    "STORAGE": "保存失败，请稍后重试",
    "FAILED": "审核失败，未保存",
}


def notice(call, code, fields=()):
    return dict(
        source="system",
        code=code,
        message=MESSAGES[code],
        fields=list(fields),
        retryable=code == "TEMPORARY",
        trace_id=call.trace_id,
    )


class PreferencesService:
    def __init__(self, store, reviewer, refresh):
        self.store = store
        self.reviewer = reviewer
        self.refresh = refresh
        self.worker = None

    async def read(self, uid):
        return (await asyncio.to_thread(self.store.read, uid)).snapshot()

    async def result(self, uid, rid):
        result = await asyncio.to_thread(self.store.result, uid, rid)
        return result or dict(notice(ModelCall.task(uid), "UNAVAILABLE"), request_id=rid)

    async def submit(self, uid, rid, base, *, changes=None, target=None):
        call = ModelCall.task(uid)
        initial = dict(notice(call, "PROCESSING"), request_id=rid)
        fingerprint = hashlib.sha256(json.dumps([base, changes, target], sort_keys=True).encode()).hexdigest()
        state, prior = await asyncio.to_thread(self.store.reserve, uid, rid, fingerprint, initial)
        if state is None:
            return prior or dict(notice(call, "REUSED"), request_id=rid)
        conflict = dict(notice(call, "CONFLICT"), request_id=rid)
        result = await self._decide(call, state, base, changes, target)
        result["request_id"] = rid
        try:
            committed = await asyncio.to_thread(
                self.store.finish, uid, rid, base, state if "effective" in result else None, result, conflict
            )
        except ReviewError as error:
            logger.error("偏好提交失败 trace=%s code=%s", call.trace_id, error.code)
            failed = dict(notice(call, error.code), request_id=rid)
            committed = await asyncio.to_thread(self.store.finish, uid, rid, base, None, failed, conflict)
        if "effective" in committed:
            await self._refresh(uid, call.trace_id)
        return committed

    async def _decide(self, call, state, base, changes, target):
        if base != state.revision:
            return notice(call, "CONFLICT")
        if target:
            state.set_value(target, None)
            state.advance()
            return dict(
                notice(call, "CLEARED"),
                **state.snapshot(),
                agreement_change="released" if target == "agreement" else "unchanged",
            )
        if not changes or any(
            len(v) > 500 or not v.strip() or v == state.effective.get("agreement" if k == "proposal" else k)
            for k, v in changes.items()
        ):
            return notice(call, "INVALID")
        try:
            verdict = await self.review(call, state, changes)
        except ReviewError as error:
            return notice(call, error.code, error.fields)
        event = state.apply(changes, verdict.decisions, verdict.exit_old, call.trace_id)
        state.advance()
        return dict(
            source="tianyi",
            trace_id=call.trace_id,
            decisions=verdict.decisions,
            message=verdict.message,
            agreement_change=event,
            **state.snapshot(),
        )

    async def _refresh(self, uid, trace):
        try:
            await self.refresh(uid, CHARACTER)
        except Exception as error:
            logger.error("偏好已提交，交互刷新失败 trace=%s type=%s", trace, type(error).__name__)

    async def review(self, call, state, changes):
        start = time.monotonic()
        try:
            check_platform(changes)
            return await asyncio.wait_for(self._attempt(call, state, changes, start), timeout=30)
        except asyncio.TimeoutError:
            logger.warning("偏好审核超时 trace=%s", call.trace_id)
            raise ReviewError("TEMPORARY") from None
        except ReviewError as error:
            logger.warning("偏好审核终止 trace=%s code=%s", call.trace_id, error.code)
            raise
        except Exception as error:
            logger.error("偏好审核失败 trace=%s type=%s", call.trace_id, type(error).__name__)
            raise ReviewError("FAILED") from None

    async def _attempt(self, call, state, changes, start):
        summary = await asyncio.to_thread(self.store.summary, call.user_id)
        for attempt in range(1, 4):
            try:
                return await self.reviewer.judge(call, state.effective, changes, summary)
            except (ReviewError, TimeoutError, ConnectionError, asyncio.TimeoutError) as error:
                if isinstance(error, ReviewError) and error.code != "TEMPORARY":
                    raise
                if attempt == 3:
                    raise ReviewError("TEMPORARY") from None
                await asyncio.sleep(0.25 * attempt)
            finally:
                logger.info(
                    "偏好审核 trace=%s attempt=%d elapsed=%.3f", call.trace_id, attempt, time.monotonic() - start
                )

    async def _candidate(self, uid, state, key, value):
        if len(value) > 500:
            return "rejected"
        try:
            result = await self.review(ModelCall.task(uid), state, {key: value})
            return result.decisions[key]
        except ReviewError as error:
            return error.code

    async def prepare_import(self, uid, payload, mode):
        state = await asyncio.to_thread(self.store.read, uid)
        incoming = candidates(payload["profile"]["preferences"])
        updates = {}
        if mode == "replace":
            for key in ORDINARY:
                if key not in incoming:
                    state.set_value(key, None)
        for key in ORDINARY:
            if mode == "merge" and state.effective[key]:
                continue
            if key in incoming:
                outcome = await self._candidate(uid, state, key, incoming[key])
                if outcome != "accepted":
                    label = "称呼" if key == "address" else "表达习惯"
                    payload.setdefault("warnings", []).append(f"{label}未采用（{outcome}）")
                    continue
                updates[key] = incoming[key]
            elif mode == "replace":
                updates[key] = None
            state.set_value(key, updates.get(key, state.effective[key]))
        return state.revision, updates

    def start(self):
        self.worker = asyncio.create_task(self._maintenance())

    async def close(self):
        if self.worker:
            self.worker.cancel()
            await asyncio.gather(self.worker, return_exceptions=True)

    async def _maintenance(self):
        while True:
            await self.migrate()
            await asyncio.sleep(3600)

    async def migrate(self):
        counts = Counter()
        for uid in await asyncio.to_thread(self.store.accounts):
            state, damaged = await asyncio.to_thread(self.store.isolate, uid)
            counts["damaged"] += int(damaged)
            for key, value in list(state.pending.items()):
                counts["candidates"] += 1
                outcome = await self._candidate(uid, state, key, value)
                if not await asyncio.to_thread(self.store.complete_candidate, uid, state, key, outcome):
                    counts["superseded"] += 1
                    break
                counts[outcome] += 1
                if outcome == "accepted":
                    await self._refresh(uid, "migration")
        logger.info("偏好迁移统计 %s", dict(counts))
        return counts
