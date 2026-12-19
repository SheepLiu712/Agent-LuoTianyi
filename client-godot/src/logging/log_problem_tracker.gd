extends RefCounted
## 后台问题追踪器：同模块 5 分钟内出现 3 条及以上非用户主动触发的 WARN/ERROR（含引擎接管告警/错误）时亮起红点。

signal problem_state_changed(is_active: bool)

const WINDOW_MS := 5 * 60 * 1000
const THRESHOLD := 3
const PROBLEM_LEVELS: Array[String] = ["WARN", "ERROR"]
const USER_ERROR_EVENT := "ui_error_shown"

var _events: Dictionary = {}
var _is_active := false
var _is_suppressed := false


func is_active() -> bool:
	return _is_active


func set_suppressed(is_suppressed: bool) -> void:
	_is_suppressed = is_suppressed
	if _is_suppressed:
		clear()


func clear() -> void:
	_events.clear()
	_set_active(false)


func record(entry: Dictionary) -> void:
	if _is_suppressed or not _is_problem(entry):
		return
	var module_name := str(entry.get("module", ""))
	if module_name.is_empty():
		module_name = "app"
	var now := int(entry.get("elapsed_ms", Time.get_ticks_msec()))
	var weight := 1
	if str(entry.get("event", "")).ends_with("_repeated"):
		weight = maxi(1, int(entry.get("count", 1)))
	var list: Array[int] = []
	list.assign(_events.get(module_name, []))
	list = list.filter(func(ts: int) -> bool: return now - ts <= WINDOW_MS)
	for _index in weight:
		list.append(now)
	_events[module_name] = list
	_refresh(now)


func _is_problem(entry: Dictionary) -> bool:
	var level := str(entry.get("level", ""))
	if level not in PROBLEM_LEVELS:
		return false
	if str(entry.get("event", "")) == USER_ERROR_EVENT:
		return false
	var data: Variant = entry.get("data", {})
	if data is Dictionary and bool(data.get("user_initiated", false)):
		return false
	return true


func _refresh(now: int) -> void:
	for module_name in _events.keys():
		var list: Array[int] = []
		list.assign(_events.get(module_name, []))
		list = list.filter(func(ts: int) -> bool: return now - ts <= WINDOW_MS)
		_events[module_name] = list
		if list.size() >= THRESHOLD:
			_set_active(true)
			return
	_set_active(false)


func _set_active(next_active: bool) -> void:
	if _is_active == next_active:
		return
	_is_active = next_active
	problem_state_changed.emit(_is_active)
