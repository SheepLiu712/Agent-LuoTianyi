"""同步历史的用户视图和有界媒体探测，不暴露理解内容及设备路径。"""

from uuid import UUID

from src.domain.agent import MediaRef
from src.domain.call import CallContent, CallEndReason, CallOutcome
from src.infrastructure.media import MediaResolutionError
from src.infrastructure.media.media_resolver import MediaResolutionErrorCode


class HistoryQueryService:
    def __init__(self, history, resolver):
        self.history = history
        self.resolver = resolver

    def page(self, user_id, character_id, epoch, **parameters):
        page = self.history.page(user_id, character_id, epoch, **parameters)
        page["items"] = [self._item(user_id, row) for row in page["items"]]
        return page

    def _item(self, user_id, row):
        data = row.pop("data")
        row["media"] = []
        purpose = {"image": "image", "audio": "user_audio"}.get(row["type"])
        if purpose:
            info = self._inspect(user_id, row["type"], data)
            row["media"].append(self._status(purpose, info, data))
        if row["type"] == "call":
            call = CallContent(
                call_id=UUID(data["call_id"]),
                outcome=CallOutcome(data["outcome"]),
                active_duration_ms=int(data["active_duration_ms"]),
                summary=data.get("summary"),
                end_reason=CallEndReason(data["end_reason"]),
            )
            row["content"] = call.render_for_history()
            row.update(call_id=data["call_id"], outcome=data["outcome"], active_duration_ms=call.active_duration_ms)
        return row

    def _inspect(self, user_id, kind, data):
        media_id = data.get("media_id")
        if not media_id:
            return None
        try:
            return self.resolver.inspect(MediaRef(media_id=media_id), owner_user_id=user_id, expected_kind=kind)
        except MediaResolutionError as error:
            if error.code in {
                MediaResolutionErrorCode.UNKNOWN,
                MediaResolutionErrorCode.EMPTY,
                MediaResolutionErrorCode.UNAUTHORIZED,
                MediaResolutionErrorCode.NOT_CONFIGURED,
            }:
                return None
            raise

    @staticmethod
    def _status(purpose, info, data):
        result = {"purpose": purpose, "available": info is not None}
        if purpose == "user_audio":
            result["duration_ms"] = data.get("duration_ms", 0)
        if info is not None:
            result.update(mime_type=info.mime_type, byte_length=info.byte_length)
        return result

    def statuses(self, user_id, character_id, epoch, items):
        rows = self.history.media_rows(user_id, character_id, epoch, [item["message_uuid"] for item in items])
        results = []
        for item in items:
            row = rows.get(item["message_uuid"])
            purpose = item["purpose"]
            kind = {"image": "image", "user_audio": "audio"}.get(purpose)
            data = row["data"] if row is not None and row["type"] == kind else {}
            info = self._inspect(user_id, kind, data) if kind else None
            results.append({"message_uuid": item["message_uuid"], **self._status(purpose, info, data)})
        return {"history_epoch": epoch, "items": results}

    def download(self, user_id, character_id, epoch, message_uuid, purpose):
        rows = self.history.media_rows(user_id, character_id, epoch, [message_uuid])
        row = rows.get(message_uuid)
        kind = {"image": "image", "user_audio": "audio"}.get(purpose)
        if row is None or kind is None or row["type"] != kind:
            return None
        return self._inspect(user_id, kind, row["data"])
