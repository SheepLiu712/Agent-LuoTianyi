"""在供应商接口边界计量。只保存白名单字段，不保存请求、响应正文及异常文本。"""

import asyncio
import re
from contextlib import contextmanager
from contextvars import ContextVar
from dataclasses import dataclass
from datetime import datetime, timezone
from uuid import uuid4

import httpx
import openai
import requests

from src.infrastructure.observability import get_observability_service, get_trace_context
from src.infrastructure.observability.rerank_metrics import bind_rerank_attempt

_origin = ContextVar("provider_origin", default=(None, None))


@contextmanager
def model_origin(module, trace_id=None):
    token = _origin.set((module, trace_id))
    try:
        yield
    finally:
        _origin.reset(token)


def _field(obj, name):
    return obj.get(name) if isinstance(obj, dict) else getattr(obj, name, None)


def _number(value):
    return value if type(value) is int and 0 <= value < 2**62 else None


def _identifier(value):
    if isinstance(value, str) and re.fullmatch(r"[a-zA-Z0-9_.:-]{1,160}", value) and not value.startswith("sk-"):
        return value
    return None


@dataclass
class Report:
    request_id: str | None = None
    response_id: str | None = None
    http_status: int | None = None
    input_tokens: int | None = None
    output_tokens: int | None = None
    cached_tokens: int | None = None
    total_tokens: int | None = None

    def count_input_only(self, kind):
        if kind in ("decision", "rerank", "embedding") and self.total_tokens is None:
            self.total_tokens = self.input_tokens

    def headers(self, response):
        self.http_status = _number(getattr(response, "status_code", None))
        headers = getattr(response, "headers", None) or {}
        self.request_id = _identifier(headers.get("x-request-id") or headers.get("x-dashscope-request-id"))

    def http_error(self, response):
        self.headers(response)
        if response is not None:
            try:
                data = response.json()
            except (ValueError, RuntimeError):
                # 上游可返回非 JSON 的 HTTP 错误，不能覆盖原本的状态码与异常。
                return
            self.body(data)

    def body(self, data):
        self.request_id = self.request_id or _identifier(_field(data, "request_id") or _field(data, "_request_id"))
        self.response_id = self.response_id or _identifier(_field(data, "id"))
        usage = _field(data, "usage")
        if usage is None:
            return
        self.input_tokens = _number(_field(usage, "prompt_tokens"))
        if self.input_tokens is None:
            self.input_tokens = _number(_field(usage, "input_tokens"))
        self.output_tokens = _number(_field(usage, "completion_tokens"))
        if self.output_tokens is None:
            self.output_tokens = _number(_field(usage, "output_tokens"))
        self.cached_tokens = _number(_field(_field(usage, "prompt_tokens_details"), "cached_tokens"))
        self.total_tokens = _number(_field(usage, "total_tokens"))
        if self.total_tokens is None and self.input_tokens is not None and self.output_tokens is not None:
            self.total_tokens = self.input_tokens + self.output_tokens


def _status(error, report):
    if isinstance(error, (asyncio.CancelledError, GeneratorExit)):
        return "cancelled"
    if isinstance(error, (httpx.HTTPStatusError, requests.HTTPError, openai.APIStatusError)):
        report.http_error(error.response)
        return "http_error"
    if isinstance(
        error,
        (
            asyncio.TimeoutError,
            httpx.TransportError,
            requests.ConnectionError,
            requests.Timeout,
            openai.APIConnectionError,
        ),
    ):
        return "network_error"
    return "response_error"


def _now():
    return datetime.now(timezone.utc).isoformat(timespec="milliseconds")


class MeteringError(RuntimeError):
    """本地统计写入失败，禁止因此重发模型请求。"""


def _write(operation, *args):
    try:
        operation(*args)
    except Exception as exc:
        raise MeteringError("供应商请求计量写入失败") from exc


@contextmanager
def provider_attempt(kind, model, *, timeout_event=None):
    store = get_observability_service()
    report = Report()
    if store is None:
        yield report
        return
    module, trace = _origin.get()
    key = uuid4().hex
    _write(store.start_provider_request, key, _now(), kind, model, module, trace or get_trace_context()["trace_id"])
    if kind == "rerank":
        bind_rerank_attempt(store, key)
    try:
        yield report
    except BaseException as error:
        report.count_input_only(kind)
        if isinstance(error, asyncio.CancelledError) and timeout_event is not None and timeout_event.is_set():
            error = asyncio.TimeoutError()
        status = _status(error, report)
        _write(store.finish_provider_request, key, _now(), status, type(error).__name__, report)
        raise
    else:
        report.count_input_only(kind)
        _write(store.finish_provider_request, key, _now(), "success", None, report)
