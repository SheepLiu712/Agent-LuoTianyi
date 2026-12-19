"""写入和离线重建共用的确定性切片规则。"""

from uuid import NAMESPACE_URL, uuid5

from .records import ChunkRow, ContentRow, FragmentInput

WHOLE_CONTENT = "whole-content-v1"
SONG_WINDOWS = "memory-v1-song-window-v1"
TURN_WINDOWS = "turn-2048-v1"
CHUNKER_VERSIONS = frozenset((WHOLE_CONTENT, SONG_WINDOWS, TURN_WINDOWS))
TURN_WINDOW = 2048
TURN_OVERLAP = 128
LYRICS_WINDOW = 256
LYRICS_OVERLAP = 64


def split_content(node: ContentRow, version: str) -> list[FragmentInput]:
    text = node["content"]
    if version == TURN_WINDOWS and node["content_kind"] in ("user_turn", "character_turn"):
        width = TURN_WINDOW
        offsets = range(0, max(1, len(text) - TURN_OVERLAP), width - TURN_OVERLAP)
    elif version in (SONG_WINDOWS, TURN_WINDOWS) and node["content_kind"] == "lyrics":
        width = LYRICS_WINDOW
        step = width - LYRICS_OVERLAP
        offsets = range(0, max(1, len(text) - LYRICS_OVERLAP), step)
    else:
        width = len(text)
        offsets = (0,)
    return [
        {
            "content_id": node["id"],
            "position": position,
            "start_offset": start,
            "end_offset": min(start + width, len(text)),
            "chunk_text": text[start : start + width],
        }
        for position, start in enumerate(offsets)
    ]


def fragment_row(fragment: FragmentInput, config_hash: str) -> ChunkRow:
    key = f"{fragment['content_id']}:{config_hash}:{fragment['position']}"
    return {
        **fragment,
        "id": str(uuid5(NAMESPACE_URL, key)),
        "term_counts": {},
        "token_count": 0,
        "index_config_hash": config_hash,
        "index_state": "pending",
    }
