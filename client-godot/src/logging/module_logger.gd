extends RefCounted
## 模块日志器：自动注入 module，按事件注册表归类与定级，并提供失败收口辅助方法。

const Schema = preload("res://src/logging/log_schema.gd")
const LEVEL_DEBUG := "DEBUG"
const LEVEL_INFO := "INFO"
const LEVEL_WARN := "WARN"
const LEVEL_ERROR := "ERROR"

# 循环依赖：client_log.gd 已 preload 本文件。
var _client_log: RefCounted
var _module := ""


func _init(client_log: RefCounted, module_name: String) -> void:
	_client_log = client_log
	_module = module_name


## 记录调试级别的模块事件。
func debug(event: String, fields: Dictionary = {}) -> Error:
	return _write(LEVEL_DEBUG, event, fields)


## 记录信息级别的模块事件。
func info(event: String, fields: Dictionary = {}) -> Error:
	return _write(LEVEL_INFO, event, fields)


## 记录警告级别的模块事件。
func warn(event: String, fields: Dictionary = {}) -> Error:
	return _write(LEVEL_WARN, event, fields)


## 记录错误级别的模块事件。
func error(event: String, fields: Dictionary = {}) -> Error:
	return _write(LEVEL_ERROR, event, fields)


## 从结果字典提取 code/detail/上下文并记录一条 WARN 或 ERROR，随后原样返回 result 方便链式 return。
func report_failure(event: String, result: Dictionary, context: Dictionary = {}) -> Dictionary:
	var scoped := context.duplicate(true)
	var user_initiated := bool(scoped.get("user_initiated", false))
	scoped.erase("user_initiated")
	_copy_result_fields(scoped, result)
	if user_initiated:
		var current_data: Variant = scoped.get("data")
		var extra: Dictionary = current_data if current_data is Dictionary else {}
		extra = extra.duplicate(true)
		extra["user_initiated"] = true
		scoped["data"] = extra
	var level := str(scoped.get("level", LEVEL_ERROR))
	if not Schema.is_level(level) or level not in [LEVEL_WARN, LEVEL_ERROR]:
		level = LEVEL_ERROR
	_write(level, event, scoped)
	return result


func _copy_result_fields(scoped: Dictionary, result: Dictionary) -> void:
	if not scoped.has("code"):
		scoped["code"] = str(result.get("code", "UNKNOWN"))
	if not scoped.has("outcome"):
		scoped["outcome"] = "failure"
	for key in ["detail", "route", "trace_id"]:
		if not scoped.has(key) and result.get(key) is String:
			scoped[key] = str(result.get(key, ""))
	if not scoped.has("status") and result.has("status"):
		scoped["status"] = int(result.get("status", 0))


func _write(level: String, event: String, fields: Dictionary) -> Error:
	var scoped := fields.duplicate(true)
	if not _module.is_empty() and not scoped.has("module"):
		scoped["module"] = _module
	scoped["level"] = level
	var category := Schema.get_category_for(event, scoped)
	return _client_log.record_as(category, event, scoped)
