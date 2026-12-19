"""Provider error diagnostics without prompts, credentials or response content."""

import json
import re

from src.infrastructure.models.client_execution import ClientLLMExecutionError


def provider_status_code(error: BaseException) -> int | None:
    """从供应商异常或其直接原因中读取 HTTP 状态码。"""
    for cause in (error, error.__cause__):
        for source in (cause, getattr(cause, "response", None)):
            status = getattr(source, "status_code", None)
            if type(status) is int and 100 <= status <= 599:
                return status
    return None


def provider_error_details(error):
    if isinstance(error, ClientLLMExecutionError):
        detail = {"code": error.code}
        if error.status_code is not None:
            detail["status"] = error.status_code
        return json.dumps(detail)
    status = provider_status_code(error)
    if getattr(error, "__cause__", None) is not None:
        error = error.__cause__
    response = getattr(error, "response", None)
    payload = getattr(error, "body", None)
    if payload is None and response is not None:
        try:
            payload = response.json()
        except (ValueError, RuntimeError):
            pass
    if not isinstance(payload, dict):
        payload = {}
    detail = payload.get("error", payload)
    if not isinstance(detail, dict):
        detail = {}
    headers = getattr(response, "headers", {})
    fields = {
        "status": status,
        "code": detail.get("code", getattr(error, "code", None)),
        "type": detail.get("type"),
        "param": detail.get("param"),
        "request_id": payload.get("request_id") or headers.get("x-request-id") or headers.get("x-dashscope-request-id"),
    }
    # These identifiers explain rejection categories and allow provider-side lookup.
    # Arbitrary error messages can echo the input; never log the raw body/message.
    return json.dumps(
        {
            key: str(value)[:160]
            for key, value in fields.items()
            if value is not None and re.fullmatch(r"[\w.:/-]{1,160}", str(value))
        },
        ensure_ascii=False,
    )


class ProviderStreamError(RuntimeError):
    def __init__(self, payload):
        self.body = payload
        super().__init__("Provider stream error " + provider_error_details(self))
