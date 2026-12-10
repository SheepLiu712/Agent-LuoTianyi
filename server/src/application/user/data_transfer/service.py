"""本人迁移用例：校验预览、暂停交互、备份、事务恢复。"""

from __future__ import annotations

import asyncio

from src.application.memory_migration.archive import canonical_archive_rows
from src.infrastructure.data_transfer import (
    TransferFormatError,
    decode_import,
    encode_archive,
    render_readable,
    select_scope,
)
from src.infrastructure.data_transfer._convert import convert_v1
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
    def __init__(
        self, *, repository, projections, vectors, interactions, redis, workspace, characters, memory_store=None
    ):
        self._repository = repository
        self._projections = projections
        self._vectors = vectors
        self._memory_store = memory_store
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
            await asyncio.to_thread(self._repository.require_no_pending, user_id)
            token = await self._interactions.begin_user_data_transfer(user_id)
            payload, files = await self._snapshot(user_id, scope)
            data = (
                await asyncio.to_thread(encode_archive, payload, files, file_backed=file_backed)
                if format == "zip"
                else await asyncio.to_thread(render_readable, payload, format)
            )
            return data
        finally:
            await self._release(user_id, token)

    async def preview(self, user_id, data, *, scope="all"):
        return await complete_owned(self._preview_owned(user_id, data, scope))

    async def _preview_owned(self, user_id, data, scope):
        self._validate_scope(scope)
        await asyncio.to_thread(self._repository.require_no_pending, user_id)
        bound = await self._bind_archive(data, scope, user_id)
        # 完整语义校验在任何写入之前进行；不触碰聊天生命周期。
        identity = await asyncio.to_thread(
            self._workspace.put,
            "previews",
            user_id,
            data,
            {"scope": scope},
        )
        return {
            "preview_id": identity,
            "scope": bound["scope"],
            "counts": self._counts(bound),
            "warnings": bound.get("warnings", []),
        }

    async def commit(self, user_id, preview_id, *, mode="merge", confirm_replace=False, status_only=False):
        if status_only:
            result = await self._previous_result(user_id, preview_id)
            return (
                self._public_result(result)
                if result is not None
                else {
                    "success": False,
                    "committed": False,
                    "failed_phase": "commit",
                    "backup_id": None,
                }
            )
        if mode not in {"merge", "replace"}:
            raise ValueError("INVALID_IMPORT_MODE")
        if mode == "replace" and not confirm_replace:
            raise ValueError("REPLACE_CONFIRMATION_REQUIRED")
        operation = self._commit_staged if self._memory_store is not None else self._commit_owned
        return await complete_owned(operation(user_id, preview_id, mode))

    async def _decode(self, data, scope):
        payload, files = await asyncio.to_thread(decode_import, data, scope=scope)
        if payload["version"] == 2 and self._memory_store is None:
            raise TransferFormatError("TRANSFER_MEMORY_STORE_UNAVAILABLE")
        if payload["version"] == 1 and self._memory_store is not None:
            await asyncio.to_thread(bind_import, payload, files, payload["source_user_id"], self._characters)
            payload = await asyncio.to_thread(convert_v1, payload, canonical_archive_rows)
        return payload, files

    async def _bind_archive(self, data, scope, user_id):
        payload, files = await self._decode(data, "all" if self._memory_store is not None else scope)
        bound = await asyncio.to_thread(bind_import, payload, files, user_id, self._characters, scope=scope)
        return select_scope(bound, scope)

    async def _commit_staged(self, user_id, preview_id, mode):
        self._claim(user_id)
        token = None
        try:
            previous = await self._previous_result(user_id, preview_id)
            if previous is not None and (previous["success"] or not previous["committed"]):
                return self._public_result(previous)
            await asyncio.to_thread(self._repository.require_no_pending, user_id, preview_id)
            token = await self._interactions.begin_user_data_transfer(user_id)
            if previous is None:
                previous = await self._begin_staged(user_id, preview_id, mode)
            if previous["committed"]:
                return await self._continue_staged(user_id, preview_id, previous)
            return previous
        finally:
            await self._release(user_id, token)

    async def _begin_staged(self, user_id, preview_id, mode):
        data, info = await asyncio.to_thread(self._workspace.get, "previews", preview_id, user_id)
        try:
            bound = await self._bind_archive(data, info["scope"], user_id)
            if bound["scope"] != "chat":
                await self._memory_store.check_personal_archive(bound)
            backup_id = await self._backup(user_id, "all") if mode == "replace" else None
            removed = (
                await self._memory_store.plan_personal_archive_replace(user_id, bound)
                if mode == "replace" and bound["scope"] != "chat"
                else {}
            )
            job = await self._save_recovery(user_id, preview_id, data, info["scope"], backup_id)
            recovery = {"job": job, "removed": removed}
            return await self._publish_staged(user_id, preview_id, mode, bound, backup_id, recovery)
        finally:
            data.close()

    async def _save_recovery(self, user_id, preview_id, data, scope, backup_id):
        try:
            return await asyncio.to_thread(self._workspace.put, "recovery", user_id, data, {"scope": scope})
        except OSError as error:
            logger.exception("归档续跑材料保存失败 preview_id=%s backup_id=%s", preview_id, backup_id)
            raise TransferCommitError("TRANSFER_RECOVERY_UNAVAILABLE", backup_id=backup_id) from error

    async def _publish_staged(self, user_id, preview_id, mode, bound, backup_id, recovery):
        try:
            return await self._apply(user_id, bound, mode, backup_id, preview_id, recovery=recovery)
        except Exception as error:
            logger.exception("个人归档提交失败 preview_id=%s backup_id=%s", preview_id, backup_id)
            saved = await asyncio.to_thread(self._repository.receipt, user_id, preview_id)
            if saved is not None:
                return saved
            await asyncio.to_thread(self._workspace.remove_recovery, recovery["job"], user_id)
            result = {
                "success": False,
                "committed": False,
                "failed_phase": "commit",
                "backup_id": backup_id,
                "error": type(error).__name__,
                "rollback_error": getattr(error, "rollback_error", None),
            }
            await self._cache_result(user_id, preview_id, result)
            return result

    async def _continue_staged(self, user_id, preview_id, receipt):
        recovery = receipt["_recovery"]
        try:
            await asyncio.to_thread(self._redis.clear_user, user_id)
            data, info = await asyncio.to_thread(self._workspace.get, "recovery", recovery["job"], user_id)
            try:
                bound = await self._bind_archive(data, info["scope"], user_id)
                if bound["media"]:
                    await asyncio.to_thread(self._projections.restore_media, user_id, bound)
                imported = (
                    await self._memory_store.restore_personal_archive(user_id, preview_id, bound, recovery["removed"])
                    if bound["scope"] != "chat"
                    else 0
                )
            finally:
                data.close()
            result = await asyncio.to_thread(
                self._repository.finish_receipt, user_id, preview_id, imported, len(bound["memories"])
            )
        except Exception:
            logger.exception("个人归档索引恢复未完成 preview_id=%s", preview_id)
            authoritative = await asyncio.to_thread(self._repository.receipt, user_id, preview_id)
            return self._public_result(authoritative)
        try:
            await asyncio.to_thread(self._workspace.remove_recovery, recovery["job"], user_id)
        except OSError:
            logger.exception("个人归档已恢复，续跑文件清理失败 preview_id=%s", preview_id)
        return result

    @staticmethod
    def _public_result(result):
        return {key: value for key, value in result.items() if key != "_recovery"}

    async def _commit_owned(self, user_id, preview_id, mode):
        self._claim(user_id)
        token = None
        data = None
        try:
            previous = await self._previous_result(user_id, preview_id)
            if previous is not None and previous.get("committed"):
                return self._public_result(previous)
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
            await self._release(user_id, token)

    async def _decode_preview(self, data, scope, previous):
        try:
            return await self._decode(data, scope)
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

    async def _apply(self, user_id, payload, mode, backup_id, preview_id, *, recovery=None):
        plan = await self._projections.prepare(user_id, payload, mode)
        receipt = {"preview_id": preview_id, "backup_id": backup_id}
        if recovery is not None:
            receipt["recovery"] = recovery
        try:
            imported, skipped = await asyncio.to_thread(
                self._repository.apply,
                user_id,
                payload,
                mode=mode,
                vector_ids=plan.vector_ids,
                legacy_images=plan.legacy_images,
                publish=plan.publish,
                receipt=receipt,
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
        if recovery is not None:
            await asyncio.to_thread(plan.finish)
            return await asyncio.to_thread(self._repository.receipt, user_id, preview_id)
        return await self._finish_legacy(user_id, preview_id, backup_id, payload, imported, skipped, plan)

    async def _finish_legacy(self, user_id, preview_id, backup_id, payload, imported, skipped, plan):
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
        version = 2 if self._memory_store is not None else 1
        if version == 1 and scope in {"memory", "all"}:
            vectors = await asyncio.to_thread(self._vectors.list_user_documents, user_id)
            await asyncio.to_thread(self._repository.backfill_legacy, user_id, vectors)
        payload = await asyncio.to_thread(self._repository.snapshot, user_id, scope, version=version)
        if version == 2 and scope in {"memory", "all"}:
            payload.update(await self._memory_store.export_personal_archive(user_id))
        files = await asyncio.to_thread(self._projections.export_media, user_id, payload)
        return payload, files

    async def _backup(self, user_id, scope):
        payload, files = await self._snapshot(user_id, scope)
        data = await asyncio.to_thread(encode_archive, payload, files, file_backed=True)
        try:
            identity = await asyncio.to_thread(self._workspace.put, "backups", user_id, data)
            saved, _ = await asyncio.to_thread(self._workspace.get, "backups", identity, user_id)
            saved.close()
        finally:
            data.close()
        return identity

    async def backup(self, user_id, backup_id):
        data, _ = await asyncio.to_thread(self._workspace.get, "backups", backup_id, user_id)
        return data

    def _claim(self, user_id):
        if user_id in self._busy:
            raise RuntimeError("USER_DATA_TRANSFER_IN_PROGRESS")
        self._busy.add(user_id)

    async def _release(self, user_id, token):
        try:
            if token is not None:
                await self._interactions.end_user_data_reset(user_id, token)
        finally:
            self._busy.discard(user_id)

    @staticmethod
    def _validate_scope(scope):
        if scope not in {"chat", "memory", "all"}:
            raise ValueError("INVALID_TRANSFER_SCOPE")

    @staticmethod
    def _counts(payload):
        return {key: len(payload[key]) for key in ("conversations", "memories", "media")}
