extends RefCounted
## 将消息时间统一为本地墙钟秒，生成绝对/相对时间标签与时间分组标记。

enum TimestampFormat { ABSOLUTE, RELATIVE }

const GAP_SECONDS := 300.0
const SECONDS_PER_MINUTE := 60.0
const MINUTES_PER_HOUR := 60
const HOURS_PER_DAY := 24
const SECONDS_PER_HOUR := SECONDS_PER_MINUTE * MINUTES_PER_HOUR
const SECONDS_PER_DAY := SECONDS_PER_HOUR * HOURS_PER_DAY
const MILLISECOND_TIMESTAMP_THRESHOLD := 100000000000.0
const MILLISECONDS_PER_SECOND := 1000.0
const CALENDAR_PATTERN := "^\\d{4}-\\d{2}-\\d{2}[ T]\\d{2}:\\d{2}:\\d{2}(?:\\.(\\d+))?(Z|[+-]\\d{2}:\\d{2})?$"

static var _calendar_pattern: RegEx


## 返回 id → 标签；系统消息、空 ID 和非法时间不参与分组。
static func build_markers(
	messages: Array[Dictionary], gap_seconds: float = GAP_SECONDS,
	time_format: TimestampFormat = TimestampFormat.ABSOLUTE
) -> Dictionary[String, String]:
	var result: Dictionary[String, String] = {}
	var previous := -1.0
	var gap := gap_seconds if is_finite(gap_seconds) and gap_seconds > 0.0 else GAP_SECONDS
	var is_relative := time_format == TimestampFormat.RELATIVE
	for message in messages:
		if message.get("role") == "system":
			continue
		var id := str(message.get("id", ""))
		if id.is_empty():
			continue
		var current := parse_seconds(message.get("timestamp"))
		if current < 0:
			continue
		if previous < 0 or current - previous >= gap:
			result[id] = format_relative_label(current) if is_relative else format_label(current)
		previous = maxf(previous, current)
	return result


## 仅接受 int/float Unix 秒（或毫秒）、数字字符串和带可选时区的日历串；非法值返回 -1。
## 无时区日历串按本地墙钟编码，数字及带时区串换算为本地墙钟秒。
static func parse_seconds(raw: Variant) -> float:
	if raw is int or raw is float:
		return _parse_numeric_seconds(float(raw))
	if not raw is String:
		return -1.0
	var text: String = raw.strip_edges()
	if text.is_valid_float():
		return _parse_numeric_seconds(text.to_float())
	return _parse_calendar_seconds(text)


static func format_label(value: float) -> String:
	if not is_finite(value) or value < 0.0:
		return ""
	var formatted := Time.get_datetime_string_from_unix_time(int(value), true)
	var today := Time.get_date_string_from_system()
	if formatted.begins_with(today):
		return formatted.substr(11, 5)
	return formatted.substr(0, 16)


## value 与可选 now_local 均使用本地墙钟秒；“昨天”按自然日判断。
static func format_relative_label(value: float, now_local: float = -1.0) -> String:
	if not is_finite(value) or value < 0.0:
		return ""
	var now := now_local if is_finite(now_local) and now_local >= 0.0 else _get_now_local_seconds()
	var diff := now - value
	if diff < 0.0:
		return format_label(value)
	if diff < SECONDS_PER_MINUTE:
		return "刚刚"
	if diff < SECONDS_PER_HOUR:
		return "%d 分钟前" % int(diff / SECONDS_PER_MINUTE)
	var days_ago := floori(now / SECONDS_PER_DAY) - floori(value / SECONDS_PER_DAY)
	if days_ago == 1:
		var formatted := Time.get_datetime_string_from_unix_time(int(value), true)
		return "昨天 " + formatted.substr(11, 5)
	if days_ago == 0:
		return "%d 小时前" % int(diff / SECONDS_PER_HOUR)
	return format_label(value)


static func _get_now_local_seconds() -> float:
	return Time.get_unix_time_from_system() + _get_zone_bias_minutes() * SECONDS_PER_MINUTE


static func _get_zone_bias_minutes() -> float:
	return float(Time.get_time_zone_from_system().get("bias", 0))


static func _parse_numeric_seconds(value: float) -> float:
	if not is_finite(value) or value < 0:
		return -1.0
	if value >= MILLISECOND_TIMESTAMP_THRESHOLD:
		value /= MILLISECONDS_PER_SECOND
	return value + _get_zone_bias_minutes() * SECONDS_PER_MINUTE


static func _parse_calendar_seconds(text: String) -> float:
	if _calendar_pattern == null:
		_calendar_pattern = RegEx.create_from_string(CALENDAR_PATTERN)
	var matched := _calendar_pattern.search(text)
	if matched == null or not _is_valid_calendar(text):
		return -1.0
	var normalized := text.left(19).replace(" ", "T")
	var value := float(Time.get_unix_time_from_datetime_string(normalized))
	var fraction := matched.get_string(1)
	if not fraction.is_empty():
		value += ("0." + fraction).to_float()
	var zone := matched.get_string(2)
	if zone.is_empty():
		return value
	var offset := _parse_zone_minutes(zone)
	if not is_finite(offset):
		return -1.0
	return value + (_get_zone_bias_minutes() - offset) * SECONDS_PER_MINUTE


static func _parse_zone_minutes(zone: String) -> float:
	if zone == "Z":
		return 0.0
	var hours := int(zone.substr(1, 2))
	var minutes := int(zone.substr(4, 2))
	if hours >= HOURS_PER_DAY or minutes >= MINUTES_PER_HOUR:
		return INF
	return (hours * MINUTES_PER_HOUR + minutes) * (-1.0 if zone.begins_with("-") else 1.0)


static func _is_valid_calendar(text: String) -> bool:
	var year := int(text.substr(0, 4))
	var month := int(text.substr(5, 2))
	var day := int(text.substr(8, 2))
	if year < 1970 or month < 1 or month > 12:
		return false
	var days := [31, _get_february_days(year), 31, 30, 31, 30, 31, 31, 30, 31, 30, 31]
	if day < 1 or day > days[month - 1]:
		return false
	return (
		int(text.substr(11, 2)) < HOURS_PER_DAY
		and int(text.substr(14, 2)) < MINUTES_PER_HOUR
		and int(text.substr(17, 2)) < SECONDS_PER_MINUTE
	)


static func _get_february_days(year: int) -> int:
	return 29 if year % 400 == 0 or (year % 4 == 0 and year % 100 != 0) else 28
