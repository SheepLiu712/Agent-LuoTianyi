"""
事件存储层：基于 SQL 数据库的持久化存储。
提供事件的增删改查、基于触发条件的查询、通知记录管理等功能。
"""

from __future__ import annotations

import json
import threading
import uuid
from datetime import date, datetime, timedelta, timezone
from typing import TYPE_CHECKING, Any, Callable, Dict, List, Optional, Tuple

from sqlalchemy.exc import IntegrityError
from sqlalchemy.orm import Session

from src.domain.model_call import ModelCall
from src.infrastructure.models.llm.module import LLMModule
from src.infrastructure.persistence.database.event_models import (
    UnifiedEventType,
    check_trigger_condition,
    db_event_to_dict,
    get_default_trigger_conditions,
    parse_trigger_conditions,
    serialize_trigger_conditions,
)
from src.infrastructure.persistence.database.redis_buffer import RedisBuffer
from src.infrastructure.persistence.database.sql_database import Event, EventNotification
from src.utils.logger import get_logger
from src.utils.lunar_date import (
    FIXED_SOLAR_HOLIDAYS,
    LUNAR_HOLIDAYS_MMDD,
    get_lunar_mmdd,
    is_lunar_new_year_eve,
    lunar_to_solar,
)

if TYPE_CHECKING:
    from sqlalchemy.orm import Session

    from src.infrastructure.models.service import LLMService


class EventStore:
    """
    基于 SQL 数据库的事件存储系统。
    封装对 Event 和 EventNotification 表的操作。

    内部缓存策略：
    - get_all_events / get_events_due_for_trigger 的结果在当前自然日内不变，
      以次日 00:00 为自动过期时间。
    - 任何写操作（add / update / remove / mark_notified）会立即清空缓存。
    """

    def __init__(
        self,
        config: Dict[str, Any],
        sql_session_factory: Callable[[], Session],
        redis_buffer: RedisBuffer,
        llm_module: Optional[LLMModule] = None,
    ):
        self.config = config
        self.logger = get_logger(__name__)
        self.sql_session_factory = sql_session_factory
        _ = redis_buffer  # not used now, but kept for future use
        self.llm_module = llm_module

        # 日级缓存
        self._cache_lock = threading.Lock()
        self._all_events_cache: Optional[List[Dict[str, Any]]] = None
        self._due_events_cache: Dict[tuple[date, str], List[Tuple[Dict[str, Any], str]]] = {}
        self._cache_date: Optional[date] = None
        self._cache_generation = 0

    def create_llm_module(self, llm_service: "LLMService"):
        llm_module_config = self.config.get("llm_module")
        if not llm_module_config:
            return
        self.llm_module = llm_service.register_llm_module("FindMatchingEvent", llm_module_config)

    # ── 缓存工具 ─────────────────────────────────────────────

    def _cache_valid(self) -> bool:
        """缓存是否在当前自然日内有效。"""
        return self._cache_date is not None and self._cache_date == date.today()

    def _invalidate_cache(self) -> None:
        with self._cache_lock:
            self._cache_generation += 1
            self._all_events_cache = None
            self._due_events_cache = {}
            self._cache_date = None

    def _get_session(self) -> Session:
        return self.sql_session_factory()

    # ── 事件查询 ─────────────────────────────────────────────

    def get_all_events(self) -> List[Dict[str, Any]]:
        """获取所有活跃事件（带日级缓存，次日 00:00 自动刷新）。"""
        with self._cache_lock:
            if self._cache_valid() and self._all_events_cache is not None:
                return self._all_events_cache
            cache_generation = self._cache_generation
            cache_date = date.today()

        db = self._get_session()
        try:
            rows = db.query(Event).filter(Event.is_active.is_(True)).all()
            result = [db_event_to_dict(r) for r in rows]
            with self._cache_lock:
                if self._cache_generation == cache_generation and date.today() == cache_date:
                    self._all_events_cache = result
                    self._cache_date = cache_date
            return result
        finally:
            db.close()

    def get_event_by_id(self, event_id: str) -> Optional[Dict[str, Any]]:
        """通过 ID 获取事件。"""
        db = self._get_session()
        try:
            row = db.query(Event).filter(Event.id == event_id, Event.is_active.is_(True)).first()
            return db_event_to_dict(row) if row else None
        finally:
            db.close()

    def get_events_by_type(self, event_type: str) -> List[Dict[str, Any]]:
        """按事件类型获取事件。"""
        db = self._get_session()
        try:
            rows = (
                db.query(Event)
                .filter(
                    Event.event_type == event_type,
                    Event.is_active.is_(True),
                )
                .all()
            )
            return [db_event_to_dict(r) for r in rows]
        finally:
            db.close()

    def get_citywalk_events(self, character: str, day: date) -> List[Dict[str, Any]]:
        """按角色和北京时间自然日读取仍有效的公开漫步事实。"""
        start = datetime.combine(day, datetime.min.time())
        db = self._get_session()
        try:
            rows = (
                db.query(Event)
                .filter(
                    Event.character == character,
                    Event.event_type == UnifiedEventType.TRAVEL.value,
                    Event.source == "world_citywalk",
                    Event.is_active.is_(True),
                    Event.is_personal.is_(False),
                    Event.start_datetime >= start,
                    Event.start_datetime < start + timedelta(days=1),
                )
                .order_by(Event.start_datetime, Event.id)
                .all()
            )
            return [db_event_to_dict(row) for row in rows]
        except Exception:
            self.logger.exception("读取城市漫步事实失败 character=%s day=%s", character, day)
            raise
        finally:
            db.close()

    def get_events_for_user(self, user_id: str) -> List[Dict[str, Any]]:
        """获取对特定用户有意义的所有事件（公开事件 + personal事件）。"""
        db = self._get_session()
        try:
            rows = (
                db.query(Event)
                .filter(
                    Event.is_active.is_(True),
                    (Event.is_personal.is_(False)) | (Event.target_user_id == user_id),
                )
                .all()
            )
            return [db_event_to_dict(r) for r in rows]
        finally:
            db.close()

    # ── 去重匹配（精确 + LLM 双路径）────────────────────────

    @staticmethod
    def _local_naive_datetime(value: Optional[datetime]) -> Optional[datetime]:
        """Store event wall times as naive Beijing time, as expected by SQL DateTime."""
        if value is None:
            return None
        if value.tzinfo is not None and value.utcoffset() is not None:
            value = value.astimezone(timezone(timedelta(hours=8)))
        return value.replace(tzinfo=None)

    def _find_matching_event_exact(
        self,
        title: str,
        start_datetime: Optional[datetime] = None,
        date_mmdd: Optional[str] = None,
        character: str = "luotianyi",
        threshold_days: int = 2,
    ) -> Optional[Dict[str, Any]]:
        """精确标题匹配（LLM 不可用或 system 事件时的回退路径）。"""
        db = self._get_session()
        try:
            rows = (
                db.query(Event)
                .filter(
                    Event.title == title,
                    Event.character == character,
                    Event.is_active.is_(True),
                )
                .all()
            )
            for row in rows:
                if start_datetime and row.start_datetime:
                    row_date = self._local_naive_datetime(row.start_datetime).date()
                    candidate_date = self._local_naive_datetime(start_datetime).date()
                    diff = abs((row_date - candidate_date).days)
                    if diff <= threshold_days:
                        return db_event_to_dict(row)
                if date_mmdd and row.date_mmdd == date_mmdd:
                    return db_event_to_dict(row)
            return None
        finally:
            db.close()

    async def _find_matching_event_with_llm(
        self,
        title: str,
        description: str,
        event_type: str,
        start_datetime: Optional[datetime],
        date_mmdd: Optional[str],
        character: str = "luotianyi",
    ) -> Optional[Dict[str, Any]]:
        """
        LLM 驱动的模糊匹配：缩小候选集后用 LLM 判断是否同一事件。
        返回匹配的 event_dict（附带 _merged_description 字段），或 None。
        """

        if self.llm_module is None:
            return None

        db = self._get_session()
        try:
            rows = (
                db.query(Event)
                .filter(
                    Event.event_type == event_type,
                    Event.character == character,
                    Event.is_active.is_(True),
                )
                .all()
            )

            reference_date = self._event_reference_date(start_datetime, date_mmdd)
            candidates = self._event_candidates_in_window(rows, reference_date)
            if not candidates:
                return None

            candidates_json = json.dumps(
                [
                    {
                        "id": row.id,
                        "character": row.character or "luotianyi",
                        "title": row.title,
                        "description": row.description or "",
                        "event_type": row.event_type,
                        "start_datetime": row.start_datetime.isoformat() if row.start_datetime else "",
                        "end_datetime": row.end_datetime.isoformat() if row.end_datetime else "",
                        "date_mmdd": row.date_mmdd or "",
                        "source": row.source or "",
                    }
                    for row in candidates
                ],
                ensure_ascii=False,
            )

            raw_result = await self._request_event_match(
                title, description, event_type, start_datetime, date_mmdd, candidates_json
            )
            parsed = self._parse_event_match(raw_result)
            if not isinstance(parsed, dict) or not parsed.get("match"):
                return None
            matched_id = str(parsed.get("matched_id") or "").strip()
            if not matched_id:
                return None

            matched_row = (
                db.query(Event)
                .filter(
                    Event.id == matched_id,
                    Event.character == character,
                    Event.is_active.is_(True),
                )
                .first()
            )
            if matched_row is None:
                self.logger.warning(f"LLM matched non-existent event id={matched_id}")
                return None

            matched_dict = db_event_to_dict(matched_row)
            merged_description = str(parsed.get("merged_description") or "").strip()
            matched_dict["_merged_description"] = merged_description or description
            return matched_dict
        finally:
            db.close()

    @staticmethod
    def _event_reference_date(start_datetime, date_mmdd):
        if start_datetime is not None:
            return start_datetime.date()
        if not date_mmdd:
            return None
        try:
            month, day = [int(part) for part in date_mmdd.split("-", 1)]
            return date(date.today().year, month, day)
        except (TypeError, ValueError):
            return None

    @staticmethod
    def _event_candidates_in_window(rows, reference_date):
        if reference_date is None:
            return rows
        window_start = reference_date - timedelta(days=7)
        window_end = reference_date + timedelta(days=7)
        candidates = []
        for row in rows:
            row_date = EventStore._event_row_date(row, reference_date.year)
            if row_date is not None and window_start <= row_date <= window_end:
                candidates.append(row)
        return candidates

    @staticmethod
    def _event_row_date(row, reference_year):
        if row.start_datetime is not None:
            return row.start_datetime.date()
        if not row.date_mmdd:
            return None
        try:
            month, day = [int(part) for part in row.date_mmdd.split("-", 1)]
            return date(reference_year, month, day)
        except (TypeError, ValueError):
            return None

    async def _request_event_match(self, title, description, event_type, start_datetime, date_mmdd, candidates):
        payload = {
            "title": title,
            "description": description or "",
            "event_type": event_type,
            "start_time": start_datetime.isoformat() if start_datetime else "",
            "date_mmdd": date_mmdd or "",
            "candidates": candidates,
        }
        call = ModelCall.task()
        try:
            return await self.llm_module.generate_response(call=call, **payload)
        except TypeError:
            return await self.llm_module.generate_response(payload, call=call)

    def _parse_event_match(self, raw_result):
        if isinstance(raw_result, dict):
            raw_text = raw_result.get("content") or raw_result.get("text") or json.dumps(raw_result, ensure_ascii=False)
        else:
            raw_text = str(raw_result or "")
        raw_text = raw_text.strip()
        if not raw_text:
            return None
        try:
            return json.loads(raw_text)
        except json.JSONDecodeError:
            self.logger.warning(f"LLM dedup returned invalid JSON: {raw_text[:200]}")
            return None

    async def find_matching_event(
        self,
        title: str,
        start_datetime: Optional[datetime] = None,
        date_mmdd: Optional[str] = None,
        description: str = "",
        event_type: str = "general",
        source: str = "",
        character: str = "luotianyi",
        threshold_days: int = 2,
    ) -> Optional[Dict[str, Any]]:
        """
        查找匹配的事件（去重用）。
        - source 为 "system" 时直接走精确匹配（节假日去重）
        - LLM 可用时走 LLM 模糊匹配；不可用时降级精确匹配
        """
        # system 事件（节假日等）走精确匹配，避免不必要的 LLM 调用
        if source == "system" or self.llm_module is None:
            return self._find_matching_event_exact(
                title=title,
                start_datetime=start_datetime,
                date_mmdd=date_mmdd,
                character=character,
                threshold_days=threshold_days,
            )

        # LLM 路径
        result = await self._find_matching_event_with_llm(
            title=title,
            description=description,
            event_type=event_type,
            start_datetime=start_datetime,
            date_mmdd=date_mmdd,
            character=character,
        )
        if result is not None:
            return result

        # LLM 无匹配或降级 → 精确匹配兜底
        return self._find_matching_event_exact(
            title=title,
            start_datetime=start_datetime,
            date_mmdd=date_mmdd,
            character=character,
            threshold_days=threshold_days,
        )

    def get_events_due_for_trigger(
        self,
        character: str,
        today: Optional[date] = None,
    ) -> List[tuple]:
        """
        获取指定角色今天需要触发通知的所有事件（带日级缓存，次日 00:00 自动刷新）。
        返回 List[Tuple[Dict[str, Any], str]]，每条记录包含 (event_dict, trigger_key)。
        """
        today = today or date.today()
        character = character or "luotianyi"
        cache_key = (today, character)
        with self._cache_lock:
            if self._cache_valid() and cache_key in self._due_events_cache:
                return self._due_events_cache[cache_key]
            cache_generation = self._cache_generation
            cache_date = date.today()

        db = self._get_session()
        try:
            rows = (
                db.query(Event)
                .filter(
                    Event.is_active.is_(True),
                    Event.character == character,
                )
                .all()
            )
            due_events = []
            for row in rows:
                conditions = parse_trigger_conditions(row.trigger_conditions or "[]")
                event_start_date = row.start_datetime.date() if row.start_datetime else None
                event_end_date = row.end_datetime.date() if row.end_datetime else None
                is_lunar = row.date_type == "lunar"

                for condition_key in conditions:
                    if check_trigger_condition(
                        condition_key=condition_key,
                        event_start_date=event_start_date,
                        event_end_date=event_end_date,
                        event_date_mmdd=row.date_mmdd,
                        event_is_lunar=is_lunar,
                        event_is_recurring=row.is_recurring or False,
                        today=today,
                    ):
                        due_events.append((db_event_to_dict(row), condition_key))
                        break  # 同一事件只需触发一次触发条件
            with self._cache_lock:
                if self._cache_generation == cache_generation and date.today() == cache_date:
                    self._due_events_cache[cache_key] = due_events
                    self._cache_date = cache_date
            return due_events
        finally:
            db.close()

    # ── 事件写入 ─────────────────────────────────────────────

    async def add_event(self, event_data: Dict[str, Any]) -> Optional[str]:
        """添加新事件到数据库。如果已存在匹配事件则更新。"""
        event_data = dict(event_data)
        for key in ("start_datetime", "end_datetime"):
            event_data[key] = self._local_naive_datetime(event_data.get(key))
        title = event_data.get("title", "")
        start_datetime = event_data.get("start_datetime")
        date_mmdd = event_data.get("date_mmdd")
        description = event_data.get("description", "")
        event_type = event_data.get("event_type", UnifiedEventType.GENERAL.value)
        source = event_data.get("source", "")
        character = event_data.get("character", "luotianyi")

        existing = await self.find_matching_event(
            title=title,
            start_datetime=start_datetime,
            date_mmdd=date_mmdd,
            description=description,
            event_type=event_type,
            source=source,
            character=character,
        )
        if existing:
            merged_desc = existing.pop("_merged_description", None)
            self.logger.info(f"Event already exists, updating: {title} (id={existing['id']})")
            self._update_event(existing["id"], event_data, merged_description=merged_desc)
            self._invalidate_cache()
            return None

        db = self._get_session()
        try:
            # ...existing code...
            event_type = event_data.get("event_type", UnifiedEventType.GENERAL.value)
            try:
                evt_enum = UnifiedEventType(event_type)
            except ValueError:
                evt_enum = UnifiedEventType.GENERAL
            trigger_conditions = event_data.get(
                "trigger_conditions",
                get_default_trigger_conditions(evt_enum),
            )

            new_event = Event(
                id=event_data.get("id", str(uuid.uuid4())),
                character=character,
                event_type=event_type,
                title=title,
                description=event_data.get("description", ""),
                user_id=event_data.get("user_id"),
                date_type=event_data.get("date_type", "solar"),
                date_mmdd=date_mmdd,
                start_datetime=start_datetime,
                end_datetime=event_data.get("end_datetime"),
                duration_minutes=event_data.get("duration_minutes"),
                trigger_conditions=serialize_trigger_conditions(
                    trigger_conditions
                    if isinstance(trigger_conditions, list)
                    else get_default_trigger_conditions(evt_enum)
                ),
                is_recurring=event_data.get("is_recurring", False),
                is_personal=event_data.get("is_personal", False),
                target_user_id=event_data.get("target_user_id"),
                source=event_data.get("source", ""),
                source_url=event_data.get("source_url", ""),
                source_platform=event_data.get("source_platform", ""),
            )
            db.add(new_event)
            db.commit()
            self._invalidate_cache()
            self.logger.info(f"Added new event: {title} (id={new_event.id}, type={event_type})")
            return new_event.id
        except Exception as e:
            db.rollback()
            self.logger.error(f"Failed to add event: {e}")
            raise
        finally:
            db.close()

    def _update_event(
        self,
        event_id: str,
        event_data: Dict[str, Any],
        merged_description: Optional[str] = None,
    ) -> None:
        """
        更新已有事件。
        - 时间字段（start_datetime / end_datetime）始终以新值为准直接覆盖
        - 若提供 merged_description（LLM 合并结果），覆盖 description
        - 其他字段：新值覆盖
        """
        db = self._get_session()
        try:
            row = db.query(Event).filter(Event.id == event_id).first()
            if row is None:
                return
            # 先处理 description：优先使用 LLM 合并结果
            if merged_description:
                row.description = merged_description
            for key, value in event_data.items():
                if hasattr(row, key) and value is not None:
                    if key == "trigger_conditions" and isinstance(value, list):
                        setattr(row, key, serialize_trigger_conditions(value))
                    elif key == "id":
                        # id 不可改
                        continue
                    elif key == "description":
                        if not merged_description:
                            setattr(row, key, value)
                    else:
                        setattr(row, key, value)
            row.updated_at = datetime.now()
            db.commit()
            self._invalidate_cache()
        except Exception as e:
            db.rollback()
            self.logger.error(f"Failed to update event {event_id}: {e}")
            raise
        finally:
            db.close()

    def remove_event(self, event_id: str) -> bool:
        """软删除事件（标记为不活跃）。"""
        db = self._get_session()
        try:
            row = db.query(Event).filter(Event.id == event_id).first()
            if row:
                row.is_active = False
                row.updated_at = datetime.now()
                db.commit()
                self._invalidate_cache()
                return True
            return False
        except Exception as e:
            db.rollback()
            self.logger.error(f"Failed to remove event {event_id}: {e}")
            return False
        finally:
            db.close()

    # ── 过期事件清理 ─────────────────────────────────────────

    def purge_expired_events(self, today: Optional[date] = None) -> int:
        """
        清理已过期的事件：将 is_active 标记为 False。

        规则：
        - 周期性事件（is_recurring=True）：永不过期，不清除
        - 非周期性事件：
          - 有 end_datetime：end_datetime < today → 过期
          - 只有 start_datetime：start_datetime + 1 天 < today → 过期
          - 只有 date_mmdd（无具体日期）：保留（无法判定年份）
        - 保留 source="user" 的用户个人事件（生日/纪念日常年有效）
        """
        today = today or date.today()
        db = self._get_session()
        purged = 0
        try:
            rows = (
                db.query(Event)
                .filter(
                    Event.is_active.is_(True),
                    Event.is_recurring.is_(False),
                    Event.source != "user",
                )
                .all()
            )
            for row in rows:
                expired = False
                if row.end_datetime is not None:
                    if row.end_datetime.date() < today:
                        expired = True
                elif row.start_datetime is not None:
                    # 给一天缓冲，避免当天的事件被误清
                    if row.start_datetime.date() + __import__("datetime").timedelta(days=1) < today:
                        expired = True
                # 仅有 date_mmdd 无具体 datetime 的，跳过不清除

                if expired:
                    row.is_active = False
                    row.updated_at = datetime.now()
                    purged += 1

            if purged:
                db.commit()
                self._invalidate_cache()
                self.logger.info(f"Purged {purged} expired event(s)")
        except Exception as e:
            db.rollback()
            self.logger.error(f"Failed to purge expired events: {e}")
        finally:
            db.close()
        return purged

    # ── 预先写入固定节假日 ────────────────────────────────

    async def ensure_holidays(self, years: Optional[List[int]] = None) -> int:
        """
        确保指定年份的常见节假日已被写入数据库。
        返回新增的节假日数量。
        """
        if years is None:
            current_year = datetime.now().year
            years = [current_year, current_year + 1]  # 默认确保当前年和下一年的节假日

        added = 0
        for year in years:
            added += await self._ensure_solar_holidays(year)
            added += await self._ensure_lunar_holidays(year)
            added += await self._ensure_new_year_eve(year)

        if added:
            self.logger.info(f"Ensured {added} holiday events for years {years}")
        return added

    async def _ensure_solar_holidays(self, year: int) -> int:
        added = 0
        for mmdd, (name, description) in FIXED_SOLAR_HOLIDAYS.items():
            month, day = map(int, mmdd.split("-"))
            try:
                date(year, month, day)
            except ValueError:
                continue
            if await self._add_holiday_if_missing(name, description, mmdd, "solar"):
                added += 1
        return added

    async def _ensure_lunar_holidays(self, year: int) -> int:
        added = 0
        for lunar_mmdd, (name, description) in LUNAR_HOLIDAYS_MMDD.items():
            lunar_month, lunar_day = map(int, lunar_mmdd.split("-"))
            if lunar_to_solar(year, lunar_month, lunar_day) is None:
                continue
            if await self._add_holiday_if_missing(name, description, lunar_mmdd, "lunar"):
                added += 1
        return added

    async def _ensure_new_year_eve(self, year: int) -> int:
        for month in range(1, 13):
            for day in range(1, 32):
                try:
                    date(year, month, day)
                except ValueError:
                    continue
                if not is_lunar_new_year_eve(year, month, day):
                    continue
                lunar_mmdd = get_lunar_mmdd(year, month, day)
                if lunar_mmdd and await self._add_holiday_if_missing("除夕夜", "除夕夜", lunar_mmdd, "lunar"):
                    return 1
        return 0

    async def _add_holiday_if_missing(self, name, description, mmdd, date_type):
        if await self.find_matching_event(name, date_mmdd=mmdd, source="system"):
            return False
        await self.add_event(
            {
                "title": name,
                "description": description,
                "event_type": UnifiedEventType.HOLIDAY.value,
                "date_mmdd": mmdd,
                "date_type": date_type,
                "is_recurring": True,
                "source": "system",
            }
        )
        return True

    # ── 通知记录管理 ─────────────────────────────────────

    def is_notified(self, event_id: str, user_id: str, trigger_key: str, character_id: str) -> bool:
        """检查用户对某角色事件的某个触发条件是否已通知过。"""
        character_id = character_id or "luotianyi"
        db = self._get_session()
        try:
            existing = (
                db.query(EventNotification)
                .filter(
                    EventNotification.event_id == event_id,
                    EventNotification.user_id == user_id,
                    EventNotification.character_id == character_id,
                    EventNotification.trigger_key == trigger_key,
                )
                .first()
            )
            return existing is not None
        finally:
            db.close()

    def mark_notified(self, event_id: str, user_id: str, trigger_key: str, character_id: str) -> None:
        """标记用户对某角色事件的某个触发条件已通知（并刷新缓存）。"""
        self.try_claim_notification(event_id, user_id, trigger_key, character_id)

    def try_claim_notification(
        self,
        event_id: str,
        user_id: str,
        trigger_key: str,
        character_id: str,
    ) -> bool:
        """Atomically claim a notification key before dispatch.

        The unique row becomes the durable notification record after a successful
        dispatch. Call ``release_notification_claim`` if dispatch fails.
        """
        character_id = character_id or "luotianyi"
        db = self._get_session()
        try:
            notification = EventNotification(
                event_id=event_id,
                user_id=user_id,
                character_id=character_id,
                trigger_key=trigger_key,
            )
            db.add(notification)
            db.commit()
            self._invalidate_cache()
            return True
        except IntegrityError:
            db.rollback()
            return False
        except Exception:
            db.rollback()
            raise
        finally:
            db.close()

    def release_notification_claim(
        self,
        event_id: str,
        user_id: str,
        trigger_key: str,
        character_id: str,
    ) -> bool:
        """Release a claim whose dispatch did not reach the topic queue."""
        character_id = character_id or "luotianyi"
        db = self._get_session()
        try:
            deleted = (
                db.query(EventNotification)
                .filter(
                    EventNotification.event_id == event_id,
                    EventNotification.user_id == user_id,
                    EventNotification.character_id == character_id,
                    EventNotification.trigger_key == trigger_key,
                )
                .delete(synchronize_session=False)
            )
            db.commit()
            if deleted:
                self._invalidate_cache()
            return bool(deleted)
        except Exception:
            db.rollback()
            raise
        finally:
            db.close()
