"""写入向量及 BM25 所需词项；分词规则来自 benchmark-2.2 的 QwenRag。"""

import math
import re
from collections import Counter

from .records import ChunkRow, LexicalProjection

TOKENIZER_VERSION = "bench22-cjk-unigram-bigram-v1"
RUN_RE = re.compile(r"[一-鿿]+|[A-Za-z0-9]+")


def tokens(text: str) -> list[str]:
    """按固定规则分词，供关键词写入和后续查询共用。"""
    result = []
    for segment in RUN_RE.findall(text.lower()):
        if "一" <= segment[0] <= "鿿":
            result.extend(segment)
            result.extend(segment[i : i + 2] for i in range(len(segment) - 1))
        else:
            result.append(segment)
    return result


def normalized_vectors(rows: list[ChunkRow], vectors: list[list[float]], dimensions: int) -> list[list[float]]:
    """核验响应数量并规范化向量，任何非法结果均拒绝写入。"""
    if not isinstance(vectors, list) or len(vectors) != len(rows):
        raise ValueError("embedding response count does not match fragment count")
    return [normalize(vector, dimensions) for vector in vectors]


def normalize(vector: list[float], dimensions: int) -> list[float]:
    """验证向量维度、数值及模长，并归一化。"""
    if not isinstance(vector, list) or len(vector) != dimensions:
        raise ValueError("embedding dimensions do not match configured index")
    if any(type(v) not in (int, float) or not math.isfinite(v) for v in vector):
        raise ValueError("embedding contains invalid numbers")
    norm = math.hypot(*vector)
    if not math.isfinite(norm) or norm == 0:
        raise ValueError("embedding must have finite nonzero norm")
    return [v / norm for v in vector]


def lexical_rows(rows: list[ChunkRow]) -> list[LexicalProjection]:
    """为片段生成可持久化的词频和长度，不生成向量或最终排名。"""
    return [
        {"id": row["id"], "term_counts": dict(Counter(words)), "token_count": len(words)}
        for row in rows
        for words in [tokens(row["chunk_text"])]
    ]
