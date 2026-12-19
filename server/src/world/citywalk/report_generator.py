import json
from datetime import datetime
from os import fsync
from pathlib import Path
from tempfile import NamedTemporaryFile
from typing import Any, Dict, List

from src.utils.helpers import ensure_directory
from src.utils.server_paths import resolve_server_path
from src.world.citywalk.history_store import append_citywalk_history
from src.world.citywalk.types import CITYWALK_TIMEZONE, CitywalkSessionResult


def aware_time(value: datetime) -> datetime:
    return value.replace(tzinfo=CITYWALK_TIMEZONE) if value.utcoffset() is None else value


class CitywalkReportGenerator:
    def __init__(
        self, title_prefix: str = "逛街小洛", history_file: str = "data/citywalk_reports/citywalk_history.json"
    ):
        self.title_prefix = title_prefix
        self.history_file = history_file

    def build_payload(self, result: CitywalkSessionResult) -> Dict[str, Any]:
        places: List[str] = [e.poi.name for e in result.events if e.poi and e.poi.name]
        event_cards: List[Dict[str, Any]] = []
        for idx, event in enumerate(result.events, start=1):
            feedback = event.environment_feedback
            observations = (event.poi.name, event.moving_activity, event.poi_activity)
            if feedback.strip() and feedback.strip() not in event.poi_activity:
                observations += (feedback,)
            event_cards.append(
                {
                    "index": idx,
                    "material_key": event.material_key,
                    "occurred_at": aware_time(event.timestamp).isoformat(),
                    "observation": "\n".join(text for text in observations if text.strip()),
                    "time": event.timestamp.strftime("%H:%M"),
                    "poi": {
                        "name": event.poi.name,
                        "address": event.poi.address,
                        "type_name": event.poi.type_name,
                    },
                    "route": {
                        "distance_m": event.route.distance_m,
                        "duration_s": event.route.duration_s,
                    },
                    "reason": event.llm_reason,
                    "moving_activity": event.moving_activity,
                    "poi_activity": event.poi_activity,
                    "environment_feedback": event.environment_feedback,
                    "state": {
                        "energy": [event.energy_before, event.energy_after],
                        "fullness": [event.fullness_before, event.fullness_after],
                        "mood": [event.mood_before, event.mood_after],
                    },
                }
            )

        return {
            "title": self.title_prefix,
            "event_id": result.event_id,
            "report_id": result.report_id,
            "created_at": aware_time(result.created_at).isoformat(),
            "summary": result.diary_text if result.diary_text.strip() else None,
            "summary_occurred_at": (
                aware_time(result.summary_occurred_at).isoformat() if result.diary_text.strip() else None
            ),
            "overview": {
                "province": result.province,
                "city": result.city,
                "selected_destination": result.selected_destination,
                "destination_reason": result.destination_reason,
                "start_location": result.start_location,
                "end_location": result.end_location,
                "total_duration_minutes": result.total_duration_minutes,
                "total_distance_m": result.total_distance_m,
                "energy_left": result.energy_left,
            },
            "places": places,
            "event_cards": event_cards,
            "poi_details": result.poi_details,
            "diary_text": result.diary_text,
        }

    def render(self, result: CitywalkSessionResult) -> str:
        return json.dumps(self.build_payload(result), ensure_ascii=False, indent=2)

    def save(self, result: CitywalkSessionResult, output_dir: str) -> str:
        directory = resolve_server_path(output_dir)
        ensure_directory(directory)
        output_path = directory / f"citywalk_{result.report_id}.json"
        if publish_report(output_path, self.render(result), result.report_id):
            places = [e.poi.name for e in result.events if e.poi and e.poi.name]
            append_citywalk_history(self.history_file, city=result.city, places=places, province=result.province)
        return str(output_path)


def publish_report(path: Path, payload: str, report_id: str) -> bool:
    """先写完临时文件，再用硬链接原子发布且保留已存在的正式报告。"""
    temporary: Path | None = None
    try:
        with NamedTemporaryFile(mode="w", encoding="utf-8", dir=path.parent, delete=False) as output:
            temporary = Path(output.name)
            output.write(payload)
            output.flush()
            fsync(output.fileno())
        try:
            path.hardlink_to(temporary)
        except FileExistsError:
            existing = json.loads(path.read_text(encoding="utf-8"))
            if not isinstance(existing, dict) or existing.get("report_id") != report_id:
                raise ValueError(f"已有城市漫步报告的标识不匹配：{path}")
            return False
        return True
    finally:
        if temporary is not None:
            temporary.unlink(missing_ok=True)
