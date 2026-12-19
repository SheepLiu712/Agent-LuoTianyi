"""以 SQL 就绪片段构建关键词索引；评分与基准 QwenRAG 使用相同公式。"""

import hashlib
import math
from collections import Counter, defaultdict
from collections.abc import Iterable
from heapq import nsmallest
from sys import intern

from pydantic import ConfigDict, PositiveInt, TypeAdapter, ValidationError

from ._projection import RUN_RE, tokens
from .errors import IndexConfigurationConflict
from .records import KeywordHit, ReadyChunk

_COUNTS = TypeAdapter(dict[str, PositiveInt], config=ConfigDict(strict=True))


def _read_counts(row: ReadyChunk, *, verify_text: bool) -> dict[str, int]:
    """首载沿用写入时的词频。外部变更或增量更新仍逐行核对正文。"""
    try:
        counts = _COUNTS.validate_json(row.raw_terms)
    except ValidationError as error:
        raise IndexConfigurationConflict("invalid keyword projection; explicit rebuild required") from error
    if (
        "" in counts
        or row.token_count != sum(counts.values())
        or (not counts and RUN_RE.search(row.chunk_text.lower()))
        or (verify_text and counts != Counter(tokens(row.chunk_text)))
    ):
        raise IndexConfigurationConflict("keyword projection inconsistent; explicit rebuild required")
    return counts


class BM25Index:
    """按就绪片段维护全库统计。由 MemoryStore 协调独占更新与并发只读评分。"""

    def __init__(self, rows: list[ReadyChunk]) -> None:
        self.lengths: dict[str, int] = {}
        self.postings: dict[str, dict[str, int]] = defaultdict(dict)
        self._terms: dict[str, tuple[str, ...]] = {}
        self._fingerprints: dict[str, tuple[bytes, bytes, int]] = {}
        self._total_length = 0
        self.replace_snapshot(rows)

    def replace_snapshot(self, rows: Iterable[ReadyChunk], *, verify_text: bool = True) -> None:
        """先验证所有变化，再移除已删除的片段。校验失败不能使用旧分数。"""
        remaining = set(self.lengths)
        batch = []
        for row in rows:
            remaining.discard(row.id)
            batch.append(row)
            if len(batch) == 4096:
                self.update(batch, verify_text=verify_text)
                batch.clear()
        self.update(batch, verify_text=verify_text)
        self.discard(remaining)

    def discard(self, ids: Iterable[str]) -> None:
        for key in ids:
            if key in self.lengths:
                self._remove(key)

    def update(self, rows: list[ReadyChunk], *, verify_text: bool = True) -> None:
        """按片段身份幂等更新。相同 ID 的正文或词频被改写时仍须核验。"""
        changed = []
        for row in rows:
            fingerprint = (
                hashlib.sha256(row.chunk_text.encode()).digest(),
                hashlib.sha256(row.raw_terms).digest(),
                row.token_count,
            )
            if self._fingerprints.get(row.id) == fingerprint:
                continue
            counts = _read_counts(row, verify_text=verify_text)
            changed.append((row, fingerprint, counts))
        for row, fingerprint, counts in changed:
            if row.id in self.lengths:
                self._remove(row.id)
            self._fingerprints[row.id] = fingerprint
            self._terms[row.id] = tuple(map(intern, counts))
            self.lengths[row.id] = row.token_count
            self._total_length += row.token_count
            for word, count in counts.items():
                self.postings[intern(word)][row.id] = count

    def _remove(self, key: str) -> None:
        self._total_length -= self.lengths.pop(key)
        del self._fingerprints[key]
        for word in self._terms.pop(key):
            posting = self.postings[word]
            del posting[key]
            if not posting:
                del self.postings[word]

    def search(self, query: str, allowed_chunk_ids: set[str], limit: int) -> list[KeywordHit]:
        """全体就绪片段决定统计口径，只在授权集合内取前 limit 项。"""
        scores: dict[str, float] = defaultdict(float)
        total = len(self.lengths)
        average = self._total_length / total if total else 0.0
        for word in sorted(set(tokens(query))):
            posting = self.postings.get(word, {})
            idf = math.log(1 + (total - len(posting) + 0.5) / (len(posting) + 0.5))
            for key in posting.keys() & allowed_chunk_ids:
                tf = posting[key]
                scores[key] += idf * tf * 2.5 / (tf + 1.5 * (0.25 + 0.75 * self.lengths[key] / average))
        return [KeywordHit(key, score) for key, score in nsmallest(limit, scores.items(), key=lambda x: (-x[1], x[0]))]
