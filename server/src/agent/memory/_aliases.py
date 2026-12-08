"""在原查询后补充管理员确认的名称。"""

import re

from src.infrastructure.config.public_aliases import PublicTermAlias
from src.utils.logger import get_logger

logger = get_logger(__name__)


def term_pattern(term: str) -> str:
    """连续英文或数字需要词界；中文称谓允许直接出现在句子中。"""
    left = r"(?<![a-zA-Z0-9_])" if term[0].isascii() and term[0].isalnum() else ""
    right = r"(?![a-zA-Z0-9_])" if term[-1].isascii() and term[-1].isalnum() else ""
    return left + re.escape(term) + right


class PublicAliases:
    def __init__(self, entries: tuple[PublicTermAlias, ...]) -> None:
        self._names = {entry.alias: entry.canonical_name for entry in entries}
        terms = sorted(self._names, key=lambda term: (-len(term), term))
        self._pattern = re.compile("|".join(map(term_pattern, terms))) if terms else None

    def expand(self, text: str) -> str:
        if self._pattern is None:
            return text
        pairs = tuple(dict.fromkeys((match[0], self._names[match[0]]) for match in self._pattern.finditer(text)))
        if pairs:
            logger.debug("memory public alias matched=%s", pairs)
        names = dict.fromkeys(name for _, name in pairs)
        added = [name for name in names if re.search(term_pattern(name), text) is None]
        if not added:
            return text
        return "\n".join((text, *added))
