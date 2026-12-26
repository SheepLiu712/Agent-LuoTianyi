"""独立的非流式服务端调用。关闭 SDK 内层重试，错误不携带上游原文。"""

import openai

from src.domain.model_call import ModelCall
from src.domain.preferences import ReviewError

from .llm.interface import _is_content_inspection_failure
from .metering import model_origin, provider_attempt


class PreferenceModel:
    def __init__(self, interface):
        self.interface = interface

    async def __call__(self, call: ModelCall, messages):
        model = self.interface
        if call.allow_client or not model or not model.api_key:
            raise ReviewError("CONFIGURATION")
        try:
            async with openai.AsyncOpenAI(
                api_key=model.api_key, base_url=model.base_url, max_retries=0, timeout=12
            ) as client:
                with model_origin("preference", call.trace_id), provider_attempt("llm", model.model) as report:
                    response = await client.chat.completions.create(
                        model=model.model,
                        messages=messages,
                        temperature=0.25,
                        max_tokens=1800,
                        extra_body={"enable_thinking": False} if model.can_enable_thinking else {},
                        response_format={"type": "json_object"} if model.can_use_json else openai.NOT_GIVEN,
                    )
                    report.body(response)
                    return self._content(response)
        except openai.APIError as error:
            status = getattr(error, "status_code", 0)
            if _is_content_inspection_failure(error):
                raise ReviewError("BLOCKED") from None
            if isinstance(error, openai.APIConnectionError) or status in (408, 429, 500, 502, 503, 504):
                raise ReviewError("TEMPORARY") from None
            raise ReviewError("CONFIGURATION") from None

    @staticmethod
    def _content(response):
        if not response.choices:
            raise ReviewError("INVALID_RESULT")
        choice = response.choices[0]
        if choice.finish_reason == "content_filter":
            raise ReviewError("BLOCKED")
        if choice.finish_reason != "stop":
            raise ReviewError("INVALID_RESULT")
        return choice.message.content
