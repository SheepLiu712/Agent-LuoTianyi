"""只校验输入结构和访问归属，不读取聊天业务状态。"""

import json
from dataclasses import asdict
from datetime import datetime, timezone

from .contracts import (
    DynamicReplyInput,
    MemoryAccess,
    MemoryInput,
    MemorySourceRef,
    SongMemoryMaterial,
    TextMemoryMaterial,
)

DYNAMIC_KINDS = ("dynamic_post", "dynamic_comment")


def identifier(value, name, *, optional=False):
    if value is None and optional:
        return
    if not isinstance(value, str):
        raise TypeError(f"{name} must be a string")
    if not value.strip():
        raise ValueError(f"{name} must not be blank")


def timestamp(value):
    if value is None:
        return
    if not isinstance(value, datetime):
        raise TypeError("occurred_at must be datetime or None")
    if value.tzinfo is None or value.utcoffset() is None:
        raise ValueError("occurred_at must be timezone-aware")


def choice(value, name, allowed):
    if not isinstance(value, str):
        raise TypeError(f"{name} must be a string")
    if value not in allowed:
        raise ValueError(f"unsupported {name}")


def source(value):
    if not isinstance(value, MemorySourceRef):
        raise TypeError("source_ref must be MemorySourceRef")
    choice(
        value.namespace,
        "source namespace",
        (
            "chat_message",
            "chat_round",
            "accepted_fact",
            "legacy_memory",
            "song",
            "citywalk_event",
            "citywalk_report",
            "citywalk_material",
            *DYNAMIC_KINDS,
        ),
    )
    identifier(value.record_id, "record_id")


def material(value, *, citywalk=False):
    if not isinstance(value, TextMemoryMaterial):
        raise TypeError("materials must contain TextMemoryMaterial")
    source(value.source_ref)
    identifier(value.text, "text")
    timestamp(value.occurred_at)
    if value.speaker is not None:
        choice(value.speaker, "speaker", ("user", "character"))
    identifier(value.speaker_id, "speaker_id", optional=value.speaker is None)
    if value.speaker is None and value.speaker_id is not None:
        raise ValueError("speaker and speaker_id must both be present or absent")
    if citywalk:
        choice(value.citywalk_role, "citywalk_role", ("summary", "observation"))
        if value.source_ref.namespace != "citywalk_material" or value.speaker is not None:
            raise ValueError("citywalk materials require citywalk_material and no speaker")
    elif value.citywalk_role is not None:
        raise ValueError("citywalk_role is not supported for this input")


def access_scope(access, value, character_ids):
    identifier(access.character_id, "character_id")
    identifier(access.user_id, "user_id", optional=True)
    identifier(value.owner_character_id, "owner_character_id")
    identifier(value.subject_user_id, "subject_user_id", optional=True)
    if access.character_id not in character_ids or value.owner_character_id != access.character_id:
        raise PermissionError("unknown character or mismatched owner")
    choice(value.visibility, "visibility", ("user_character_private", "user_private", "character_private", "public"))
    if value.visibility in ("user_character_private", "user_private"):
        if value.subject_user_id is None:
            raise ValueError("user-private input requires subject_user_id")
        if value.subject_user_id != access.user_id:
            raise PermissionError("mismatched subject user")
    elif value.subject_user_id is not None:
        raise ValueError("non-user input must not carry subject_user_id")


def input_kind(value):
    if value.kind == "proactive":
        if value.source_ref is not None:
            raise ValueError("proactive source is derived from its first message")
        if any(m.speaker != "character" for m in value.materials):
            raise ValueError("proactive materials must be character messages")
    else:
        source(value.source_ref)
        expected = "chat_round" if value.kind == "chat_round" else "accepted_fact"
        if value.source_ref.namespace != expected:
            raise ValueError("source namespace does not match input kind")
    if value.kind == "chat_round":
        if value.visibility != "user_character_private":
            raise ValueError("chat_round requires user_character_private")
        if not any(m.speaker == "user" for m in value.materials):
            raise ValueError("chat_round requires user materials")
    check_material_kind(value)


def check_material_kind(value):
    for item in value.materials:
        if value.kind in ("chat_round", "proactive"):
            if item.source_ref.namespace != "chat_message" or item.speaker is None:
                raise ValueError("dialogue materials require chat_message and speaker")
        elif item.speaker is not None:
            raise ValueError("accepted_fact materials are statements, not dialogue")


def validate_song(value):
    if value.source_ref is not None or value.visibility != "public":
        raise ValueError("song derives its own source and requires public visibility")
    if len(value.materials) != 1 or not isinstance(value.materials[0], SongMemoryMaterial):
        raise ValueError("song requires exactly one SongMemoryMaterial")
    song = value.materials[0]
    for key in ("song_id", "name", "introduction"):
        identifier(getattr(song, key), key)
    for key in ("lyrics", "uploader"):
        item = getattr(song, key)
        if item is not None and not isinstance(item, str):
            raise TypeError(f"{key} must be a string or None")
    for key in ("aliases", "singers", "lyric_keywords"):
        items = getattr(song, key)
        if not isinstance(items, tuple):
            raise TypeError(f"{key} must be a tuple")
        for item in items:
            identifier(item, key)


def validate_citywalk(value):
    identifier(value.event_id, "event_id")
    source(value.source_ref)
    if value.source_ref.namespace != "citywalk_report" or value.visibility != "character_private":
        raise ValueError("citywalk requires citywalk_report and character_private")


def validate_kind(value):
    if value.kind == "citywalk":
        validate_citywalk(value)
    elif value.event_id is not None:
        raise ValueError("event_id belongs to citywalk")
    if value.kind == "dynamic_comment":
        validate_dynamic_link(value.dynamic_link)
    elif value.dynamic_link is not None:
        raise ValueError("dynamic_link must be None for this input")


def validate_dynamic_link(link):
    if not isinstance(link, DynamicReplyInput):
        raise TypeError("dynamic_comment requires DynamicReplyInput")
    source(link.thread_post_ref)
    source(link.reply_to_ref)
    choice(link.thread_post_ref.namespace, "thread source", ("dynamic_post",))
    choice(link.reply_to_ref.namespace, "reply source", DYNAMIC_KINDS)


def validate_dynamic(value):
    if value.source_ref is not None or len(value.materials) != 1:
        raise ValueError("dynamic input derives its source from exactly one material")
    item = value.materials[0]
    choice(item.source_ref.namespace, "dynamic material source", (value.kind,))
    if item.speaker is None or item.occurred_at is None or item.occurred_at != value.occurred_at:
        raise ValueError("dynamic material requires its original author and timestamp")
    allowed = (
        ("user_character_private",)
        if value.kind == "dynamic_comment"
        else ("public", "user_character_private", "user_private", "character_private")
    )
    choice(value.visibility, "dynamic visibility", allowed)


def check_text_input(value):
    if value.kind in DYNAMIC_KINDS:
        validate_dynamic(value)
    elif value.kind != "citywalk":
        input_kind(value)


def validate(access, value, character_ids):
    if not isinstance(access, MemoryAccess) or not isinstance(value, MemoryInput):
        raise TypeError("write requires MemoryAccess and MemoryInput")
    choice(
        value.kind,
        "memory input kind",
        ("chat_round", "proactive", "accepted_fact", "song", "citywalk", *DYNAMIC_KINDS),
    )
    access_scope(access, value, character_ids)
    timestamp(value.occurred_at)
    if value.occurred_at is None and value.kind != "song":
        raise ValueError("new memory requires occurred_at")
    validate_kind(value)
    if not isinstance(value.materials, tuple):
        raise TypeError("materials must be a tuple")
    if value.kind == "song":
        return validate_song(value)
    if not value.materials:
        raise ValueError("materials must not be empty")
    for item in value.materials:
        material(item, citywalk=value.kind == "citywalk")
    refs = [m.source_ref for m in value.materials]
    if len(set(refs)) != len(refs):
        raise ValueError("duplicate material source")
    check_text_input(value)


def canonical_json(value):
    return json.dumps(
        asdict(value),
        ensure_ascii=False,
        sort_keys=True,
        separators=(",", ":"),
        default=lambda dt: dt.astimezone(timezone.utc).isoformat(),
    )


def contents(value):
    if value.kind in DYNAMIC_KINDS:
        return [(value.kind.removeprefix("dynamic_"), [0])]
    if value.kind == "citywalk":
        return [(item.citywalk_role, [i]) for i, item in enumerate(value.materials)]
    if value.kind == "chat_round":
        groups = [("user_turn", "user"), ("character_turn", "character")]
    else:
        groups = [("character_turn", "character")] if value.kind == "proactive" else [("statement", None)]
    return [
        (kind, [i for i, m in enumerate(value.materials) if m.speaker == speaker])
        for kind, speaker in groups
        if any(m.speaker == speaker for m in value.materials)
    ]
