"""按正式来源身份恢复歌曲、漫步和动态。"""

import re
from collections import defaultdict
from datetime import date, datetime, time, timedelta
from zoneinfo import ZoneInfo

from src.agent.memory._prepare import prepare
from src.agent.memory.contracts import DynamicReplyInput, MemoryInput, MemorySourceRef, TextMemoryMaterial
from src.infrastructure.persistence.memory.batches import batch_identity, song_batch, song_hash
from src.infrastructure.persistence.memory.records import AcceptedSong

from .mapping import SONG_WINDOW, freeze_created_at, instant, ownership, require, text_present
from .sources import decoded

WALK_TIMEZONE = ZoneInfo("Asia/Shanghai")


def song_source(entry):
    return (entry.get("source"), entry.get("external_song_id"))


def song_evidence(plan, candidates, mappings):
    proven = {}
    for row in candidates:
        identity = row["uuid"]
        if identity not in mappings:
            continue
        entry = mappings[identity]
        try:
            require(isinstance(entry, dict), "invalid_song_evidence", "歌曲裁决须为对象")
            source = song_source(entry)
            require(
                all(text_present(value) for value in (*source, entry.get("evidence"))),
                "invalid_song_evidence",
                "歌曲裁决必须记录来源、外部歌曲标识及证据",
            )
            require(
                source not in proven,
                "song_source_conflict",
                "同一采集身份关联了不同 UUID",
                candidates=[proven.get(source), identity],
            )
            proven[source] = identity
        except ValueError as exc:
            plan.issue("songs", identity, exc.code, str(exc), **exc.related)
    for identity in mappings.keys() - {row["uuid"] for row in candidates}:
        plan.issue("songs", identity, "unknown_song_uuid", "人工清单引用了不存在的原歌曲 UUID")
    return set(proven.values())


def map_songs(plan, rows, mappings, supplied_owner):
    by_name = defaultdict(list)
    for row in rows:
        by_name[str(row.get("name") or "").strip().casefold()].append(row)
    proven = song_evidence(plan, rows, mappings)

    def handle(identity, row):
        matches = by_name[str(row.get("name") or "").strip().casefold()]
        unresolved = [m for m in matches if m["uuid"] not in proven]
        require(
            len(matches) == 1 or not unresolved,
            "ambiguous_song",
            "同名历史歌曲缺少来源裁决",
            candidates=[
                {k: candidate.get(k) for k in ("uuid", "name", "uploader", "singers")} for candidate in matches
            ],
        )
        batch, song = song_rows(plan, identity, row, supplied_owner)
        target = plan.add(batch)
        plan.songs[identity] = song
        plan.disposition(
            "songs",
            identity,
            row,
            "migrated_song",
            target=target,
            owner=song.owner,
            source_evidence=mappings.get(identity),
        )

    plan.map_rows("songs", rows, lambda r: r.get("uuid"), handle)


def song_rows(plan, identity, row, supplied_owner):
    object_id, _ = batch_identity(None, "song", identity)
    owner = row.get("index_owner") or plan.objects.get(object_id, {}).get("owner_character_id") or supplied_owner
    require(text_present(owner), "unknown_ownership", "未配置歌曲接纳角色")
    require(
        text_present(row.get("name")) and text_present(row.get("introduction")),
        "missing_text",
        "歌曲缺少歌名或简介",
    )
    singers = decoded(row.get("singer_names"), None)
    if singers is None:
        singers = (row.get("singers") or "").split(",") if row.get("singers") else ()
    record = {
        "uuid": identity,
        "name": row["name"],
        "introduction": row["introduction"],
        "lyrics": row.get("lyrics") or None,
        "uploader": row.get("uploader") or None,
        "singers": tuple(singers),
        "aliases": tuple(decoded(row.get("aliases"), [])),
        "lyric_keywords": tuple(decoded(row.get("lyric_keywords"), [])),
    }
    require(
        row.get("memory_object_id") in (None, object_id),
        "target_conflict",
        "歌曲库与记忆库对象标识冲突",
    )
    song = AcceptedSong(record, owner, row.get("occurred_at"), row.get("input_hash") or song_hash(record), object_id)
    batch = song_batch(song, SONG_WINDOW)
    freeze_created_at(batch, song.occurred_at)
    return batch, song


def map_walks(plan, rows, default_owner):
    reports = defaultdict(dict)

    def handle(report_id, row):
        legacy = not row.get("event_id") and "diary_text" in row
        event_id = report_id if legacy else row.get("event_id")
        require(text_present(event_id), "unknown_identity", "漫步缺少活动标识")
        owner = row.get("character_id") or row.get("owner_character_id") or default_owner
        created = walk_time(row["created_at"])
        city = row.get("city") or decoded(row.get("overview"), {}).get("city")
        # 旧向量写入器以报告生成时间减 18 小时后的日期登记活动。
        day = (created - timedelta(hours=18)).date() if legacy else created.date()
        recorded_date = row.get("citywalk_date") or day.isoformat()
        occurred = datetime.combine(date.fromisoformat(recorded_date), time.min, WALK_TIMEZONE) if legacy else created
        cards = decoded(row.get("event_cards"), [])
        materials = [
            walk_observation(report_id, card, index, occurred.date(), legacy)
            for index, card in enumerate(cards, start=1)
        ]
        summary = row.get("summary") or (row.get("diary_text") if legacy else None)
        if text_present(summary):
            materials.append(
                walk_material(
                    f"{event_id}:summary",
                    summary,
                    walk_time(row["summary_occurred_at"]) if row.get("summary_occurred_at") else occurred,
                    "summary",
                )
            )
        target = add_walk(plan, report_id, event_id, owner, occurred, materials, created_at=created)
        plan.disposition(
            "citywalk_reports",
            report_id,
            row,
            "migrated_walk" if cards else "summary_only_details_unavailable",
            target=target,
            owner=owner,
            event_id=event_id,
        )
        report = {"event_id": event_id, "target": target, "city": city, "materials": materials}
        reports[owner, "report_id", report_id][report_id] = report
        reports[owner, "event_id", event_id][report_id] = report
        reports[owner, "date", recorded_date][report_id] = report

    plan.map_rows("citywalk_reports", rows, lambda r: r.get("report_id") or r.get("id"), handle)
    return reports


def walk_time(value):
    when = datetime.fromisoformat(value)
    return when.replace(tzinfo=WALK_TIMEZONE) if when.utcoffset() is None else when.astimezone(WALK_TIMEZONE)


def walk_observation(report_id, card, index, day, legacy):
    if not legacy or card.get("material_key"):
        return walk_material(card.get("material_key"), card.get("observation"), card.get("occurred_at"), "observation")
    when = datetime.combine(day, time.fromisoformat(card["time"]), WALK_TIMEZONE)
    parts = (card.get("poi", {}).get("name"), *(card.get(k) for k in ("moving_activity", "poi_activity")))
    feedback = card.get("environment_feedback")
    if text_present(feedback) and feedback.strip() not in (card.get("poi_activity") or ""):
        parts += (feedback,)
    observation = "\n".join(text for text in parts if text_present(text))
    return walk_material(f"{report_id}:observation:{index}", observation, when, "observation")


def add_walk(plan, report_id, event_id, owner, occurred_at, materials, *, created_at):
    owner, _, visibility = ownership(owner, None, "character_private", None)
    require(materials, "missing_text", "漫步没有可恢复的摘要或见闻")
    require(len({m.source_ref for m in materials}) == len(materials), "target_conflict", "漫步报告重复引用材料")
    value = MemoryInput(
        "citywalk",
        MemorySourceRef("citywalk_report", report_id),
        owner,
        None,
        visibility,
        instant(occurred_at),
        tuple(sorted(materials, key=lambda m: m.occurred_at)),
        event_id,
        None,
    )
    batch = prepare(value, SONG_WINDOW)
    freeze_created_at(batch, instant(created_at).isoformat())
    return plan.add(batch)


def walk_vector_owner(row, verified_owner):
    metadata = row["metadata"]
    candidates = [
        owner
        for owner in (
            row.get("owner_character_id"),
            metadata.get("owner_character_id"),
            metadata.get("character_id"),
            verified_owner,
        )
        if owner is not None
    ]
    require(all(text_present(owner) for owner in candidates), "unknown_ownership", "旧漫步向量的角色标识无效")
    owners = set(candidates)
    require(len(owners) <= 1, "unknown_ownership", "旧漫步向量的角色归属证据冲突", characters=sorted(owners))
    return next(iter(owners), None)


def walk_report_match(reports, owner, metadata):
    report_id = metadata.get("report_id")
    activity_id, event_id = metadata.get("activity_id"), metadata.get("event_id")
    require(not (activity_id and event_id) or activity_id == event_id, "target_conflict", "旧漫步向量的活动标识冲突")
    event_id = activity_id or event_id
    if text_present(report_id):
        report = reports.get((owner, "report_id", report_id), {}).get(report_id)
        require(
            report is None or not text_present(event_id) or report["event_id"] == event_id,
            "target_conflict",
            "旧漫步向量的报告标识与活动标识冲突",
            report_id=report_id,
            event_id=event_id,
        )
        return report
    if text_present(event_id):
        matches = list(reports.get((owner, "event_id", event_id), {}).values())
    else:
        city, day = metadata.get("city"), metadata.get("citywalk_date")
        matches = [
            report
            for report in reports.get((owner, "date", day), {}).values()
            if (not city or report["city"] == city)
            and report_contains_walk_text(report, metadata.get("chroma:document"))
        ]
    return matches[0] if len(matches) == 1 else None


def report_contains_walk_text(report, document):
    if not text_present(document):
        return False
    # 旧漫步写入器的逐站回退文本采用“时分 地点 见闻”。
    text = " ".join(re.sub(r"^\s*\d{2}:\d{2}\s+", "", document).split())
    if not text:
        return False
    for material in report["materials"]:
        if text.replace(" ", "") in "".join(material.text.split()):
            return True
        if material.citywalk_role == "observation":
            place, _, details = material.text.partition("\n")
            core = text.removeprefix(" ".join(place.split()) + " ")
            if core != text and core.replace(" ", "") in "".join(details.split()):
                return True
    return False


def map_walk_vector(plan, identity, row, owner, reports):
    metadata = row["metadata"]
    owner = owner or plan.manifest["character_id"]
    require(text_present(owner), "unknown_ownership", "旧漫步向量缺少已核实角色，请指定 --character-id")
    report = walk_report_match(reports, owner, metadata)
    if report is not None:
        plan.disposition(
            "legacy_vector",
            identity,
            row,
            "covered_by_citywalk_report",
            target=report["target"],
            owner=owner,
            event_id=report["event_id"],
        )
        return
    text = metadata.get("chroma:document")
    require(text_present(text), "orphan_vector", "孤立漫步向量没有可验证正文")
    when = datetime.combine(date.fromisoformat(metadata["citywalk_date"]), time.min, WALK_TIMEZONE)
    report_id = f"vector_store:{identity}"
    summary = walk_material(f"{report_id}:summary", text, when, "summary")
    target = add_walk(plan, report_id, report_id, owner, when, [summary], created_at=when)
    plan.disposition("legacy_vector", identity, row, "summary_only_details_unavailable", target=target, owner=owner)


def walk_material(identity, text, timestamp, kind):
    require(text_present(identity), "unknown_identity", "漫步材料缺少标识")
    require(text_present(text), "missing_text", "漫步材料缺少正文")
    when = instant(timestamp)
    require(when is not None, "invalid_source", "漫步材料缺少发生时间")
    return TextMemoryMaterial(MemorySourceRef("citywalk_material", identity), None, None, text, when, kind)


def dynamic_selected(row):
    return (
        row.get("status") == "published"
        and row.get("author_type") != "system"
        and row.get("memory_policy") != "disabled"
        and (row.get("author_type") == "agent" or row.get("memory_status") == "written")
    )


def dynamic_owner(owners, row, kind, mappings):
    owner = row.get("author_id") if row.get("author_type") == "agent" else row.get("owner_character_id")
    candidates = set(owners.get((kind, row["id"]), ()))
    entry = mappings.get(row["id"], {})
    if owner:
        candidates.add(owner)
    if text_present(entry.get("evidence")) and entry.get("character_id"):
        candidates.add(entry["character_id"])
    require(len(candidates) == 1, "unknown_ownership", "动态的接纳角色未知或冲突", characters=sorted(candidates))
    return candidates.pop()


def dynamic_chain(row, posts, comments):
    root = posts.get(row["dynamic_id"])
    require(root is not None, "dangling_reply", "缺少动态根帖", root_id=row["dynamic_id"])
    if root.get("author_type") == "system":
        return []
    chain, visited = [], set()
    current = row
    while current is not None:
        identity = current["id"]
        require(identity not in visited, "cyclic_reply", "评论父链成环", parent_id=identity)
        require(current["dynamic_id"] == root["id"], "cross_thread_reply", "直接父项属于其他线程", parent_id=identity)
        visited.add(identity)
        chain.append(current)
        parent = current.get("parent_comment_id")
        current = comments.get(parent)
        require(parent is None or current is not None, "dangling_reply", "缺少直接父项", parent_id=parent)
    return [root, *reversed(chain)]


def dynamic_batch(row, root, owner, user_ids):
    comment = "dynamic_id" in row
    kind = "dynamic_comment" if comment else "dynamic_post"
    author = {"user": "user", "agent": "character"}.get(row.get("author_type"))
    require(author and text_present(row.get("author_id")), "unknown_author", "动态缺少可核实作者")
    require(author != "user" or row["author_id"] == row.get("owner_user_id"), "unknown_author", "作者归属冲突")
    require(text_present(row.get("content")), "missing_text", "动态缺少正式正文")
    when = instant(row.get("created_at"))
    require(when is not None, "invalid_source", "动态缺少正式发布时间")
    visibility = dynamic_visibility(row, comment)
    subject = None if visibility == "public" else row.get("owner_user_id")
    ownership(owner, subject, visibility, user_ids)
    ref = MemorySourceRef(kind, row["id"])
    link = parent_link(root, row) if comment else None
    batch = prepare(
        MemoryInput(
            kind,
            None,
            owner,
            subject,
            visibility,
            when,
            (TextMemoryMaterial(ref, author, row["author_id"], row["content"], when, None),),
            None,
            link,
        ),
        SONG_WINDOW,
    )
    freeze_created_at(batch, when.isoformat())
    return batch


def dynamic_visibility(row, comment):
    if comment:
        return "user_character_private"
    value = row.get("visibility")
    require(value in ("global", "private", "public", "user_private"), "unknown_ownership", "动态可见范围未知")
    if value in ("global", "public"):
        return "public"
    return "user_private" if value == "user_private" or row.get("author_type") == "user" else "user_character_private"


def parent_link(root, row):
    post = MemorySourceRef("dynamic_post", root["id"])
    parent = row.get("parent_comment_id")
    return DynamicReplyInput(post, MemorySourceRef("dynamic_comment", parent) if parent else post)


def insert_chain(plan, chain, owner, user_ids):
    root = chain[0]
    parent = None
    for row in chain:
        # 旧版角色正式发布的内容关闭了重复提取，仅在已接纳回复需要父链时补齐。
        own_parent = row is not chain[-1] and row.get("author_type") == "agent" and row.get("author_id") == owner
        require(
            row.get("status") == "published" and (row.get("memory_policy") != "disabled" or own_parent),
            "inaccessible_reply",
            "动态父链包含不可接纳记录",
            record_id=row["id"],
        )
        require(
            root.get("visibility") in ("global", "public") or row.get("owner_user_id") == root.get("owner_user_id"),
            "inaccessible_reply",
            "评论所属用户无权读取根帖",
            record_id=row["id"],
        )
        require(
            parent is None or parent["subject_user_id"] in (None, row.get("owner_user_id")),
            "inaccessible_reply",
            "评论所属用户无权读取直接父项",
            record_id=row["id"],
        )
        batch = dynamic_batch(row, root, owner, user_ids)
        batch.nodes[0]["reply_to_content_id"] = parent["id"] if parent else None
        target = plan.add(batch)
        parent = batch.nodes[0]
        yield row, target


def dynamic_owners(plan):
    owners = {}
    for acceptance in plan.acceptances.values():
        namespace = acceptance["source_namespace"]
        if namespace in ("dynamic_post", "dynamic_comment"):
            owners.setdefault((namespace, acceptance["source_record_id"]), set()).add(acceptance["owner_character_id"])
    return owners


def map_dynamics(plan, tables, user_ids, mappings):
    posts = {row["id"]: row for row in tables["dynamic_posts"]}
    comments = {row["id"]: row for row in tables["dynamic_comments"]}
    included = {}
    owners = dynamic_owners(plan)

    def handle(identity, row):
        if not dynamic_selected(row):
            return
        comment = "dynamic_id" in row
        chain = dynamic_chain(row, posts, comments) if comment else [row]
        if not chain:
            return
        owner = dynamic_owner(owners, row, "dynamic_comment" if comment else "dynamic_post", mappings)
        for member, target in insert_chain(plan, chain, owner, user_ids):
            kind = "dynamic_comments" if "dynamic_id" in member else "dynamic_posts"
            owners.setdefault((kind[:-1], member["id"]), set()).add(owner)
            targets = included.setdefault((kind, member["id"]), [])
            if target not in targets:
                targets.append(target)

    for kind in ("dynamic_posts", "dynamic_comments"):
        plan.map_rows(kind, tables[kind], lambda r: r.get("id"), handle)
    for kind in ("dynamic_posts", "dynamic_comments"):
        for row in tables[kind]:
            identity = row["id"]
            targets = included.get((kind, identity), [])
            if (kind, identity) not in plan.dispositions:
                plan.disposition(
                    kind,
                    identity,
                    row,
                    "migrated_dynamic" if targets else "business_only",
                    target=targets[0] if targets else None,
                    additional_targets=targets[1:],
                )
