"""沿用已有模型与规范化规则生成完整用户画像。"""

import re

from src.infrastructure.models.llm.module import LLMModule
from src.utils.logger import get_logger

from .contracts import ProfileHistory

logger = get_logger("UserProfileUpdater")


class UserProfileUpdater:
    def __init__(self, llm_module: LLMModule):
        self.llm = llm_module

    async def update_profile(
        self,
        history: ProfileHistory,
        current_profile: str,
    ) -> str:
        """
        返回值：
        - 空字符串：不需要修改。
        - 非空字符串：新的完整用户画像描述。
        """
        try:
            history_str = "更早对话总结" + history.summary + "\n最近对话：\n" + "\n".join(history.recent_conversation)
            response = await self.llm.generate_response(
                history=history_str or "无",
                current_profile=current_profile or "",
            )
        except Exception as e:
            logger.warning(f"User profile update LLM call failed: {e}")
            return ""

        normalized = self._normalize_response(response)
        if not normalized:
            return ""

        if normalized == (current_profile or "").strip():
            return ""

        return normalized

    def _normalize_response(self, response: str) -> str:
        text = (response or "").strip()
        if not text:
            return ""

        lowered = text.lower()
        no_update_tokens = {
            "no_update",
            "none",
            "null",
            "无需更新",
            "不需要更新",
            "无需修改",
            "不需要修改",
            "无",
            "空",
            "保持不变",
        }
        if lowered in no_update_tokens:
            logger.debug(f"User profile update response indicates no update needed: '{response}'")
            return ""

        # 去掉可能的 markdown 包装
        if text.startswith("```"):
            text = text.strip("`")
            text = re.sub(r"^(text|markdown)\s*", "", text, flags=re.IGNORECASE).strip()

        # 归一化空白
        return "\n".join([line.rstrip() for line in text.splitlines()]).strip()


def validate_profile_history(history: ProfileHistory) -> None:
    if not isinstance(history, ProfileHistory) or not isinstance(history.summary, str):
        raise TypeError("history must be ProfileHistory with a string summary")
    if not isinstance(history.recent_conversation, tuple) or any(
        not isinstance(line, str) for line in history.recent_conversation
    ):
        raise TypeError("recent_conversation must be a tuple of strings")
