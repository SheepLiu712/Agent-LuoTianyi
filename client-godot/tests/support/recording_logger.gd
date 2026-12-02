extends RefCounted
## 仅用于离线测试的日志替身：记录所有写入条目，兼容 ClientLog 与 ModuleLogger 接口。

signal entry_added(entry: Dictionary)

const Schema = preload("res://src/logging/log_schema.gd")
const ModuleLogger = preload("res://src/logging/module_logger.gd")
const MODULES := Schema.MODULES

var entries: Array[Dictionary] = []


func record_as(category: String, event: String, fields: Dictionary = {}) -> Error:
	var resolved_category := category if Schema.is_category(category) else Schema.get_category_for(event, fields)
	var scoped := fields.duplicate(true)
	var module_name := Schema.get_module_for(event, scoped)
	var level := str(scoped.get("level", ""))
	if not Schema.is_level(level):
		level = Schema.get_default_level(resolved_category, scoped)
	var record := {
		"category": resolved_category,
		"event": event,
		"level": level,
		"module": module_name,
		"fields": scoped,
	}
	entries.append(record)
	entry_added.emit({
		"category": resolved_category,
		"event": event,
		"level": level,
		"module": module_name,
		"code": str(scoped.get("code", "")),
		"detail": str(scoped.get("detail", "")),
		"data": scoped.get("data", {}),
	})
	return OK


func record_threadsafe(category: String, event: String, fields: Dictionary = {}) -> void:
	record_as(category, event, fields)


func for_module(module_name: String) -> RefCounted:
	return ModuleLogger.new(self, module_name)


func drain() -> int:
	return 0


func ensure_ready() -> Error:
	return OK


func get_run_id() -> String:
	return "recording-run"


func list_runs() -> Array[Dictionary]:
	return []


func read_entries(_run_id: String = "") -> Array[Dictionary]:
	return []


func get_stats() -> Dictionary:
	return {"entries": entries.size(), "dropped_limit": 0, "dropped_pending": 0, "dropped_debug": 0}


func finish() -> void:
	pass


func find(event: String) -> Dictionary:
	for entry in entries:
		if entry.event == event:
			return entry
	return {}


func filter_event(event: String) -> Array[Dictionary]:
	var matched: Array[Dictionary] = []
	for entry in entries:
		if entry.event == event:
			matched.append(entry)
	return matched
