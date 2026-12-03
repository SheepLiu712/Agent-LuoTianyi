extends RefCounted
## 消息时间在本地库里的唯一换算口径：sent_ts_ms 存「本地墙钟时间按 UTC 编码」的毫秒。
##
## 这样同一个数字既能直接格式化成本地日历串，也能和服务器下发的
## 「YYYY-MM-DD HH:MM:SS」无时区字符串做同口径比较（600 秒对账窗口）。
## 与 src/ui/chat_time_formatter.gd 的语义保持一致：数字时间戳会补上系统时区偏置。

const MILLISECONDS_PER_SECOND := 1000.0
const SERVER_TIMESTAMP_LENGTH := 19


static func get_now_ms() -> int:
	return int(Time.get_unix_time_from_system() * MILLISECONDS_PER_SECOND)


## 数字按 Unix 秒处理，无时区日历串按本地墙钟处理。
## 无法解析时返回 0，由调用方决定是否拒绝。
static func convert_to_display_ms(raw: Variant) -> int:
	if raw is int or raw is float:
		var seconds := float(raw)
		if not is_finite(seconds) or seconds < 0:
			return 0
		return int((seconds + _bias_seconds()) * MILLISECONDS_PER_SECOND)
	if not raw is String:
		return 0
	var text := str(raw).strip_edges()
	if text.is_empty():
		return 0
	if text.is_valid_float():
		return convert_to_display_ms(text.to_float())
	if text.length() < SERVER_TIMESTAMP_LENGTH:
		return 0
	var normalized := text.left(SERVER_TIMESTAMP_LENGTH).replace(" ", "T")
	return int(Time.get_unix_time_from_datetime_string(normalized) * MILLISECONDS_PER_SECOND)


## 本地库时间 → UI 用的日历串；无时区，格式与服务器历史一致。
static func format_display_text(ms: int) -> String:
	if ms <= 0:
		return ""
	return Time.get_datetime_string_from_unix_time(floori(ms / MILLISECONDS_PER_SECOND)).replace("T", " ")


static func _bias_seconds() -> float:
	return Time.get_time_zone_from_system().bias * 60.0
