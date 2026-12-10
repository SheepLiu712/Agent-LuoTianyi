"""依据源快照生成可复核计划，不调用运行时数据库或索引初始化。"""

import json
import time
from collections import Counter
from contextlib import contextmanager
from graphlib import TopologicalSorter
from pathlib import Path
from tempfile import NamedTemporaryFile

from src.infrastructure.persistence.memory._projection import TOKENIZER_VERSION
from src.infrastructure.persistence.memory.schema import acceptances, chunks, contents, objects

from .chat import map_chats
from .legacy import character_claims, map_legacy, ownership
from .mapping import (
    MATERIAL_FIELDS,
    RULE_VERSION,
    SONG_WINDOW,
    MappingError,
    MigrationPlan,
    node_target,
    require,
    text_present,
)
from .sources import (
    citywalk_files,
    decoded,
    ensure_isolated,
    legacy_vectors,
    load_json,
    read_sql,
    rows,
    source_info,
)
from .structured import map_dynamics, map_songs, map_walks

BUSINESS_TABLES = (
    "users",
    "conversations",
    "chat_history_messages",
    "chat_rounds",
    "conversation_contexts",
    "cognitive_maintenance_batches",
    "call_maintenance_batches",
    "call_sessions",
    "memory_event_batches",
    "memory_records",
    "memory_update_records",
    "agent_memory_records",
    "memory_chunks",
    "memory_edges",
    "citywalk_reports",
    "dynamic_posts",
    "dynamic_comments",
)
OLD_CONFIG_KEYS = {
    "explicit_memory_intent": "移除显式记忆意图配置",
    "topic_extractor": "核对旧普通提取器的调用方",
    "embedding_model": "将旧向量库参数映射为显式嵌入模型配置",
    "memory_extractor": "核对旧事实提取配置",
}


def inventory(config, path=()):
    result = []
    if isinstance(config, dict):
        for key, value in sorted(config.items()):
            if key in OLD_CONFIG_KEYS:
                result.append({"path": ".".join((*path, key)), "disposition": OLD_CONFIG_KEYS[key]})
            result.extend(inventory(value, (*path, key)))
    elif isinstance(config, list):
        for position, item in enumerate(config):
            result.extend(inventory(item, (*path, str(position))))
    return result


def load_tables(sources):
    with read_sql(sources.business) as db:
        existing = {row["name"] for row in db.execute("SELECT name FROM sqlite_schema WHERE type='table'")}
        required = {
            "users": {"uuid"},
            "conversations": {"uuid", "user_id", "character_id", "source", "type", "content", "timestamp"},
        }
        for table, columns in required.items():
            names = {row["name"] for row in db.execute(f"PRAGMA table_info({table})")}
            if table not in existing or not columns <= names:
                raise ValueError(f"源业务库缺少必需表或字段（请检查 --database）：{table} {sorted(columns - names)}")
        tables = {table: rows(db, table) for table in BUSINESS_TABLES}
    with read_sql(sources.songs) as db:
        if not db.execute("SELECT 1 FROM sqlite_schema WHERE type='table' AND name='songs'").fetchone():
            raise ValueError("歌曲源缺少 songs 表")
        tables["songs"] = rows(db, "songs")
    return tables, {r["uuid"] for r in tables["users"]}


def copy_canonical(plan, path):
    if path is None:
        return
    maps = {objects.name: plan.objects, acceptances.name: plan.acceptances, contents.name: plan.contents}
    with read_sql(path) as db:
        for table in (objects, acceptances, contents, chunks):
            names = {row["name"] for row in db.execute(f"PRAGMA table_info({table.name})")}
            if names != set(table.c.keys()):
                plan.issue("memory", table.name, "invalid_schema", "已有新版记忆库的四表结构不匹配")
                continue
            for row in rows(db, table.name):
                with canonical_check(plan, row["id"]):
                    target = canonical_target(plan, table, row)
                    if table.name in maps:
                        maps[table.name][row["id"]] = row
                    plan.disposition(f"existing.{table.name}", row["id"], row, "preserved", target=target)


def canonical_target(plan, table, row):
    if table is contents:
        row["material_map"] = decoded(row["material_map"], [])
        return node_target(row)
    if table is acceptances:
        return {"object_id": row["object_id"], "acceptance_id": row["id"], "content_ids": []}
    if table is chunks:
        node = plan.contents.get(row["content_id"])
        if node is None:
            plan.issue("existing.memory_chunks", row["id"], "orphan_chunk", "已有新版片段没有内容节点")
        return node_target(node) if node else None
    return {"object_id": row["id"], "acceptance_id": None, "content_ids": []}


def maintenance_done(row, context, next_batch, order):
    if row.get("status") is not None:
        return row["status"] == "completed"
    target = row.get("target_entry_id")
    scope = (row.get("user_id"), row.get("character_id"))
    if target and next_batch.get((scope, target)):
        return True
    current = context.get(scope)
    if target and target == current:
        return True
    return (
        target in order
        and current in order
        and order[target][0] == order[current][0] == scope
        and (order[target][1] <= order[current][1])
    )


def map_retained(plan, tables):
    contexts = {
        (r["user_id"], r["character_id"]): r.get("maintenance_entry_id") for r in tables["conversation_contexts"]
    }
    chat = tables["cognitive_maintenance_batches"]
    successors = {((r.get("user_id"), r.get("character_id")), r.get("previous_entry_id")): True for r in chat}
    order = {
        r["uuid"]: ((r.get("user_id"), r.get("character_id")), r["index"])
        for r in tables["conversations"]
        if r.get("index") is not None
    }

    def batch(kind, row):
        identity = row["maintenance_id"]
        if maintenance_done(row, contexts, successors, order):
            plan.disposition(kind, identity, row, "maintenance_retained")
        else:
            plan.block(kind, identity, row, "unfinished_maintenance", "旧维护未收尾，须在原版本完成")

    for kind in ("cognitive_maintenance_batches", "call_maintenance_batches"):
        for row in tables[kind]:
            batch(kind, row)
    for kind, id_key in (
        ("users", "uuid"),
        ("conversation_contexts", "id"),
        ("call_sessions", "call_id"),
        ("memory_event_batches", "identity"),
    ):
        for row in tables[kind]:
            identity = row.get(id_key) or row.get("source_id") or row.get("id")
            plan.disposition(kind, identity, row, "business_retained")


def validate_edges(plan, edges, projections):
    def handle(identity, row):
        relation = row.get("relation_type")
        require(relation == "reply_to", "unknown_edge", f"旧关系类型不受支持：{relation}", relation_type=relation)
        source = projections.get(row.get("from_memory_id"))
        target = projections.get(row.get("to_memory_id"))
        source = source or (
            node_target(plan.contents[row["from_memory_id"]]) if row["from_memory_id"] in plan.contents else None
        )
        target = target or (
            node_target(plan.contents[row["to_memory_id"]]) if row["to_memory_id"] in plan.contents else None
        )
        require(source and target, "dangling_reply", "旧回复端点不存在")
        node = plan.contents[source["content_ids"][0]]
        parent = plan.contents[target["content_ids"][0]]
        require(node["object_id"] == parent["object_id"], "cross_thread_reply", "旧回复端点不在同一线程")
        require(node["content_kind"] == "comment", "unknown_edge", "只有评论可携带回复引用")
        require(parent["content_kind"] in ("post", "comment"), "unknown_edge", "回复目标不是帖子或评论")
        require(node["id"] != parent["id"], "cyclic_reply", "旧关系指向自身")
        require(node["reply_to_content_id"] in (None, parent["id"]), "target_conflict", "同一回复具备冲突的父项")
        node["reply_to_content_id"] = parent["id"]
        plan.disposition("memory_edges", identity, row, "linked_reply", target=source, parent_id=parent["id"])

    plan.map_rows("memory_edges", edges, lambda r: r.get("id"), handle)


def ordered_contents(nodes):
    graph = TopologicalSorter()
    for node in nodes.values():
        graph.add(node["id"], *reply_parent(nodes, node))
    return [nodes[identity] for identity in graph.static_order()]


def reply_parent(nodes, node):
    parent = node["reply_to_content_id"]
    if parent is None:
        require(node["content_kind"] != "comment", "dangling_reply", "评论缺少父项", content_id=node["id"])
        return ()
    require(parent in nodes, "dangling_reply", "缺少直接父项", content_id=node["id"], parent_id=parent)
    require(nodes[parent]["object_id"] == node["object_id"], "cross_thread_reply", "回复跨线程", content_id=node["id"])
    require(node["content_kind"] == "comment", "unknown_edge", "只有评论可携带回复引用", content_id=node["id"])
    require(
        nodes[parent]["content_kind"] in ("post", "comment"),
        "unknown_edge",
        "回复目标不是帖子或评论",
        content_id=node["id"],
        parent_id=parent,
    )
    return (parent,)


def unique_rows(plan, items, fields):
    seen = set()
    for row in items:
        with canonical_check(plan, row["id"]):
            key = tuple(row[name] for name in fields)
            require(key not in seen, "target_conflict", "目标唯一键冲突", target_id=row["id"], key=key)
            seen.add(key)


def validate_nodes(plan, user_ids):
    for obj in plan.objects.values():
        with canonical_check(plan, obj["id"]):
            ownership(obj["owner_character_id"], obj["subject_user_id"], obj["visibility"], user_ids)
    for acceptance in plan.acceptances.values():
        with canonical_check(plan, acceptance["id"]):
            obj = plan.objects.get(acceptance["object_id"])
            require(
                obj and obj["owner_character_id"] == acceptance["owner_character_id"],
                "target_conflict",
                "接纳记录与对象的归属不一致",
                target_id=acceptance["id"],
            )
    for node in plan.contents.values():
        with canonical_check(plan, node["id"]):
            validate_node(plan, node, user_ids)
        validate_materials(plan, node)


def validate_node(plan, node, user_ids):
    owner, subject, visibility = ownership(
        node["owner_character_id"], node["subject_user_id"], node["visibility"], user_ids
    )
    obj, acceptance = plan.objects.get(node["object_id"]), plan.acceptances.get(node["acceptance_id"])
    require(
        obj and acceptance and acceptance["object_id"] == obj["id"] and owner == obj["owner_character_id"],
        "target_conflict",
        "内容与对象或接纳外键冲突",
        target_id=node["id"],
    )
    require(
        node["content_kind"] == "comment" or (subject, visibility) == (obj["subject_user_id"], obj["visibility"]),
        "target_conflict",
        "内容与对象的可见范围冲突",
        target_id=node["id"],
    )
    require(text_present(node["content"]), "missing_text", "内容正文为空", target_id=node["id"])
    require(
        type(node["position"]) is int and node["position"] >= 0,
        "invalid_source",
        "内容顺序无效",
        target_id=node["id"],
    )


def validate_materials(plan, node):
    source = node["material_map"]
    if not isinstance(source, list) or not source:
        plan.issue("target", node["id"], "invalid_source", "缺少原文来源范围")
        return
    end, position = 0, -1
    for index, item in enumerate(source):
        with canonical_check(plan, node["id"]):
            require(isinstance(item, dict), "invalid_source", "原文材料需要为字典", material_index=index)
            missing = sorted(MATERIAL_FIELDS - item.keys())
            require(not missing, "invalid_source", "原文材料缺少必需字段", material_index=index, missing_fields=missing)
            require(
                text_present(item["source_namespace"]) and text_present(item["source_record_id"]),
                "invalid_source",
                "原文来源命名空间或记录标识无效",
                material_index=index,
            )
            require(
                end <= item["start"] < item["end"] <= len(node["content"]) and position < item["position"],
                "invalid_source",
                "原文范围或顺序不一致",
                material_index=index,
            )
            require(
                (item["speaker"] is None and item["speaker_id"] is None)
                or (item["speaker"] in ("user", "character") and text_present(item["speaker_id"])),
                "unknown_author",
                "原文作者标识不完整",
                material_index=index,
            )
            end, position = item["end"], item["position"]


def validate_plan(plan, user_ids):
    source_key = ("owner_character_id", "source_namespace", "source_record_id")
    unique_rows(plan, plan.objects.values(), source_key)
    unique_rows(plan, plan.acceptances.values(), source_key)
    unique_rows(plan, plan.contents.values(), ("acceptance_id", "position"))
    validate_nodes(plan, user_ids)
    replies = {}
    for node in plan.contents.values():
        with canonical_check(plan, node["id"]):
            parent = reply_parent(plan.contents, node)
            if parent:
                replies[node["id"]] = parent[0]
    report_reply_cycles(plan, replies)


def report_reply_cycles(plan, replies):
    checked = set()
    for identity in replies:
        path = {}
        current = identity
        while current in replies and current not in checked and current not in path:
            path[current] = len(path)
            current = replies[current]
        if current in path:
            cycle = list(path)[path[current] :]
            plan.issue("target", current, "cyclic_reply", "回复链成环", cycle=cycle)
        checked.update(path)


@contextmanager
def canonical_check(plan, identity):
    try:
        yield
    except MappingError as exc:
        plan.issue("target", identity, exc.code, str(exc), **exc.related)
    except (KeyError, TypeError, ValueError) as exc:
        plan.issue("target", identity, "invalid_source", str(exc))


def report(plan, work):
    work.mkdir(parents=True, exist_ok=True)
    counts = Counter(entry["source_kind"] for entry in plan.dispositions.values())
    for kind in (*BUSINESS_TABLES, "songs", "legacy_vector"):
        counts.setdefault(kind, 0)
    summary = {
        "can_build": plan.can_build,
        "sources": dict(sorted(counts.items())),
        "blocking_issues": sum(issue["severity"] == "blocking" for issue in plan.issues),
        "unresolved_records": sum(entry["reason"] == "blocked" for entry in plan.dispositions.values()),
        "objects": len(plan.objects),
        "acceptances": len(plan.acceptances),
        "contents": len(plan.contents),
    }
    for name, value in {"plan": plan.manifest, "summary": summary}.items():
        write_report(work / f"{name}.json", [json.dumps(value, ensure_ascii=False, indent=2) + "\n"])
    for name, values in {"issues": plan.issues, "dispositions": plan.dispositions.values()}.items():
        write_report(work / f"{name}.jsonl", (json.dumps(value, ensure_ascii=False) + "\n" for value in values))
    return summary


def write_report(path, values):
    with NamedTemporaryFile(dir=path.parent, mode="w", encoding="utf-8", delete=False) as handle:
        temp = Path(handle.name)
        handle.writelines(values)
    try:
        temp.replace(path)
    finally:
        temp.unlink(missing_ok=True)


def compile_plan(sources, config, character_id):
    initial = source_info(sources)
    instance = load_json(sources.config, {})
    evidence = load_json(sources.mapping, {})
    plan = MigrationPlan(
        {
            "rule_version": RULE_VERSION,
            "sources": initial,
            "target_index": config.manifest(),
            "character_id": character_id,
            "source_local_timezone": list(time.tzname),
            "legacy_configuration": inventory(instance),
            "manual_mapping": {key: sorted(entries) for key, entries in evidence.items()},
        }
    )
    if config.chunker_version != SONG_WINDOW or config.tokenizer_version != TOKENIZER_VERSION:
        plan.issue("config", "index", "unsupported_index", "目标必须采用当前分词器和歌曲窗口规则")
    tables, user_ids = load_tables(sources)
    copy_canonical(plan, sources.memory)
    map_business(plan, tables, sources, evidence, user_ids, character_id)
    old_config = {key: value for key, value in character_config(instance)}
    claims = character_claims(plan, old_config, evidence)
    vectors = legacy_vectors(sources.legacy_index, sources.legacy_collection) if sources.legacy_index else []
    check_character_claims(plan, tables, vectors, claims)
    projections = map_legacy(plan, tables, vectors, user_ids, claims)
    validate_edges(plan, tables["memory_edges"], projections)
    validate_plan(plan, user_ids)
    if initial != source_info(sources):
        plan.issue("snapshot", "all", "source_changed", "源文件在读取期间发生变化，须重新取得停写快照")
    return plan


def check_character_claims(plan, tables, vectors, claims):
    known = {
        row.get(key)
        for table, key in (("agent_memory_records", "id"), ("memory_records", "uuid"))
        for row in tables[table]
    }
    known.update(row["id"] for row in vectors)
    for identity in sorted(claims.keys() - known):
        plan.issue("legacy_character_memory_ids", identity, "unknown_identity", "人工核实的角色记录在源快照中不存在")


def character_config(instance):
    if isinstance(instance, dict):
        for key, value in instance.items():
            if key == "legacy_character_memory_ids":
                yield key, value
            else:
                yield from character_config(value)


def map_business(plan, tables, sources, evidence, user_ids, owner):
    map_retained(plan, tables)
    map_chats(plan, tables, user_ids)
    map_songs(plan, tables["songs"], evidence.get("songs", {}), owner)
    walks = tables["citywalk_reports"]
    if sources.citywalk is not None:
        for path in citywalk_files(sources.citywalk):
            value = load_json(path, {})
            walks.extend(value if isinstance(value, list) else [value])
    map_walks(plan, walks, owner)
    map_dynamics(plan, tables, user_ids, evidence.get("dynamics", {}))


def preflight(sources, config, work: Path, *, character_id=None) -> dict:
    ensure_isolated(sources, work)
    return report(compile_plan(sources, config, character_id), work)
