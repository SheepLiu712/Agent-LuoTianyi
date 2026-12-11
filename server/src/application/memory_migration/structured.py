"""按正式来源身份恢复歌曲、漫步和动态。"""

from collections import defaultdict

from src.agent.memory._prepare import prepare
from src.agent.memory.contracts import DynamicReplyInput, MemoryInput, MemorySourceRef, TextMemoryMaterial
from src.infrastructure.persistence.memory.batches import batch_identity, song_batch, song_hash
from src.infrastructure.persistence.memory.records import AcceptedSong

from .legacy import ownership
from .mapping import SONG_WINDOW, freeze_created_at, instant, require, text_present
from .sources import decoded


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
    def handle(report_id, row):
        event_id = row.get("event_id")
        require(text_present(event_id), "unknown_identity", "漫步缺少活动标识")
        owner, _, visibility = ownership(
            row.get("character_id") or row.get("owner_character_id") or default_owner, None, "character_private", None
        )
        cards = decoded(row.get("event_cards"), [])
        materials = [
            walk_material(card.get("material_key"), card.get("observation"), card.get("occurred_at"), "observation")
            for card in cards
        ]
        if text_present(row.get("summary")):
            materials.append(
                walk_material(
                    f"{event_id}:summary",
                    row["summary"],
                    row.get("summary_occurred_at") or row.get("created_at"),
                    "summary",
                )
            )
        require(materials, "missing_text", "漫步没有可恢复的摘要或见闻")
        require(len({m.source_ref for m in materials}) == len(materials), "target_conflict", "漫步报告重复引用材料")
        value = MemoryInput(
            "citywalk",
            MemorySourceRef("citywalk_report", report_id),
            owner,
            None,
            visibility,
            instant(row["created_at"]),
            tuple(sorted(materials, key=lambda m: m.occurred_at)),
            event_id,
            None,
        )
        batch = prepare(value, SONG_WINDOW)
        freeze_created_at(batch, value.occurred_at.isoformat())
        target = plan.add(batch)
        plan.disposition(
            "citywalk_reports",
            report_id,
            row,
            "migrated_walk" if cards else "summary_only_details_unavailable",
            target=target,
            owner=owner,
            event_id=event_id,
        )

    plan.map_rows("citywalk_reports", rows, lambda r: r.get("report_id"), handle)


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


def dynamic_owner(plan, row, kind, mappings):
    owner = row.get("author_id") if row.get("author_type") == "agent" else row.get("owner_character_id")
    candidates = {
        acceptance["owner_character_id"]
        for acceptance in plan.acceptances.values()
        if (acceptance["source_namespace"], acceptance["source_record_id"]) == (kind, row["id"])
    }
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
        require(
            row.get("status") == "published" and row.get("memory_policy") != "disabled",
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


def map_dynamics(plan, tables, user_ids, mappings):
    posts = {row["id"]: row for row in tables["dynamic_posts"]}
    comments = {row["id"]: row for row in tables["dynamic_comments"]}
    included = {}

    def handle(identity, row):
        if not dynamic_selected(row):
            return
        comment = "dynamic_id" in row
        chain = dynamic_chain(row, posts, comments) if comment else [row]
        if not chain:
            return
        owner = dynamic_owner(plan, row, "dynamic_comment" if comment else "dynamic_post", mappings)
        for member, target in insert_chain(plan, chain, owner, user_ids):
            kind = "dynamic_comments" if "dynamic_id" in member else "dynamic_posts"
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
