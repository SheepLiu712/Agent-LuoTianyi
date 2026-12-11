"""按冻结轮次及正式消息身份恢复聊天材料。"""

from src.agent.memory._prepare import prepare
from src.agent.memory.contracts import MemoryInput, MemorySourceRef, TextMemoryMaterial

from .mapping import (
    MATERIAL_FIELDS,
    SONG_WINDOW,
    MappingError,
    freeze_created_at,
    instant,
    legacy_batch,
    material,
    node_target,
    ownership,
    require,
    text_present,
    timestamp,
)
from .sources import decoded

MEDIA_TYPES = {"image", "audio"}
MEDIA_PLACEHOLDERS = {"[图片]", "[语音消息]", "[音频]听不清"}


def displayed(row):
    metadata = decoded(row.get("meta_data"), {})
    return metadata.get("_transfer_external") or metadata.get("_transfer_history_only")


def speaker(row):
    return {"user": "user", "agent": "character", "character": "character"}.get(row.get("source"))


def original_author(row):
    return row.get("user_id") if speaker(row) == "user" else row.get("character_id")


def round_material(message, originals, owner, subject):
    message_id, who = message["message_id"], message["speaker"]
    require(text_present(message_id) and who in ("user", "character"), "unknown_author", "轮次原文缺少身份或作者")
    expected = subject if who == "user" else owner
    require(message.get("speaker_id") == expected, "unknown_author", "轮次作者与所属用户或角色不一致")
    require(text_present(message.get("text")), "missing_text", "冻结轮次原文为空")
    when = instant(message["occurred_at"])
    require(when is not None, "invalid_source", "冻结原文缺少发生时间")
    for original in originals.get(message_id, ()):
        require(not displayed(original), "target_conflict", "展示记录被轮次引用", message_id=message_id)
        require(
            (original.get("character_id"), original.get("user_id"), speaker(original)) == (owner, subject, who),
            "target_conflict",
            "轮次与原文的角色、用户或作者不同",
            message_id=message_id,
        )
        if original.get("type") == "text":
            require(
                original.get("content", "").strip() == message["text"].strip(),
                "target_conflict",
                "轮次与原文正文不同",
                message_id=message_id,
            )
    return TextMemoryMaterial(MemorySourceRef("chat_message", message_id), who, expected, message["text"], when, None)


def round_batch(row, originals, user_ids):
    owner, subject, visibility = ownership(
        row.get("character_id"), row.get("user_id"), "user_character_private", user_ids
    )
    kind = row.get("kind")
    require(kind in ("chat_round", "proactive"), "invalid_source", "未知轮次类型")
    require(row.get("status") in ("completed", "interrupted"), "open_round", "旧轮次尚未结束")
    items = tuple(round_material(m, originals, owner, subject) for m in decoded(row.get("materials_json"), []))
    if not items and kind == "proactive" and row.get("memory_write_state") == "skipped":
        return None
    require(items, "missing_text", "轮次没有正式材料")
    require(any(i.speaker == "user" for i in items) == (kind == "chat_round"), "unknown_author", "轮次参与方错误")
    ref = MemorySourceRef("chat_round", row["round_id"]) if kind == "chat_round" else None
    when = instant(row["occurred_at"])
    require(when is not None, "invalid_source", "轮次缺少时间")
    batch = prepare(MemoryInput(kind, ref, owner, subject, visibility, when, items, None, None), SONG_WINDOW)
    freeze_created_at(batch, when.isoformat())
    return batch


def map_chats(plan, tables, user_ids):
    covered = {}
    originals = {}
    for table in ("conversations", "chat_history_messages"):
        for row in tables[table]:
            originals.setdefault(row["uuid"], []).append(row)

    def accept_round(identity, row):
        batch = round_batch(row, originals, user_ids)
        if batch is None:
            plan.disposition("chat_rounds", identity, row, "empty_proactive")
            return
        refs = [item["source_record_id"] for node in batch.nodes for item in node["material_map"]]
        require(
            len(set(refs)) == len(refs) and not set(refs).intersection(covered),
            "target_conflict",
            "正式原文被多个轮次位置引用",
        )
        target = plan.add(batch)
        for node in batch.nodes:
            for item in node["material_map"]:
                covered[item["source_record_id"]] = node_target(node)
        plan.disposition("chat_rounds", identity, row, "migrated_round", target=target)

    plan.map_rows("chat_rounds", tables["chat_rounds"], lambda r: r.get("round_id"), accept_round)
    collect_existing_round_messages(plan, covered)
    paired = {}
    for table in ("conversations", "chat_history_messages"):
        plan.map_rows(
            table,
            tables[table],
            lambda r: r.get("uuid"),
            lambda identity, row: collect_original(plan, table, identity, row, covered, paired),
        )
    for identity, representations in paired.items():
        migrate_original(plan, identity, representations, user_ids)


def collect_existing_round_messages(plan, covered):
    for node in plan.contents.values():
        if node["content_kind"] not in ("user_turn", "character_turn"):
            continue
        for item in mapped_materials(node):
            if item["source_namespace"] != "chat_message":
                continue
            identity = item["source_record_id"]
            previous = covered.setdefault(identity, node_target(node))
            if previous != node_target(node):
                plan.issue("chat_rounds", identity, "target_conflict", "同一正式原文已被不同内容节点接纳")


def mapped_materials(node):
    source = node["material_map"]
    if isinstance(source, list):
        for item in source:
            if isinstance(item, dict) and MATERIAL_FIELDS <= item.keys() and text_present(item["source_record_id"]):
                yield item


def collect_original(plan, table, identity, row, covered, paired):
    if displayed(row) or row.get("type") == "call":
        require(identity not in covered, "target_conflict", "展示记录或通话总结已被轮次接纳")
        plan.disposition(table, identity, row, "display_only" if displayed(row) else "call_summary_preserved")
        return
    if identity in covered:
        check_covered_original(plan, identity, row, covered[identity])
        plan.disposition(table, identity, row, "covered_by_round", target=covered[identity])
        return
    paired.setdefault(identity, []).append((table, row))


def migrate_original(plan, identity, representations, user_ids):
    try:
        target = original_target(plan, identity, [row for _, row in representations], user_ids)
    except MappingError as exc:
        for table, row in representations:
            plan.block(table, identity, row, exc.code, str(exc), **exc.related)
    except (KeyError, TypeError, ValueError) as exc:
        for table, row in representations:
            plan.block(table, identity, row, "invalid_source", str(exc))
    else:
        reason = "non_textual_media" if target is None else "independent_original"
        for table, row in representations:
            plan.disposition(table, identity, row, reason, target=target)


def original_target(plan, identity, rows, user_ids):
    row = rows[0]  # 认知原文先于展示历史，发生时间以认知原文为准。
    owner, subject, visibility = ownership(
        row.get("character_id"), row.get("user_id"), "user_character_private", user_ids
    )
    author = speaker(row)
    require(author is not None, "unknown_author", "聊天原文作者不明")
    when = timestamp(row.get("timestamp"))
    texts = []
    for representation in rows:
        require(
            (
                representation.get("character_id"),
                representation.get("user_id"),
                speaker(representation),
                representation.get("type"),
            )
            == (owner, subject, author, row.get("type")),
            "target_conflict",
            "同一消息的角色、用户、作者或类型不一致",
        )
        value = original_text(representation)
        if text_present(value):
            texts.append(value)
    if not texts and row.get("type") in MEDIA_TYPES:
        return None
    require(texts, "missing_text", "聊天记录没有可核实的文字原文")
    text = texts[0]
    if row.get("type") == "text":
        require(all(value.strip() == text.strip() for value in texts), "target_conflict", "聊天原文正文不同")
    item = material("chat_message", identity, text, when, speaker=author, speaker_id=original_author(row))
    item.update(legacy_message_type=row.get("type"), original_position=row.get("index"))
    stable_input = {k: row.get(k) for k in ("uuid", "user_id", "character_id", "timestamp", "source", "type", "index")}
    stable_input["content"] = text
    return plan.add(
        legacy_batch(
            owner=owner,
            subject=subject,
            visibility=visibility,
            kind="text_record",
            namespace="chat_message",
            source_id=identity,
            row=stable_input,
            entries=[("original_text", text, [item])],
            occurred_at=when,
        )
    )


def check_covered_original(plan, identity, row, target):
    node = plan.contents[target["content_ids"][0]]
    item = next(value for value in mapped_materials(node) if value["source_record_id"] == identity)
    require(
        (node["owner_character_id"], node["subject_user_id"], item["speaker"], item["speaker_id"])
        == (row.get("character_id"), row.get("user_id"), speaker(row), original_author(row)),
        "target_conflict",
        "已有记忆节点与原文的角色、用户或作者不同",
    )
    if row.get("type") == "text":
        require(
            node["content"][item["start"] : item["end"]].strip() == row.get("content", "").strip(),
            "target_conflict",
            "已有记忆节点与原文正文不同",
        )


def original_text(row):
    kind, content = row.get("type"), row.get("content")
    if not kind or kind in ("text", "sing"):
        return content
    metadata = decoded(row.get("meta_data"), {}) if kind != "image" else {}
    descriptions = (metadata.get("transcript"), metadata.get("sound_description"))
    if kind not in MEDIA_TYPES:
        return descriptions[0] or descriptions[1]
    return next(
        (
            value
            for value in (*descriptions, content)
            if text_present(value) and value.strip() not in MEDIA_PLACEHOLDERS
        ),
        None,
    )
