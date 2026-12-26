import time
from contextlib import aclosing
from typing import Any, Dict, List

from src.domain.model_call import ModelCall
from src.infrastructure.models.client_execution import ClientLLMExecutionError, ClientModelExecutor, notify_fallback
from src.infrastructure.models.llm.errors import provider_error_details
from src.infrastructure.models.llm.interface import LLMAPIInterface
from src.infrastructure.models.llm.prompts import Prompt, RenderedPrompt
from src.infrastructure.models.metering import model_origin
from src.infrastructure.observability import get_observability_service
from src.utils.logger import get_logger


class LLMModule:
    def __init__(
        self,
        module_name: str,
        llm_config: dict,
        prompt_template: Prompt,
        interface: LLMAPIInterface,
        client_llm_executor: ClientModelExecutor | None = None,
        *,
        stream: bool = False,
    ) -> None:
        self.name = module_name
        self.logger = get_logger(f"LLMModule:{module_name}")

        self.config = llm_config
        self.enable_thinking = llm_config.get("enable_thinking", False)
        self.use_json = llm_config.get("use_json", False)
        self.stream = llm_config.get("stream", stream)
        if type(self.stream) is not bool:
            raise TypeError("llm.stream 必须为布尔值")
        self.llm_client: LLMAPIInterface = interface
        self.prompt_template: Prompt = prompt_template
        self.client_llm_executor = client_llm_executor
        self.client_model_type = str(llm_config.get("client_model_type") or "").strip()

        self.params = self.llm_client.default_parameters.copy()
        self.params.update(llm_config.get("params", {}))

        self._recent_response = None  # 存储最近一次的响应结果

    async def generate_response(self, *, call: ModelCall, on_delta=None, **kwargs) -> str:
        prompt = self.prompt_template.render(**kwargs)
        return await self.generate_rendered(prompt, call=call, on_delta=on_delta)

    async def generate_rendered(self, prompt: RenderedPrompt, *, call: ModelCall, on_delta=None) -> str:
        """直接发送已完成容量校验的同一份消息。"""
        if on_delta is not None and not self.stream:
            raise ValueError("增量回调要求在创建 LLMModule 时启用 stream")
        observability = get_observability_service()
        interface_info = self.llm_client.get_interface_info()
        interface_name = self.config.get("name") or interface_info.get("type")
        model_name = interface_info.get("model")
        metadata = {
            "enable_thinking": self.enable_thinking,
            "prompt": getattr(self.prompt_template, "name", ""),
            "version": getattr(self.prompt_template, "version", ""),
            "use_json": self.use_json,
        }
        started = time.perf_counter()
        try:
            with model_origin(self.name, call.trace_id):
                response = (
                    await self._generate_stream(prompt, on_delta, metadata, call)
                    if self.stream
                    else await self._generate(prompt, metadata, call)
                )
            latency_ms = (time.perf_counter() - started) * 1000.0
            self._recent_response = response  # 存储最近一次的响应结果
            token_usage = response.get("usage", {}) or {}
            metadata["reported_usage"] = {
                key: token_usage.get(key) for key in ("prompt_tokens", "completion_tokens", "total_tokens")
            }
            if self.stream:
                details = token_usage.get("prompt_tokens_details")
                metadata["cached_tokens"] = details.get("cached_tokens") if isinstance(details, dict) else None
                metadata["input_tokens"] = token_usage.get("prompt_tokens")
                metadata["output_tokens"] = token_usage.get("completion_tokens")
            self.logger.debug(
                f"Token usage - Prompt: {token_usage.get('prompt_tokens')}, "
                f"Completion: {token_usage.get('completion_tokens')}, Total: {token_usage.get('total_tokens')}"
                f" | Response time: {response.get('response_time_s', 'N/A')}s"
            )
            if observability is not None:
                observability.record_llm_call(
                    module_name=self.name,
                    interface_name="client" if metadata.get("execution") == "client" else interface_name,
                    model_name=None if metadata.get("execution") == "client" else model_name,
                    latency_ms=latency_ms,
                    success=True,
                    prompt_tokens=token_usage.get("prompt_tokens", 0),
                    completion_tokens=token_usage.get("completion_tokens", 0),
                    total_tokens=token_usage.get("total_tokens", 0),
                    trace_id=call.trace_id,
                    user_id=call.user_id,
                    metadata=metadata,
                )
            return response["content"]
        except Exception as exc:
            self.logger.error(
                "模型调用失败 module=%s error_type=%s detail=%s",
                self.name,
                type(exc).__name__,
                provider_error_details(exc),
            )
            if observability is not None:
                observability.record_llm_call(
                    module_name=self.name,
                    interface_name="client" if metadata.get("execution") == "client" else interface_name,
                    model_name=None if metadata.get("execution") == "client" else model_name,
                    latency_ms=(time.perf_counter() - started) * 1000.0,
                    success=False,
                    metadata=metadata,
                    error_type=exc.__class__.__name__,
                    error_message=provider_error_details(exc),
                    trace_id=call.trace_id,
                    user_id=call.user_id,
                )
            raise

    async def _generate_stream(self, prompt: RenderedPrompt, on_delta, metadata, call) -> Dict[str, Any]:
        if call.allow_client and self.client_model_type and self.client_llm_executor is not None:
            metadata["execution"] = "client"
            response = await self.client_llm_executor.delegate(
                call=call,
                module=self.name,
                model_type=self.client_model_type,
                model_kind="llm",
                prompt=prompt,
                params=self.params,
                enable_thinking=self.enable_thinking,
                use_json=self.use_json,
                stream=True,
                on_delta=on_delta,
            )
            if response is not None:
                return response
        started = time.perf_counter()
        metadata["execution"] = "server"
        parts, usage = [], {}
        async with aclosing(
            self.llm_client.stream_response(
                prompt, params=self.params, enable_thinking=self.enable_thinking, use_json=self.use_json
            )
        ) as events:
            async for event in events:
                content = event.get("content", "")
                if content:
                    parts.append(content)
                    if on_delta is not None:
                        await on_delta(content)
                if "usage" in event:
                    usage = event["usage"]
        if not parts:
            raise RuntimeError("模型流未返回正文")
        return {"content": "".join(parts), "usage": usage, "response_time_s": time.perf_counter() - started}

    async def _generate(self, prompt: RenderedPrompt, metadata, call) -> Dict[str, Any]:
        """优先按客户端模型类型委托；未配置/未启用时用服务端接口直连。"""
        if call.allow_client and self.client_model_type and self.client_llm_executor is not None:
            metadata["execution"] = "client"
            try:
                response = await self.client_llm_executor.delegate(
                    call=call,
                    module=self.name,
                    model_type=self.client_model_type,
                    model_kind="llm",
                    prompt=prompt,
                    params=self.params,
                    enable_thinking=self.enable_thinking,
                    use_json=self.use_json,
                )
            except ClientLLMExecutionError as exc:
                self.logger.warning(
                    "Client delegation failed for module %s: %s; falling back to server interface",
                    self.name,
                    type(exc).__name__,
                )
                metadata["client_fallback"] = True
                await notify_fallback(self.client_llm_executor, call.user_id, self.name, exc)
                response = None
            if response is not None:
                return response
        metadata["execution"] = "server"
        return await self.llm_client.generate_response(
            prompt,
            params=self.params,
            enable_thinking=self.enable_thinking,
            use_json=self.use_json,
        )

    @property
    def recent_response(self):
        """获取最近一次的响应结果"""
        return self._recent_response

    def get_variables(self) -> List[str]:
        """获取模块的变量信息"""
        return self.prompt_template.get_variables()
