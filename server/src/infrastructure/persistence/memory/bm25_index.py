"""以 SQL 就绪片段构建关键词索引；评分与基准 QwenRAG 使用相同公式。"""

import math
from collections import defaultdict

from ._projection import lexical_rows, tokens
from .errors import IndexConfigurationConflict
from .records import ChunkRow, KeywordHit


class BM25Index:
    """每次查询使用独立快照，不共享可被并发查询改写的统计。"""

    def __init__(self, rows: list[ChunkRow]) -> None:
        expected = {r["id"]: r for r in lexical_rows(rows)}
        if any(
            r["term_counts"] != expected[r["id"]]["term_counts"] or r["token_count"] != expected[r["id"]]["token_count"]
            for r in rows
        ):
            raise IndexConfigurationConflict("keyword projection inconsistent; explicit rebuild required")
        self.lengths = {r["id"]: r["token_count"] for r in rows}
        self.postings: dict[str, dict[str, int]] = defaultdict(dict)
        self.average = sum(self.lengths.values()) / len(rows) if rows else 0.0
        for row in rows:
            for word, count in row["term_counts"].items():
                self.postings[word][row["id"]] = count

    def search(self, query: str, allowed_chunk_ids: set[str], limit: int) -> list[KeywordHit]:
        """全体就绪片段决定统计口径，只在授权集合内取前 limit 项。"""
        scores: dict[str, float] = defaultdict(float)
        total = len(self.lengths)
        for word in sorted(set(tokens(query))):
            posting = self.postings.get(word, {})
            idf = math.log(1 + (total - len(posting) + 0.5) / (len(posting) + 0.5))
            for key in posting.keys() & allowed_chunk_ids:
                tf = posting[key]
                scores[key] += idf * tf * 2.5 / (tf + 1.5 * (0.25 + 0.75 * self.lengths[key] / self.average))
        return [KeywordHit(key, score) for key, score in sorted(scores.items(), key=lambda x: (-x[1], x[0]))[:limit]]
