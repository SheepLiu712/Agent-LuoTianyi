from __future__ import annotations

import asyncio
import json
from datetime import datetime
from typing import Any, Coroutine

from src.application.host_context import ServerHostContext
from src.infrastructure.config.secrets import SecretStore
from src.infrastructure.config.store import ConfigStore
from src.infrastructure.config.validation import RuntimeConfigValidator
from src.infrastructure.observability import ObservabilityService, new_trace_id
from src.infrastructure.persistence.memory.errors import IndexConfigurationConflict
from src.utils.logger import get_logger


class RuntimeSupervisor:
    """Owns the business ServerRuntime lifecycle behind the admin shell."""

    def __init__(
        self,
        *,
        config_store: ConfigStore,
        secret_store: SecretStore,
        validator: RuntimeConfigValidator,
        observability: ObservabilityService,
        host_context: ServerHostContext | None = None,
    ) -> None:
        self.config_store = config_store
        self.secret_store = secret_store
        self.validator = validator
        self.observability = observability
        self._host_context = host_context or ServerHostContext()
        self.logger = get_logger(self.__class__.__name__)
        self._runtime: Any | None = None
        self._lock = asyncio.Lock()
        self.state = "stopped"
        self.last_error: str | None = None
        self.last_error_code: str | None = None
        self.last_error_trace_id: str | None = None
        self.last_started_at: str | None = None
        self.last_stopped_at: str | None = None
        self.last_validation: dict[str, Any] | None = None
        self._transition_task: asyncio.Task[dict[str, Any]] | None = None

    @property
    def runtime(self) -> Any | None:
        if self.state != "running":
            return None
        return self._runtime

    def is_running(self) -> bool:
        return self._runtime is not None and self.state == "running"

    @property
    def has_runtime(self) -> bool:
        """Whether a runtime handle still exists, including failed cleanup."""
        return self._runtime is not None

    def _has_active_transition(self) -> bool:
        return self._transition_task is not None and not self._transition_task.done()

    def _schedule_transition(self, coro: Coroutine[Any, Any, dict[str, Any]]) -> dict[str, Any]:
        task = asyncio.create_task(coro)
        self._transition_task = task
        task.add_done_callback(self._clear_transition_task)
        return self.status()

    def _clear_transition_task(self, task: asyncio.Task[dict[str, Any]]) -> None:
        if self._transition_task is task:
            self._transition_task = None

    def status(self) -> dict[str, Any]:
        return {
            "state": self.state,
            "running": self.is_running(),
            "busy": self.state in {"starting", "stopping"} or self._has_active_transition(),
            "last_error": self.last_error,
            "last_error_code": self.last_error_code,
            "last_error_trace_id": self.last_error_trace_id,
            "last_started_at": self.last_started_at,
            "last_stopped_at": self.last_stopped_at,
            "validation": self.last_validation,
        }

    def public_status(self) -> dict[str, Any]:
        error = None
        if self.last_error_code:
            error = {
                "code": self.last_error_code,
                "trace_id": self.last_error_trace_id,
            }
        return {
            "state": self.state,
            "running": self.is_running(),
            "busy": self.state in {"starting", "stopping"} or self._has_active_transition(),
            "error": error,
            "last_started_at": self.last_started_at,
            "last_stopped_at": self.last_stopped_at,
        }

    def _clear_error(self) -> None:
        self.last_error = None
        self.last_error_code = None
        self.last_error_trace_id = None

    def _record_error(
        self,
        code: str,
        detail: str,
        *,
        log_exception: bool = False,
    ) -> None:
        trace_id = new_trace_id("runtime")
        self.last_error = detail
        self.last_error_code = code
        self.last_error_trace_id = trace_id
        if log_exception:
            self.logger.exception(f"{code} trace_id={trace_id}")
        else:
            self.logger.error(f"{code} trace_id={trace_id}: {detail}")

    def request_start(self) -> dict[str, Any]:
        if self._runtime is not None or self._has_active_transition():
            return self.status()
        self.state = "starting"
        self._clear_error()
        return self._schedule_transition(self.start())

    def request_stop(self) -> dict[str, Any]:
        if self._has_active_transition():
            return self.status()
        if self._runtime is None:
            self.state = "stopped"
            return self.status()
        self.state = "stopping"
        return self._schedule_transition(self.stop())

    def request_restart(self) -> dict[str, Any]:
        if self._has_active_transition():
            return self.status()
        self.state = "stopping" if self._runtime is not None else "starting"
        self._clear_error()
        return self._schedule_transition(self.restart())

    def validate_current_config(self) -> dict[str, Any]:
        self.secret_store.load_into_environment()
        try:
            config = self.config_store.read_resolved()
            self.last_validation = self.validator.validate(config)
        except (json.JSONDecodeError, OSError) as exc:
            self.last_validation = self._config_read_error_validation(exc)
        return self.last_validation

    def _config_read_error_validation(self, exc: Exception) -> dict[str, Any]:
        if isinstance(exc, json.JSONDecodeError):
            message = f"config.json 不是合法 JSON: line {exc.lineno} column {exc.colno}: {exc.msg}"
        else:
            message = f"config.json 读取失败: {exc}"
        return {
            "ok": False,
            "core_ok": False,
            "items": [
                {
                    "scope": "core",
                    "name": "config.json",
                    "status": "error",
                    "severity": "error",
                    "message": message,
                }
            ],
            "world_disabled": [],
        }

    async def start(self, *, host_context: ServerHostContext | None = None) -> dict[str, Any]:
        async with self._lock:
            if self.is_running():
                return self.status()
            if self._runtime is not None:
                self.state = "failed"
                if not self.last_error:
                    self._record_error(
                        "RUNTIME_CLEANUP_INCOMPLETE",
                        "Previous runtime cleanup is incomplete",
                    )
                return self.status()
            self.state = "starting"
            self._clear_error()
            try:
                self.secret_store.load_into_environment()
                try:
                    config = self.config_store.read_resolved()
                except (json.JSONDecodeError, OSError) as exc:
                    self.last_validation = self._config_read_error_validation(exc)
                    self.state = "blocked"
                    self._record_error(
                        "CONFIG_READ_FAILED",
                        self.last_validation["items"][0]["message"],
                    )
                    return self.status()
                validation = self.validator.validate(config)
                self.last_validation = validation
                if not validation.get("core_ok"):
                    self.state = "blocked"
                    self._record_error(
                        "CONFIG_VALIDATION_FAILED",
                        "Runtime config validation failed",
                    )
                    return self.status()
                config = self.validator.apply_world_disablements(config, validation)

                from src.server_runtime import ServerRuntime, set_server_runtime

                if host_context is not None and host_context != self._host_context:
                    if self._host_context != ServerHostContext():
                        raise RuntimeError("immutable server host context cannot be replaced")
                    self._host_context = host_context
                runtime = await ServerRuntime.initialize(
                    config,
                    observability=self.observability,
                    host_context=self._host_context,
                )
                set_server_runtime(runtime)
                self._runtime = runtime
                self.state = "running"
                self.last_started_at = datetime.now().isoformat(timespec="seconds")
                return self.status()
            except Exception as exc:
                self.state = "failed"
                self._record_error(
                    "RUNTIME_START_FAILED",
                    str(exc) if isinstance(exc, IndexConfigurationConflict) else type(exc).__name__,
                )
                return self.status()

    async def stop(self) -> dict[str, Any]:
        async with self._lock:
            if self._runtime is None:
                self.state = "stopped"
                return self.status()
            self.state = "stopping"
            runtime = self._runtime
            self._clear_error()
            try:
                from src.server_runtime import set_server_runtime

                set_server_runtime(None)
                await runtime.shutdown()
                self._runtime = None
                self.state = "stopped"
                self.last_stopped_at = datetime.now().isoformat(timespec="seconds")
                return self.status()
            except Exception as exc:
                self.state = "failed"
                self._record_error(
                    "RUNTIME_STOP_FAILED",
                    type(exc).__name__,
                )
                return self.status()

    async def restart(self) -> dict[str, Any]:
        stop_status = await self.stop()
        if stop_status.get("state") != "stopped" or self._runtime is not None:
            return stop_status
        return await self.start()
