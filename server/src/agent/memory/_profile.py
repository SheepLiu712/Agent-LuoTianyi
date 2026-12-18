"""仅将有对话依据的局部变更合并到旧画像。"""

import json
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

        try:
            return _apply_changes(response, current_profile or "", history.recent_conversation)
        except ValueError as exc:
            logger.warning("画像变更无效，本轮不写入: %s", exc)
            return ""


def _apply_changes(response: str, current: str, recent: tuple[str, ...]) -> str:
    """校验整批变更，原文位置始终以同一份旧画像为准。"""
    if not isinstance(response, str):
        raise ValueError("模型未返回文本")
    if response.strip().lower() in {"no_update", "无需更新"}:
        return ""
    data = json.loads(response)
    if not isinstance(data, dict) or set(data) != {"add", "correct"}:
        raise ValueError("需要新增和纠正两组变更")
    if not all(isinstance(group, list) for group in data.values()):
        raise ValueError("变更必须是数组")

    statements = _user_statements(recent)
    edits = [_correction(item, current, statements) for item in data["correct"]]
    additions = [_validated_fact(item, statements, {"new", "quote"}) for item in data["add"]]
    return _merge(current, edits, additions)


def _user_statements(recent: tuple[str, ...]) -> list[str]:
    # 普通聊天、通话及批量历史的来源标记不同，角色回复不能充当用户自述。
    statements = []
    for line in recent:
        # 通话旧格式可能把用户和已播放的角色回复放在同一个轮次。
        utterance = line.split("\n角色：", 1)[0]
        match = re.match(r"^(?:\[[^\]]+\] )?(?:user(?:/[^:]+)?|用户)[:：][ \t]*(.*)", utterance, re.DOTALL)
        if match:
            statements.append(match[1])
    return statements


def _validated_fact(item: object, statements: list[str], fields: set[str]) -> str:
    if not isinstance(item, dict) or set(item) != fields:
        raise ValueError("变更字段不符合约定")
    if not all(isinstance(value, str) and value.strip() for value in item.values()):
        raise ValueError("变更字段必须是非空文本")
    quote = item["quote"].strip()
    if not any(quote in statement for statement in statements):
        raise ValueError("未在用户原话中找到引文")
    return item["new"].strip()


def _correction(item: dict, current: str, statements: list[str]) -> tuple[int, int, str]:
    new = _validated_fact(item, statements, {"old", "new", "quote"})
    old, quote = item["old"].strip(), item["quote"].strip()
    if re.search(r"[，,。；;、\n]", old) or current.count(old) != 1:
        raise ValueError("修正必须唯一定位到一个旧事实")
    if not any(old in statement and quote in statement for statement in statements):
        raise ValueError("用户未在纠正时提及被替换的旧事实")
    start = current.index(old)
    return start, start + len(old), new


def _merge(current: str, edits: list[tuple[int, int, str]], additions: list[str]) -> str:
    result = current
    boundary = len(current)
    for start, end, new in sorted(edits, reverse=True):
        if end > boundary:
            raise ValueError("修正范围重叠")
        result = result[:start] + new + result[end:]
        boundary = start
    for addition in additions:
        if addition not in current and addition not in result and not any(new in addition for _, _, new in edits):
            separator = "。" if result and result[-1] not in "。；！？" else ""
            result += separator + addition
    if len(result) > 200:
        raise ValueError("合并后超过 200 字")
    return result if result != current else ""


def validate_profile_history(history: ProfileHistory) -> None:
    if not isinstance(history, ProfileHistory) or not isinstance(history.summary, str):
        raise TypeError("history must be ProfileHistory with a string summary")
    if not isinstance(history.recent_conversation, tuple) or any(
        not isinstance(line, str) for line in history.recent_conversation
    ):
        raise TypeError("recent_conversation must be a tuple of strings")
