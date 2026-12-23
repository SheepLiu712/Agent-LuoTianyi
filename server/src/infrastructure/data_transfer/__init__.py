"""迁移格式校验与磁盘暂存归档；调用方负责授权和业务持久化。"""

from ._archive import decode_archive
from ._archive import encode_archive as _encode_archive
from ._blob import FileBlob
from ._render import render_readable as _render_readable
from ._schema import (
    MAX_ARCHIVE_ENTRIES,
    MAX_DATA_JSON_BYTES,
    MAX_ENTRY_BYTES,
    MAX_EXPANDED_BYTES,
    MAX_UPLOAD_BYTES,
    SCOPES,
    TransferFormatError,
    require,
)
from ._v2 import apply_v2_scope

__all__ = [
    "MAX_ARCHIVE_ENTRIES",
    "MAX_DATA_JSON_BYTES",
    "MAX_ENTRY_BYTES",
    "MAX_EXPANDED_BYTES",
    "MAX_UPLOAD_BYTES",
    "TransferFormatError",
    "decode_import",
    "encode_archive",
    "render_readable",
]


def decode_import(data, *, scope="all"):
    """Fully validate an upload, returning detached payload and verified media bytes."""
    try:
        return _decode_import(data, scope)
    except TransferFormatError:
        raise
    except (KeyError, TypeError, ValueError, UnicodeError, RecursionError, OverflowError) as exc:
        raise TransferFormatError("Invalid transfer document structure") from exc


def _decode_import(data, scope):
    require(
        isinstance(data, (bytes, FileBlob)) and 0 < len(data) <= MAX_UPLOAD_BYTES,
        "Empty or oversized transfer upload",
    )
    require(isinstance(scope, str) and scope in SCOPES, "Unknown transfer scope")
    payload, files = decode_archive(data)
    payload = select_scope(payload, scope)
    paths = {row["path"] for row in payload["media"] if row["path"] is not None}
    return payload, {path: content for path, content in files.items() if path in paths}


def select_scope(payload, scope):
    require(scope in SCOPES, "Unknown transfer scope")
    available = payload["scope"]
    require(scope == "all" or available in {scope, "all"}, "Archive does not contain the requested scope")
    effective = available if scope == "all" else scope
    payload["scope"] = effective
    apply_v2_scope(payload, effective, narrowed=effective != available)
    return payload


def encode_archive(payload, files, *, file_backed=False):
    """Create a versioned restoration ZIP with media and SHA-256 manifest."""
    try:
        return _encode_archive(payload, files, file_backed=file_backed)
    except TransferFormatError:
        raise
    except (
        KeyError,
        TypeError,
        ValueError,
        UnicodeError,
        RecursionError,
        OverflowError,
    ) as exc:
        raise TransferFormatError("Invalid native transfer payload") from exc


def render_readable(payload, format):
    """Render a UTF-8 Markdown or TXT copy without reading media paths."""
    try:
        return _render_readable(payload, format)
    except TransferFormatError:
        raise
    except (KeyError, TypeError, ValueError, UnicodeError, RecursionError, OverflowError) as exc:
        raise TransferFormatError("Invalid readable transfer payload") from exc
