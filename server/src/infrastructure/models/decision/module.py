"""统一注册的决策模块：输入校验、结果编号及计量日志。"""

import asyncio
from dataclasses import asdict

from src.infrastructure.models.metering import model_origin
from src.utils.logger import get_logger

from .interface import DecisionAPIInterface

logger = get_logger(__name__)


class DecisionModule:
    """对业务仅暴露 choose，不把供应商报文或概率带入技能。"""

    def __init__(self, name: str, interface: DecisionAPIInterface) -> None:
        if not isinstance(name, str) or not name.strip():
            raise ValueError("决策模块名称不能为空")
        self.name = name
        self.interface = interface

    async def choose(self, state: str, choices: tuple[str, ...]) -> int:
        """从 2 至 255 个不同非空选项中选择，返回从零开始的编号。"""
        try:
            validate_choice(state, choices)
            with model_origin(self.name):
                response = await self.interface.choose(state, choices)
            if type(response.choice) is not int or not 0 <= response.choice < len(choices):
                raise ValueError("决策模块收到非法选项编号")
            logger.info(
                "决策调用完成 module=%s",
                self.name,
                extra={"decision_metrics": {"module": self.name, **asdict(response)}},
            )
            return response.choice
        except asyncio.CancelledError:
            logger.debug("决策调用取消 module=%s", self.name)
            raise
        except Exception as exc:
            logger.error("决策调用失败 module=%s error=%s", self.name, type(exc).__name__)
            raise


def validate_choice(state: str, choices: tuple[str, ...]) -> None:
    """在网络调用前拒绝无效选择题。"""
    if not isinstance(state, str) or not state.strip():
        raise ValueError("决策 state 必须为非空字符串")
    if not isinstance(choices, tuple) or not 2 <= len(choices) <= 255:
        raise ValueError("决策 choices 必须为 2 至 255 个选项的元组")
    if any(not isinstance(c, str) or not c.strip() for c in choices):
        raise ValueError("决策选项必须为非空字符串")
    if len(set(choices)) != len(choices):
        raise ValueError("决策选项不得重复")
