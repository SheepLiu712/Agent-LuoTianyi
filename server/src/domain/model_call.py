"""模型调用的业务归属。资料所属用户不自动授予客户端执行资格。"""

from dataclasses import dataclass
from uuid import uuid4


@dataclass(frozen=True, slots=True, kw_only=True)
class ModelCall:
    request_id: str
    user_id: str | None
    allow_client: bool
    trace_id: str

    def __post_init__(self) -> None:
        for value in (self.request_id, self.trace_id):
            if not isinstance(value, str) or not value.strip():
                raise ValueError("模型调用缺少请求或追踪编号")
        if type(self.allow_client) is not bool:
            raise TypeError("客户端执行资格必须为布尔值")
        if self.allow_client or self.user_id is not None:
            if not isinstance(self.user_id, str) or not self.user_id.strip():
                raise ValueError("模型调用缺少有效用户身份")

    @classmethod
    def chat(cls, request_id: str, user_id: str) -> "ModelCall":
        return cls(request_id=request_id, user_id=user_id, allow_client=True, trace_id=chat_trace_id(request_id))

    @classmethod
    def server(cls, request_id: str, user_id: str | None = None, *, trace_id: str | None = None) -> "ModelCall":
        return cls(
            request_id=request_id,
            user_id=user_id,
            allow_client=False,
            trace_id=f"task:{request_id}" if trace_id is None else trace_id,
        )

    @classmethod
    def task(cls, user_id: str | None = None) -> "ModelCall":
        """无上游业务请求的独立任务。"""
        return cls.server(str(uuid4()), user_id)


def chat_trace_id(request_id: str) -> str:
    return f"chat:{request_id}"
