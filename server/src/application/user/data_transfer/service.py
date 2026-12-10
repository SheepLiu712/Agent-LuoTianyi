"""本人迁移用例：校验预览、暂停交互、备份、事务恢复。"""

from __future__ import annotations

import asyncio

from src.infrastructure.data_transfer import (
    TransferFormatError,
    decode_import,
    encode_archive,
    render_readable,
)
from src.utils.logger import get_logger
from src.utils.owned_operation import complete_owned

from .identity import bind_import

logger = get_logger("application.user.data_transfer")


class DataTransferError(TransferFormatError):
    def __init__(self, code, *, backup_id, committed, failed_phase):
        super().__init__(code)
        self.backup_id = backup_id
        self.committed = committed
        self.failed_phase = failed_phase


class TransferCommitError(RuntimeError):
    def __init__(self, code, *, backup_id=None, rollback_error=None):
        self.code = code
        self.backup_id = backup_id
        self.rollback_error = rollback_error
        super().__init__(code)


class UserDataTransferService:
    def __init__(self, *, repository, projections, vectors, interactions, redis, workspace, characters):
        self._repository = repository
        self._projections = projections
        self._vectors = vectors
        self._interactions = interactions
        self._redis = redis
        self._workspace = workspace
        self._characters = tuple(characters)
        self._busy = set()
        self._cleanup_task = None
        self._cleanup_stop = asyncio.Event()

    async def start(self, *, cleanup_interval=60):
        if self._cleanup_task is not None:
            raise RuntimeError("TRANSFER_CLEANUP_ALREADY_STARTED")
        await asyncio.to_thread(self._workspace.cleanup_expired)
        self._cleanup_stop.clear()
        self._cleanup_task = asyncio.create_task(self._cleanup_loop(cleanup_interval))

    async def _cleanup_loop(self, interval):
        try:
            while not self._cleanup_stop.is_set():
                try:
                    await asyncio.wait_for(self._cleanup_stop.wait(), timeout=interval)
                except asyncio.TimeoutError:
                    await asyncio.to_thread(self._workspace.cleanup_expired)
        except Exception:
            logger.exception("迁移预览文件回收失败")
            raise

    async def close(self):
        if self._cleanup_task is not None:
            self._cleanup_stop.set()
            await self._cleanup_task
            self._cleanup_task = None

    async def export(self, user_id, *, scope="all", format="zip", file_backed=False):
        self._validate_scope(scope)
        if format not in {"zip", "markdown", "txt"}:
            raise ValueError("UNSUPPORTED_EXPORT_FORMAT")
        return await complete_owned(self._export_owned(user_id, scope, format, file_backed))

    async def _export_owned(self, user_id, scope, format, file_backed):
        self._claim(user_id)
        token = None
        try:
            token = await self._interactions.begin_user_data_transfer(user_id)
            payload, files = await self._snapshot(user_id, scope)
            data = (
                await asyncio.to_thread(encode_archive, payload, files, file_backed=file_backed)
                if format == "zip"
                else await asyncio.to_thread(render_readable, payload, format)
            )
            return data
        finally:
            if token is not None:
                await self._interactions.end_user_data_reset(user_id, token)
            self._busy.discard(user_id)

    async def preview(self, user_id, data, *, scope="all"):
        return await complete_owned(self._preview_owned(user_id, data, scope))

    async def _preview_owned(self, user_id, data, scope):
        self._validate_scope(scope)
        payload, files = await asyncio.to_thread(decode_import, data, scope=scope)
        # 完整语义校验在任何写入之前进行；不触碰聊天生命周期。
        bound = bind_import(payload, files, user_id, self._characters)
        identity = await asyncio.to_thread(
            self._workspace.put,
            "previews",
            user_id,
            data,
            {"scope": scope},
        )
        return {
            "preview_id": identity,
            "scope": payload["scope"],
            "counts": self._counts(bound),
            "warnings": payload.get("warnings", []),
        }

    async def commit(self, user_id, preview_id, *, mode="merge", confirm_replace=False):
        if mode not in {"merge", "replace"}:
            raise ValueError("INVALID_IMPORT_MODE")
        if mode == "replace" and not confirm_replace:
            raise ValueError("REPLACE_CONFIRMATION_REQUIRED")
        return await complete_owned(self._commit_owned(user_id, preview_id, mode))

    async def _commit_owned(self, user_id, preview_id, mode):
        self._claim(user_id)
        token = None
        data = None
        try:
            previous = await self._previous_result(user_id, preview_id)
            if previous is not None and previous.get("committed"):
                return previous
            data, info = await asyncio.to_thread(self._workspace.get, "previews", preview_id, user_id)
            payload, files = await self._decode_preview(data, info["scope"], previous)
            if previous is not None:
                return previous
            bound = bind_import(payload, files, user_id, self._characters)
            token = await self._interactions.begin_user_data_transfer(user_id)
            backup_id = await self._backup(user_id, bound["scope"]) if mode == "replace" else None
            # 破坏性写入前先持久化备份位置；失败或响应丢失仍能由同预览取回。
            pending = {"success": False, "committed": False, "failed_phase": "commit", "backup_id": backup_id}
            try:
                await asyncio.to_thread(self._workspace.save_result, preview_id, user_id, pending)
            except OSError as error:
                logger.exception(
                    "data transfer receipt unavailable: preview_id=%s mode=%s backup_id=%s",
                    preview_id,
                    mode,
                    backup_id,
                )
                raise TransferCommitError("TRANSFER_RECEIPT_UNAVAILABLE", backup_id=backup_id) from error
            try:
                result = await self._apply(user_id, bound, mode, backup_id, preview_id)
            except Exception as error:
                # 回执只保留类型名；原始异常链必须在此留档，否则无法定位提交失败根因。
                logger.exception(
                    "data transfer commit failed: preview_id=%s mode=%s backup_id=%s rollback_error=%s",
                    preview_id,
                    mode,
                    backup_id,
                    getattr(error, "rollback_error", None),
                )
                pending.update(error=type(error).__name__, rollback_error=getattr(error, "rollback_error", None))
                await self._cache_result(user_id, preview_id, pending)
                return pending
            await self._cache_result(user_id, preview_id, result)
            return result
        finally:
            if data is not None:
                data.close()
            if token is not None:
                await self._interactions.end_user_data_reset(user_id, token)
            self._busy.discard(user_id)

    @staticmethod
    async def _decode_preview(data, scope, previous):
        try:
            return await asyncio.to_thread(decode_import, data, scope=scope)
        except TransferFormatError as error:
            if previous and previous.get("committed") is False and previous.get("backup_id"):
                raise DataTransferError(
                    str(error),
                    backup_id=previous["backup_id"],
                    committed=previous["committed"],
                    failed_phase=previous.get("failed_phase"),
                ) from error
            raise

    async def _previous_result(self, user_id, preview_id):
        authoritative = await asyncio.to_thread(self._repository.receipt, user_id, preview_id)
        try:
            cached = await asyncio.to_thread(self._workspace.result, preview_id, user_id)
        except (OSError, ValueError):
            if authoritative is None:
                raise
            cached = None
        if authoritative is not None:
            # 文件缓存只能补充提示，提交状态始终服从 SQL 事务回执。
            warnings = [*authoritative.get("warnings", []), *(cached or {}).get("warnings", [])]
            authoritative["warnings"] = list(dict.fromkeys(warnings))
        result = authoritative if authoritative is not None else cached
        if result is not None:
            result.pop("extraction", None)
            if "warnings" in result:
                result["warnings"] = [
                    warning for warning in result["warnings"] if not warning.startswith("最终提取状态暂未保存")
                ]
        return result

    async def _cache_result(self, user_id, preview_id, result):
        try:
            await asyncio.to_thread(self._workspace.save_result, preview_id, user_id, result)
        except OSError:
            result.setdefault("warnings", []).append("结果文件未能保存；提交状态和备份编号可通过同一预览重试查询。")

    async def _apply(self, user_id, payload, mode, backup_id, preview_id):
        plan = await self._projections.prepare(user_id, payload, mode)
        try:
            imported, skipped = await asyncio.to_thread(
                self._repository.apply,
                user_id,
                payload,
                mode=mode,
                vector_ids=plan.vector_ids,
                legacy_images=plan.legacy_images,
                publish=plan.publish,
                receipt={
                    "preview_id": preview_id,
                    "backup_id": backup_id,
                },
            )
        except BaseException as error:
            rollback_error = None
            try:
                await asyncio.to_thread(plan.rollback)
            except Exception as rollback:
                rollback_error = type(rollback).__name__
            raise TransferCommitError(
                "TRANSFER_COMMIT_FAILED",
                backup_id=backup_id,
                rollback_error=rollback_error,
            ) from error
        result = {
            "success": True,
            "committed": True,
            "failed_phase": None,
            "imported": imported,
            "skipped": skipped,
            "backup_id": backup_id,
            "warnings": list(payload.get("warnings", [])),
        }
        # SQL 已提交，缓存失效/清理失败也不能误称未提交或再次执行 replace。
        try:
            await asyncio.to_thread(self._redis.clear_user, user_id)
            await asyncio.to_thread(plan.finish)
        except Exception as error:
            result["warnings"].append(f"数据已提交，缓存刷新或旧投影清理失败：{type(error).__name__}")
            await self._save_cleanup_warning(user_id, preview_id, result)
        return result

    async def _save_cleanup_warning(self, user_id, preview_id, result):
        try:
            await asyncio.to_thread(self._repository.update_receipt_warnings, user_id, preview_id, result["warnings"])
        except Exception as error:
            logger.exception("提交后的清理告警未能写入数据库回执：preview_id=%s", preview_id)
            result["warnings"].append(f"清理告警暂未保存到数据库回执：{type(error).__name__}")

    async def _snapshot(self, user_id, scope):
        if scope in {"memory", "all"}:
            vectors = await asyncio.to_thread(self._vectors.list_user_documents, user_id)
            await asyncio.to_thread(self._repository.backfill_legacy, user_id, vectors)
        payload = await asyncio.to_thread(self._repository.snapshot, user_id, scope)
        files = await asyncio.to_thread(self._projections.export_media, user_id, payload)
        return payload, files

    async def _backup(self, user_id, scope):
        payload, files = await self._snapshot(user_id, scope)
        data = await asyncio.to_thread(encode_archive, payload, files, file_backed=True)
        identity = await asyncio.to_thread(self._workspace.put, "backups", user_id, data)
        await asyncio.to_thread(self._workspace.get, "backups", identity, user_id)
        return identity

    async def backup(self, user_id, backup_id):
        data, _ = await asyncio.to_thread(self._workspace.get, "backups", backup_id, user_id)
        return data

    def _claim(self, user_id):
        if user_id in self._busy:
            raise RuntimeError("USER_DATA_TRANSFER_IN_PROGRESS")
        self._busy.add(user_id)

    @staticmethod
    def _validate_scope(scope):
        if scope not in {"chat", "memory", "all"}:
            raise ValueError("INVALID_TRANSFER_SCOPE")

    @staticmethod
    def _counts(payload):
        return {key: len(payload[key]) for key in ("conversations", "memories", "media")}
