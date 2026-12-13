"""重新读取来源和目标，独立核对正本及向量和 BM25 关键词投影。"""

import json
import math
from itertools import zip_longest

from src.infrastructure.persistence.memory._projection import lexical_rows
from src.infrastructure.persistence.memory._transfer import batches
from src.infrastructure.persistence.memory.chroma_index import ChromaMemoryIndex
from src.infrastructure.persistence.memory.schema import acceptances, chunks, contents, objects
from src.utils.database_schema import require_song_schema

from .build import check_outputs, fragments_for
from .mapping import require, stable_row
from .plan import compile_plan, ordered_contents
from .sources import decoded, digest, read_sql, rows


def check_reports(plan, work):
    expected = [plan.dispositions.values(), plan.issues]
    for filename, values in zip(("dispositions.jsonl", "issues.jsonl"), expected):
        with (work / filename).open(encoding="utf-8") as stream:
            for original, line in zip_longest(values, stream):
                require(
                    original is not None and line is not None and digest(original) == digest(json.loads(line)),
                    "audit_mismatch",
                    f"预检报告与源数据不同：{filename}",
                )
    require(
        digest(plan.manifest) == digest(json.loads((work / "plan.json").read_text(encoding="utf-8"))),
        "audit_mismatch",
        "预检计划与源数据不同",
    )
    unresolved = sum(entry["reason"] == "blocked" for entry in plan.dispositions.values())
    require(plan.can_build and not unresolved, "unresolved_records", "存在未裁决源记录或阻断项")


def canonical_snapshot(db, plan, config):
    require(not db.execute("PRAGMA foreign_key_check").fetchall(), "foreign_key", "目标正本存在无效外键")
    require(db.execute("PRAGMA integrity_check").fetchone()[0] == "ok", "integrity", "目标记忆库完整性检查失败")
    pairs = ((objects, plan.objects), (acceptances, plan.acceptances), (contents, plan.contents))
    for table, expected in pairs:
        count = 0
        for source in db.execute(f'SELECT * FROM "{table.name}"'):
            row = dict(source)
            if table is contents:
                row["material_map"] = decoded(row["material_map"], [])
                require(
                    row["index_state"] == "ready" and row["index_config_hash"] == config.config_hash,
                    "pending_index",
                    "内容索引未就绪",
                )
            original = expected.get(row["id"])
            require(
                original is not None and stable_row(row) == stable_row(original),
                "canonical_mismatch",
                f"目标正本与来源映射不同：{table.name}",
            )
            count += 1
        require(count == len(expected), "canonical_mismatch", f"目标正本与来源映射不同：{table.name}")
    return plan.contents


def check_fragments(db, nodes, config, path):
    index = ChromaMemoryIndex(path, config)
    count = db.execute(f'SELECT count(*) FROM "{chunks.name}"').fetchone()[0]
    require(index.collection.count() == count, "vector_mismatch", "向量数量与片段数不同")
    checked = 0
    for group in batches(nodes.values(), 400):
        placeholders = ",".join("?" for _ in group)
        records = db.execute(
            f'SELECT * FROM "{chunks.name}" WHERE content_id IN ({placeholders})', [row["id"] for row in group]
        )
        actual = {row["id"]: dict(row) for row in records}
        projected = fragments_for(group, config)
        expected = {r["id"]: {**r, **lex, "index_state": "ready"} for r, lex in zip(projected, lexical_rows(projected))}
        for row in actual.values():
            row["term_counts"] = decoded(row["term_counts"], {})
        require(actual == expected, "bm25_mismatch", "片段范围或 BM25 关键词投影不一致")
        checked += len(actual)
        check_vectors(index, config, nodes, actual.values())
    require(checked == count, "bm25_mismatch", "存在未核对的片段")
    return checked


def check_vectors(index, config, nodes, fragments):
    for batch in batches(fragments, 512):
        ids = [row["id"] for row in batch]
        index.verify(batch, [nodes[row["content_id"]] for row in batch])
        saved = index.collection.get(ids=ids, include=["embeddings"])
        vectors = saved["embeddings"]
        require(
            len(vectors) == len(batch)
            and all(
                len(vector) == config.dimensions and math.isclose(math.hypot(*vector), 1.0, rel_tol=1e-5)
                for vector in vectors
            ),
            "vector_mismatch",
            "向量维度、模长或覆盖范围不正确",
        )


def check_business(sources, paths, plan):
    with read_sql(sources.business) as source, read_sql(paths["business"]) as target:
        tables = source.execute("SELECT name FROM sqlite_schema WHERE type='table' AND name NOT LIKE 'sqlite_%'")
        for table in tables:
            name = table["name"]
            require(rows(source, name) == rows(target, name), "business_mismatch", f"业务正本副本不同：{name}")
    with read_sql(sources.songs) as source:
        original = {row["uuid"]: row for row in rows(source, "songs")}
    with read_sql(paths["songs"]) as target:
        require_song_schema(target, target_only=True)
        saved = {row["uuid"]: row for row in rows(target, "songs")}
    require(saved.keys() == plan.songs.keys(), "song_mismatch", "歌曲副本 UUID 集合不一致")
    for identity, song in plan.songs.items():
        check_song(saved[identity], original[identity], song)


def check_song(row, source, song):
    record = song.record
    # Accepted rows keep their original structured singer field. Newly bound rows materialize it from the plan.
    singer_names = (
        list(record["singers"]) if source.get("input_hash") is None else decoded(source.get("singer_names"), None)
    )
    expected = {
        "name": record["name"],
        "safe_name": source["safe_name"],
        "introduction": record["introduction"],
        "lyrics": record["lyrics"],
        "uploader": source["uploader"],
        "singers": source["singers"],
        "singer_names": singer_names,
        "aliases": list(record["aliases"]),
        "lyric_keywords": list(record["lyric_keywords"]),
        "occurred_at": song.occurred_at,
        "index_state": "ready",
        "memory_object_id": song.object_id,
        "input_hash": song.input_hash,
        "index_owner": song.owner,
    }
    actual = {
        **row,
        "lyrics": row["lyrics"] or None,
        "singer_names": decoded(row["singer_names"], None),
        "aliases": decoded(row["aliases"], []),
        "lyric_keywords": decoded(row["lyric_keywords"], []),
    }
    different = [field for field, value in expected.items() if actual[field] != value]
    require(
        not different,
        "song_mismatch",
        f"歌曲副本和来源计划不一致：{', '.join(different)}",
        song_id=record["uuid"],
    )


def verify(sources, config, work, target, *, character_id=None):
    paths = check_outputs(sources, work, target)
    plan = compile_plan(sources, config, character_id)
    check_reports(plan, work)
    plan.dispositions.clear()
    receipt = json.loads(paths["receipt"].read_text(encoding="utf-8"))
    require(
        receipt == {"plan_hash": digest(plan.manifest), "rule_version": plan.manifest["rule_version"]},
        "audit_mismatch",
        "迁移登记与当前计划不符",
    )
    paths["verified"].unlink(missing_ok=True)
    with read_sql(paths["memory"]) as db:
        nodes = canonical_snapshot(db, plan, config)
        object_count, acceptance_count = len(plan.objects), len(plan.acceptances)
        plan.objects.clear()
        plan.acceptances.clear()
        ordered_contents(nodes)
        fragments = check_fragments(db, nodes, config, paths["index"])
    check_business(sources, paths, plan)
    with paths["verified"].open("x", encoding="utf-8") as marker:
        marker.write(receipt["plan_hash"])
    return {
        "unresolved_records": 0,
        "objects": object_count,
        "acceptances": acceptance_count,
        "contents": len(nodes),
        "fragments": fragments,
        "replies": sum(node["reply_to_content_id"] is not None for node in nodes.values()),
        "vector_ready": fragments,
        "bm25_ready": fragments,
    }
