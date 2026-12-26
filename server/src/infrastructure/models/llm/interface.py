"""
src.llm.llm_api_interface.py
----------------------------
实现各种LLM API接口的统一调用接口
"""

import asyncio
import json
import math
import os
import random
import time
from abc import ABC, abstractmethod
from threading import Lock
from typing import Any, Dict, List, Optional

import requests
from openai import OpenAI

from src.infrastructure.models.llm.prompts import RenderedPrompt
from src.infrastructure.models.metering import MeteringError, provider_attempt
from src.infrastructure.models.response_parsing import extract_openai_response
from src.utils.logger import get_logger
from src.utils.owned_operation import complete_owned

from .errors import provider_error_details


class LLMContentInspectionError(Exception):
    """Raised when the provider rejects input/output due to content inspection."""


def _stringify_error_payload(payload: Any) -> str:
    try:
        return json.dumps(payload, ensure_ascii=False, default=str)
    except Exception:
        return str(payload)


def _is_content_inspection_failure(error: Any) -> bool:
    payloads: list[Any] = [
        error,
        getattr(error, "code", None),
        getattr(error, "body", None),
        getattr(error, "message", None),
    ]
    response = getattr(error, "response", None)
    if response is not None:
        payloads.append(response)
        try:
            payloads.append(response.json())
        except Exception:
            payloads.append(getattr(response, "text", None))

    text = "\n".join(_stringify_error_payload(item).lower() for item in payloads if item is not None)
    return (
        "data_inspection_failed" in text
        or "datainspectionfailed" in text
        or "input text data may contain inappropriate content" in text
    )


def build_messages(prompt: RenderedPrompt, default_role: str):
    return [{"role": default_role, "content": prompt}] if isinstance(prompt, str) else prompt


class LLMAPIInterface(ABC):
    default_parameters: Dict[str, Any] = {}

    def stream_response(self, prompt: RenderedPrompt, params: Dict[str, Any], **kwargs):
        raise NotImplementedError("该模型接口不支持流式输出")

    @abstractmethod
    async def generate_response(
        self,
        prompt: RenderedPrompt,
        params: Dict[str, Any],
        enable_thinking: bool = False,
        use_json: bool = False,
        **kwargs,
    ) -> Dict[str, Any]:
        """
        生成LLM的响应 (异步)

        :param prompt: 用户输入的提示语
        :param params: 生成响应所需的参数
        :param enable_thinking: 是否启用思考过程
        :param use_json: 是否使用JSON格式输出
        :return: 包含生成文本、token用量和响应时间等信息的字典
        """
        pass

    @abstractmethod
    def set_parameters(self, **params) -> None:
        """
        设置LLM的参数

        :param params: 参数键值对
        """
        pass

    @abstractmethod
    def get_interface_info(self) -> Dict[str, Any]:
        """
        获取接口的基本信息

        :return: 包含接口信息的字典
        """
        pass


class OpenAIAPIInterface(LLMAPIInterface):
    """
    实现了LLMAPIInterface接口，使用OpenAI Python SDK调用硅基流动API
    """

    def __init__(self, config: Dict[str, Any]):
        self.config = config
        self.logger = get_logger(__name__)
        self.default_parameters = {}
        self._init_parameters()

        # 检查 SSL_CERT_FILE 环境变量，如果指向的文件不存在，暂移除该环境变量
        # 避免 httpx/ssl 报错。临时操作不影响其他模块。
        self._ssl_cert_file = os.environ.get("SSL_CERT_FILE")
        self._ssl_cert_file_removed = False
        # 服务端未配置 Key 时允许接口正常创建（客户端模式），
        # 仅在真正需要服务端直连调用时才惰性创建 OpenAI client。
        self.client = None
        if self.api_key:
            self._ensure_client()

    def _ensure_client(self) -> "OpenAI":
        """惰性创建 OpenAI client；未配置服务端 Key 时抛出明确错误。"""
        if self.client is not None:
            return self.client
        if not self.api_key:
            raise RuntimeError(
                "服务端未配置 LLM API Key（该接口处于客户端模式），且本次调用未启用客户端执行，无法完成调用"
            )
        if self._ssl_cert_file and not os.path.exists(self._ssl_cert_file):
            self.logger.warning(f"SSL_CERT_FILE 指向不存在的文件: {self._ssl_cert_file}，暂时移除。")
            del os.environ["SSL_CERT_FILE"]
            self._ssl_cert_file_removed = True
        try:
            self.client = OpenAI(
                base_url=self.base_url, api_key=self.api_key, timeout=self.request_timeout, max_retries=0
            )
            self.logger.info(f"OpenAI客户端初始化完成，模型: {self.model}")
        except Exception as e:
            self.logger.error(f"初始化OpenAI客户端失败: {e}")
            raise Exception(f"无法初始化OpenAI客户端: {e}") from e
        finally:
            if self._ssl_cert_file_removed:
                os.environ["SSL_CERT_FILE"] = self._ssl_cert_file
        return self.client

    def stream_response(self, prompt: RenderedPrompt, params: Dict[str, Any], enable_thinking=False, use_json=False):
        from .streaming import stream_completion

        payload = {
            **self.default_parameters,
            **params,
            "model": self.model,
            "messages": build_messages(prompt, "system"),
            "stream": True,
            "stream_options": {"include_usage": True},
        }
        if self.can_enable_thinking:
            payload["enable_thinking"] = enable_thinking
        if use_json and self.can_use_json:
            payload["response_format"] = {"type": "json_object"}
        return stream_completion(
            self.base_url.rstrip("/") + "/chat/completions", self.api_key, payload, self.request_timeout
        )

    async def generate_response(
        self,
        prompt: RenderedPrompt,
        params: Dict[str, Any],
        enable_thinking: bool = False,
        use_json: bool = False,
        **kwargs,
    ) -> Dict[str, Any]:
        """
        使用 asyncio.to_thread 包装阻塞的同步调用
        """
        last_exception = None
        kwargs = kwargs or {}
        params = params or {}
        if self.can_enable_thinking:
            kwargs["extra_body"] = {"enable_thinking": enable_thinking}
        if use_json and self.can_use_json:
            kwargs["response_format"] = {"type": "json_object"}

        client = self._ensure_client()

        for attempt in range(self.max_retries):
            try:
                st_time = time.time()

                # 定义一个同步函数来执行实际的阻塞调用
                def _do_request(messages: List, report):
                    result = client.chat.completions.create(
                        messages=messages,
                        model=self.model,
                        max_tokens=params.get("max_tokens", self.default_parameters.get("max_tokens", 8192)),
                        temperature=params.get("temperature", self.default_parameters.get("temperature", 0.7)),
                        top_p=params.get("top_p", self.default_parameters.get("top_p", 0.9)),
                        **kwargs,
                    )

                    report.body(result)
                    return result

                # 放入线程池执行
                messages = build_messages(prompt, "system")
                with provider_attempt("llm", self.model) as report:
                    ret = await complete_owned(asyncio.to_thread(_do_request, messages, report))
                    elapsed = time.time() - st_time
                    extracted = self._extract_content(ret, elapsed=elapsed)
                    return extracted

            except MeteringError:
                raise
            except Exception as e:
                last_exception = e
                error_type, detail = type(e).__name__, provider_error_details(e)
                if _is_content_inspection_failure(e):
                    self.logger.warning("请求被内容审查拦截，不再重试 error_type=%s detail=%s", error_type, detail)
                    raise LLMContentInspectionError("请求被内容审查拦截") from e
                self.logger.warning(
                    "请求失败 (尝试 %s/%s) error_type=%s detail=%s", attempt + 1, self.max_retries, error_type, detail
                )

                if attempt < self.max_retries - 1:
                    # 异步等待
                    delay = self.retry_delay * (2**attempt) + random.uniform(0, 1)
                    await asyncio.sleep(delay)

        # 所有重试都失败
        self.logger.error(f"Generate response failed after {self.max_retries} retries.")
        raise last_exception if last_exception else Exception("Unknown error")

    def set_parameters(self, **params) -> None:
        # 设置参数
        for key, value in params.items():
            setattr(self, key, value)

    def _init_parameters(self):
        # 初始化默认参数
        self.base_url = self.config.get("base_url", "https://api.siliconflow.cn/v1")
        self.api_key = self.config.get("api_key") or ""

        self.model = self.config.get("model", "Pro/deepseek-ai/DeepSeek-V3")
        self.max_retries = self.config.get("max_retries", 3)
        self.retry_delay = self.config.get("retry_delay", 0.5)
        self.request_timeout = self.config.get("request_timeout", 120.0)
        if type(self.max_retries) is not int or self.max_retries < 1:
            raise ValueError("max_retries is the positive total attempt count")
        if not math.isfinite(self.retry_delay) or self.retry_delay < 0:
            raise ValueError("retry_delay must be finite and nonnegative")
        if not math.isfinite(self.request_timeout) or self.request_timeout <= 0:
            raise ValueError("request_timeout must be positive and finite")
        self.can_enable_thinking = self.config.get("can_enable_thinking", False)
        self.can_use_json = self.config.get("can_use_json", False)

        self.default_parameters = self.config.get("default_params", {})

    def _extract_content(self, response, elapsed: float = 0.0) -> Dict[str, Any]:
        """提取响应内容、token 用量和响应用时

        Args:
            response: API 响应（OpenAI SDK 返回的对象）
            elapsed: 从发起请求到收到响应所经过的时间（秒），由调用方传入

        Returns:
            {"content": str, "usage": Optional[dict], "response_time_s": float}
            content 为回复文本，无法提取时为空字符串；
            usage 包含 prompt_tokens / completion_tokens / total_tokens；
            response_time_s 为响应用时，无法获取时回退到 elapsed 参数值
        """

        return extract_openai_response(response, elapsed=elapsed, logger=self.logger)

    def _extract_tool_calls(self, response) -> List:
        try:
            if hasattr(response, "choices") and response.choices:
                choice = response.choices[0]
                if hasattr(choice, "message") and hasattr(choice.message, "tool_calls"):
                    return choice.message.tool_calls or []

            self.logger.warning("无法从响应中提取工具调用信息")
            return []
        except Exception as e:
            self.logger.error(f"提取工具调用信息失败: {e}")
            return []

    def get_interface_info(self) -> Dict[str, Any]:
        return {
            "type": "OpenAIAPIInterface",
            "model": self.model,
            "base_url": self.base_url,
            "temperature": self.default_parameters.get("temperature"),
            "max_tokens": self.default_parameters.get("max_tokens"),
            "top_p": self.default_parameters.get("top_p"),
            "max_retries": self.max_retries,
            "retry_delay": self.retry_delay,
            "request_timeout": self.request_timeout,
        }


class RequestsAPIInterface(LLMAPIInterface):
    def __init__(self, config: Dict[str, Any]):
        self.config = config
        self.logger = get_logger(__name__)
        self._init_parameters()

    def stream_response(self, prompt: RenderedPrompt, params: Dict[str, Any], enable_thinking=False, use_json=False):
        from .streaming import stream_completion

        payload = {
            **self.payload,
            **params,
            "messages": build_messages(prompt, "user"),
            "stream": True,
            "stream_options": {"include_usage": True},
        }
        if use_json:
            payload["response_format"] = {"type": "json_object"}
        return stream_completion(self.url, self.api_key, payload, self.request_timeout)

    def _post(self, payload, report):
        ret = requests.post(self.url, headers=self.headers, json=payload, timeout=self.request_timeout)
        report.headers(ret)
        if not 200 <= ret.status_code < 300:
            raise requests.HTTPError(f"供应商请求失败 HTTP {ret.status_code}", response=ret)
        report.body(ret.json())
        return ret

    async def generate_response(self, prompt: RenderedPrompt, use_json: bool = False, **kwargs) -> Dict[str, Any]:
        # 实现调用SiliconFlow API生成响应的逻辑
        if not self.api_key:
            raise RuntimeError(
                "服务端未配置 LLM API Key（该接口处于客户端模式），且本次调用未启用客户端执行，无法完成调用"
            )
        last_exception = None
        payload = {**self.payload, "messages": build_messages(prompt, "user")}
        if use_json:
            payload["response_format"] = {"type": "json_object"}
        for attempt in range(self.max_retries):
            try:
                st_time = time.time()

                with provider_attempt("llm", self.model) as report:
                    ret = await complete_owned(asyncio.to_thread(self._post, payload, report))
                    elapsed = time.time() - st_time
                    extracted = self._extract_content(ret, elapsed=elapsed)
                    return extracted

            except MeteringError:
                raise
            except Exception as e:
                last_exception = e
                error_type, detail = type(e).__name__, provider_error_details(e)
                if isinstance(e, LLMContentInspectionError) or _is_content_inspection_failure(e):
                    self.logger.warning("请求被内容审查拦截，不再重试 error_type=%s detail=%s", error_type, detail)
                    if isinstance(e, LLMContentInspectionError):
                        raise
                    raise LLMContentInspectionError("请求被内容审查拦截") from e
                self.logger.warning(
                    "请求失败 (尝试 %s/%s) error_type=%s detail=%s", attempt + 1, self.max_retries, error_type, detail
                )

                if attempt < self.max_retries - 1:
                    delay = self.retry_delay * (2**attempt) + random.uniform(0, 1)
                    await asyncio.sleep(delay)

        # 所有重试都失败
        raise last_exception

    def set_parameters(self, **params) -> None:
        # 设置参数
        for key, value in params.items():
            setattr(self, key, value)

    def _init_parameters(self):
        # 初始化默认参数
        self.url = self.config.get("url", "")
        self.api_key = self.config.get("api_key") or ""

        self.headers = {
            "accept": "application/json",
            "content-type": "application/json",
            "authorization": f"Bearer {self.api_key}",
        }

        self.model = self.config.get("model", "Pro/deepseek-ai/DeepSeek-V3")
        self.temperature = self.config.get("temperature", 0.7)
        self.max_tokens = self.config.get("max_tokens", 4096)
        self.top_p = self.config.get("top_p", 0.9)
        self.stream = self.config.get("stream", False)
        self.payload = {
            "model": self.model,
            "temperature": self.temperature,
            "max_tokens": self.max_tokens,
            "top_p": self.top_p,
            "messages": None,
            "n": 1,
            "stream": self.stream,
        }

        self.max_retries = self.config.get("max_retries", 3)
        self.retry_delay = self.config.get("retry_delay", 0.5)
        self.request_timeout = self.config.get("request_timeout", 120.0)
        if type(self.max_retries) is not int or self.max_retries < 1:
            raise ValueError("max_retries is the positive total attempt count")
        if not math.isfinite(self.retry_delay) or self.retry_delay < 0:
            raise ValueError("retry_delay must be finite and nonnegative")
        if not math.isfinite(self.request_timeout) or self.request_timeout <= 0:
            raise ValueError("request_timeout must be positive and finite")

    def _extract_content(self, response: requests.Response, elapsed: float = 0.0) -> Dict[str, Any]:
        """提取响应内容、token 用量和响应用时

        Args:
            response: requests.Response 对象
            elapsed: 从发起请求到收到响应所经过的时间（秒），由调用方传入

        Returns:
            {"content": str, "usage": Optional[dict], "response_time_s": float}
        """
        data = response.json()
        usage_dict: Optional[Dict[str, int | None]] = None
        response_time_s: float = elapsed

        # 尝试提取 token 用量
        try:
            if data.get("usage"):
                usage = data["usage"]
                prompt_tokens = usage.get("prompt_tokens")
                completion_tokens = usage.get("completion_tokens")
                total_tokens = usage.get("total_tokens")
                usage_dict = {
                    "prompt_tokens": prompt_tokens,
                    "completion_tokens": completion_tokens,
                    "total_tokens": total_tokens,
                }
                self.logger.debug(
                    f"Token usage - Prompt: {prompt_tokens}, Completion: {completion_tokens}, Total: {total_tokens}"
                )
                # 某些厂商把服务器耗时埋在用量的额外字段里
                server_time_ms = usage.get("completion_time") or usage.get("total_time")
                if server_time_ms is not None:
                    try:
                        server_time_ms = float(server_time_ms)
                        if server_time_ms > 1000:
                            response_time_s = server_time_ms / 1000.0
                        else:
                            response_time_s = server_time_ms
                    except (TypeError, ValueError):
                        pass
            else:
                self.logger.warning("无法获取token usage信息")
        except Exception:
            self.logger.error("无法获取token usage信息", exc_info=True)

        # 提取文本内容
        content = ""
        try:
            if "choices" in data and data["choices"]:
                choice = data["choices"][0]
                if "message" in choice and "content" in choice["message"]:
                    content = choice["message"]["content"] or ""
            else:
                self.logger.warning("无法从响应中提取内容")
        except Exception as e:
            self.logger.error(f"提取响应内容失败: {e}")

        return {
            "content": content,
            "usage": usage_dict,
            "response_time_s": response_time_s,
        }

    def get_interface_info(self) -> Dict[str, Any]:
        return {
            "name": "RequestsAPIInterface",
            "model": self.model,
            "url": self.url,
            "temperature": self.temperature,
            "max_tokens": self.max_tokens,
            "top_p": self.top_p,
            "max_retries": self.max_retries,
            "retry_delay": self.retry_delay,
            "request_timeout": self.request_timeout,
        }


"""
LLM API接口工厂
根据配置创建对应的LLM API接口实例
"""


class LLMAPIFactory:
    _client_cache: Dict[str, LLMAPIInterface] = {}
    _cache_lock = Lock()

    @staticmethod
    def _make_cache_key(config: Dict[str, Any]) -> str:
        try:
            return json.dumps(config, sort_keys=True, default=str)
        except Exception:
            return repr(sorted(config.items(), key=lambda item: item[0]))

    @staticmethod
    def create_interface(config: Dict[str, Any]) -> LLMAPIInterface:
        if config.get("cache_client", True):
            key = LLMAPIFactory._make_cache_key(config)
            with LLMAPIFactory._cache_lock:
                cached = LLMAPIFactory._client_cache.get(key)
                if cached is not None:
                    return cached
                client = LLMAPIFactory._create_interface_uncached(config)
                LLMAPIFactory._client_cache[key] = client
                return client

        return LLMAPIFactory._create_interface_uncached(config)

    @staticmethod
    def _create_interface_uncached(config: Dict[str, Any]) -> LLMAPIInterface:
        api_type = config.get("api_type", "openai").lower()
        if api_type == "openai":
            return OpenAIAPIInterface(config)
        if api_type == "requests":
            return RequestsAPIInterface(config)
        raise ValueError(f"未知的LLM API类型: {api_type}")
