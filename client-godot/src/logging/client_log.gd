extends RefCounted
## 客户端日志运行时：仅主线程记录、归一化、归档、保留与导出日志条目。

signal entry_added(entry: Dictionary)
signal write_failed(error: int)

const Schema = preload("res://src/logging/log_schema.gd")
const ModuleLogger = preload("res://src/logging/module_logger.gd")
const RuntimeEnvironment = preload("res://src/platform/runtime_environment.gd")
const MODULES := Schema.MODULES
const SCHEMA_VERSION := 3
const DEFAULT_MAX_BYTES := 8 * 1024 * 1024
const DEFAULT_MAX_ENTRIES := 50000
const MAX_RUNS := 50
const MAX_SEGMENTS := 4
const RUN_ID_TIMESTAMP_WIDTH := 20
const RUN_ID_RANDOM_BYTES := 6
const RUN_ID_SUFFIX_HEX_CHARS := 12
const METADATA_TIME_MAX_CHARS := 32
const MICROSECONDS_PER_SECOND := 1000000.0
const BYTES_PER_MIB := 1024 * 1024
const ARCHIVE_STRING_MAX_CHARS := 128
const SHORT_FIELD_MAX_CHARS := 128
const LINE_FEED_BYTE := 10
const PRIORITY_DEBUG := 0
const PRIORITY_INFO := 1
const PRIORITY_WARN := 2
const PRIORITY_ERROR := 3
const RESERVED_STRING_FIELDS: Array[String] = ["level", "module", "category", "event"]
const ENUM_FIELDS: Array[String] = ["code", "reason_code", "phase", "outcome", "channel", "scope", "origin"]
const ACTION_FIELDS: Array[String] = ["route", "method", "action", "operation"]
const TOKEN_FIELDS: Array[String] = ["subject", "trace_id", "transaction_id", "reply_id"]
const ARCHIVE_STRING_FIELDS: Array[String] = [
	"code", "phase", "reply_id", "reason", "schema_missing", "run_id", "model_type",
]
const ARCHIVE_IDENTIFIER_FIELDS: Array[String] = ["transaction_id", "subject", "previous_run_id"]
const ARCHIVE_ENUM_FIELDS: Array[String] = ["channel", "scope", "outcome", "origin"]
const ARCHIVE_ACTION_FIELDS: Array[String] = ["action", "operation"]
const ARCHIVE_METRIC_FIELDS: Array[String] = ["elapsed_ms"]

var _environment: RuntimeEnvironment
var _directory: String
var _max_bytes: int
var _max_entries: int
var _token := RegEx.new()
var _id_pattern := RegEx.new()
var _metadata_tmp_pattern := RegEx.new()
var _id: String
var _entries: Array[Dictionary] = []
var _started := Time.get_ticks_msec()
var _meta: Dictionary
var _is_initialized := false
var _is_closed := false
var _archive_bytes := -1
var _has_archive_failed := false
var _archive_handle: FileAccess
var _archive_path := ""
var _archive_total_bytes := -1
var _has_storage_failed := false
var _seq := 0
var _is_debug_enabled := false
var _is_debug_forced := false
var _dropped_debug := 0
var _schema_warnings := 0
var _write_failures := 0
var _unwritten_bytes := 0
var _has_write_error_reported := false
var _has_limit_reported := false
var _dropped_limit := 0
var _dropped_fallback := 0

func _init(
	directory: String = "user://logs", max_bytes: int = DEFAULT_MAX_BYTES,
	environment: RuntimeEnvironment = null, max_entries: int = DEFAULT_MAX_ENTRIES
) -> void:
	_environment = environment if environment != null else preload("res://src/platform/godot_runtime_environment.gd").new()
	_max_entries = max(0, max_entries)
	_max_bytes = max(0, max_bytes)
	_directory = directory
	_token.compile("^[a-zA-Z0-9_]{1,%d}$" % Schema.MAX_TOKEN_LENGTH)
	_id_pattern.compile("^[0-9]{%d}_[0-9]+_[a-f0-9]{%d}$" % [RUN_ID_TIMESTAMP_WIDTH, RUN_ID_SUFFIX_HEX_CHARS])
	_metadata_tmp_pattern.compile(
		"^[0-9]{%d}_[0-9]+_[a-f0-9]{%d}\\.json\\.tmp$" % [RUN_ID_TIMESTAMP_WIDTH, RUN_ID_SUFFIX_HEX_CHARS]
	)
	var timestamp := str(int(Time.get_unix_time_from_system() * MICROSECONDS_PER_SECOND))
	_id = "%s_%d_%s" % [
		timestamp.pad_zeros(RUN_ID_TIMESTAMP_WIDTH), _environment.get_process_id(),
		Crypto.new().generate_random_bytes(RUN_ID_RANDOM_BYTES).hex_encode(),
	]
	_is_debug_forced = "--debug-log" in _environment.get_user_arguments()
	_is_debug_enabled = _is_debug_forced
	_meta = {
		"id": _id, "started": Time.get_datetime_string_from_system(true) + "Z",
		"pid": _environment.get_process_id(), "closed": false, "complete": true,
		"schema_version": SCHEMA_VERSION, "debug_enabled": _is_debug_enabled,
		"release": _environment.get_release_info(), "engine": Engine.get_version_info().string,
		"os": _environment.get_os_name(), "architecture": Engine.get_architecture_name(),
		"retention": {"max_bytes": _max_bytes, "max_entries": _max_entries, "max_runs": MAX_RUNS},
		"dropped_limit": 0, "dropped_debug": 0,
	}

func create_module_logger(module_name: String) -> ModuleLogger:
	return ModuleLogger.new(self, module_name)

func record_as(category: String, event: String, fields: Dictionary = {}) -> Error:
	var scoped := fields.duplicate(true)
	var resolved := category if Schema.is_category(category) else Schema.get_category_for(event, scoped)
	scoped["category"] = resolved
	return _record_entry(resolved, event, scoped)

func drain() -> int:
	_flush_archive()
	return 0

func set_debug_enabled(enabled: bool) -> void:
	_is_debug_enabled = _is_debug_forced or enabled
	_meta["debug_enabled"] = _is_debug_enabled
	if _is_initialized:
		var error := _save_metadata()
		if error != OK:
			_on_write_error(error)

func is_debug_enabled() -> bool:
	return _is_debug_enabled

func get_stats() -> Dictionary:
	var by_category := {}
	var by_level := {}
	var by_origin := {}
	for entry in _entries:
		var category: String = entry.get("category", "info")
		var level: String = entry.get("level", "INFO")
		var origin: String = entry.get("origin", "unknown")
		by_category[category] = int(by_category.get(category, 0)) + 1
		by_level[level] = int(by_level.get(level, 0)) + 1
		by_origin[origin] = int(by_origin.get(origin, 0)) + 1
	return {
		"entries": _entries.size(), "by_category": by_category,
		"by_level": by_level, "by_origin": by_origin,
		"dropped_debug": _dropped_debug, "dropped_limit": _dropped_limit,
		"dropped_fallback": _dropped_fallback, "schema_warnings": _schema_warnings,
		"write_failures": _write_failures,
	}

func ensure_ready() -> Error:
	return OK if _is_initialized else _ensure_directory()

func get_directory() -> String:
	return ProjectSettings.globalize_path(_directory)

func get_run_id() -> String:
	return _id

func get_storage_stats(should_flush: bool = true) -> Dictionary:
	if should_flush:
		_flush_archive()
	var runs := _all_runs()
	var total_bytes := 0
	for run in runs:
		for suffix in _archive_suffixes() + [".json", ".json.tmp"]:
			total_bytes += maxi(0, _jsonl_size(_path(str(run.get("id", "")), suffix)))
	return {"bytes": total_bytes, "run_count": runs.size(), "max_bytes": _max_bytes,
		"max_entries": _max_entries, "max_runs": MAX_RUNS}

static func format_storage_bytes(bytes: int) -> String:
	if bytes < 1024:
		return "%d B" % maxi(0, bytes)
	var kib := float(bytes) / 1024.0
	if kib < 1024.0:
		return "%.1f KiB" % kib
	return "%.2f MiB" % (kib / 1024.0)


func clear_history_runs() -> Dictionary:
	var result := {"ok": true, "removed_runs": 0, "freed_bytes": 0}
	for run in _all_runs():
		if str(run.get("id", "")) == _id or bool(run.get("active", true)):
			continue
		var removed := _remove_history_run(str(run.get("id", "")))
		result["freed_bytes"] = int(result.get("freed_bytes", 0)) + int(removed.get("freed_bytes", 0))
		if bool(removed.get("ok", false)):
			result["removed_runs"] = int(result.get("removed_runs", 0)) + 1
		else:
			result["ok"] = false
	return result

func finish() -> void:
	if _is_closed:
		return
	drain()
	# 停机事件写入失败由 _commit_built 内部处理，随后必须继续关闭归档并保存元数据。
	var _stop_error := record_as("business", "app_stopped", {
		"phase": "stopped", "reason": "normal", "uptime_ms": Time.get_ticks_msec() - _started,
		"pid": _environment.get_process_id(),
	})
	_close_archive()
	_is_closed = true
	_meta["closed"] = true
	_meta["entries"] = _entries.size()
	_sync_drop_metadata()
	if _save_metadata() != OK:
		_meta["complete"] = false
		_on_write_error(ERR_CANT_CREATE)

func list_runs() -> Array[Dictionary]:
	var runs := _all_runs()
	runs.assign(runs.filter(func(run: Dictionary) -> bool:
		return int(run.get("schema_version", 1)) >= SCHEMA_VERSION
	))
	return runs

func read_entries(run_id: String = "") -> Array[Dictionary]:
	var entries: Array[Dictionary] = []
	if run_id.is_empty() or run_id == _id:
		drain()
		_flush_archive()
		entries.assign(_entries.duplicate(true))
		if not _has_storage_failed and _max_entries > 0:
			var archive := _read_archive(_id)
			if bool(archive.get("complete", false)):
				entries.assign(archive.get("entries", []))
	else:
		var archive := _read_archive(run_id)
		entries.assign(archive.get("entries", []))
	return entries

func export_run(run_id: String, destination_zip: String) -> Error:
	if FileAccess.file_exists(destination_zip):
		return ERR_ALREADY_EXISTS
	var metadata := _export_metadata(run_id)
	if metadata.is_empty():
		return ERR_DOES_NOT_EXIST
	var read := _read_archive(run_id) if run_id != _id else {
		"entries": read_entries(), "complete": bool(_meta.get("complete", false)),
	}
	var entries: Array[Dictionary] = []
	entries.assign(read.get("entries", []))
	var content := _build_export_content(entries)
	var summary := _build_export_summary(
		metadata, bool(read.get("complete", false)), entries.size(),
		content.get("counts_by_category", {}), content.get("counts_by_origin", {}),
	)
	return _write_export(
		destination_zip, str(content.get("events", "")), str(content.get("readable", "")),
		JSON.stringify(summary),
	)

func _record_entry(category: String, event: String, fields: Dictionary) -> Error:
	if _is_closed or _token.search(event) == null:
		return ERR_INVALID_PARAMETER
	_prepare_fields(fields, event, category)
	var level := _resolved_level(category, fields)
	if level == "DEBUG" and not _is_debug_enabled:
		_dropped_debug += 1
		return OK
	var entry := _build_entry(category, event, fields, level)
	return _commit_built(entry)

func _prepare_fields(scoped: Dictionary, event: String, category: String) -> void:
	if not Schema.is_origin(scoped.get("origin")):
		scoped["origin"] = Schema.infer_origin(event, scoped, category)

func _resolved_level(category: String, scoped: Dictionary) -> String:
	var level := Schema.get_default_level(category, scoped)
	var explicit_level: Variant = scoped.get("level")
	if explicit_level is String and Schema.is_level(explicit_level):
		return explicit_level
	return level

func _build_entry(category: String, event: String, scoped: Dictionary, level: String) -> Dictionary:
	var entry := {
		"time": Time.get_datetime_string_from_system(true) + "Z",
		"elapsed_ms": Time.get_ticks_msec() - _started, "run_id": _id, "seq": _seq,
		"category": category, "event": event, "level": level,
		"module": Schema.get_module_for(event, scoped), "message": Schema.explain_event(event),
	}
	if Schema.EVENT_REGISTRY.has(event):
		entry["phase"] = Schema.EVENT_REGISTRY[event].get("phase", "unknown")
	_seq += 1
	_apply_fields(entry, scoped)
	_normalize_entry(entry, category)
	if not entry.get("code") is String:
		entry["code"] = ""
	if not entry.get("detail") is String:
		entry["detail"] = ""
	var missing := Schema.apply_defaults(entry, category)
	if not missing.is_empty():
		_schema_warnings += 1
	return entry

func _commit_built(entry: Dictionary) -> Error:
	var written := _commit_entry(entry)
	var error: Error = int(written.get("error", FAILED))
	if bool(written.get("limit_rejected", false)):
		return error
	if error != OK:
		_store_fallback_entry(entry)
		_on_write_error(error)
	else:
		_append_memory_entry(entry)
	entry_added.emit(entry.duplicate(true))
	return error

func _commit_entry(entry: Dictionary) -> Dictionary:
	var serialized := JSON.stringify(entry).to_utf8_buffer()
	if serialized.size() + 1 > _max_bytes:
		return _reject_for_capacity()
	if _has_storage_failed:
		return {"error": ERR_CANT_OPEN, "limit_rejected": false}
	if _max_entries > 0 and _entries.size() >= _max_entries and _priority(entry) < PRIORITY_WARN:
		return _reject_for_capacity()
	var error := _ensure_directory()
	if error != OK:
		return {"error": error, "limit_rejected": false}
	if serialized.size() + 1 > _max_bytes:
		return _reject_for_capacity()
	var written := _write_entry(serialized)
	return written

func _priority(entry: Dictionary) -> int:
	match entry.get("level", "DEBUG"):
		"ERROR":
			return PRIORITY_ERROR
		"WARN":
			return PRIORITY_WARN
		"INFO":
			return PRIORITY_INFO
		_:
			return PRIORITY_DEBUG

func _reject_for_capacity() -> Dictionary:
	_dropped_limit += 1
	_meta["complete"] = false
	_sync_drop_metadata()
	if not _has_limit_reported:
		_has_limit_reported = true
		var _report_error := record_as("system", "log_limit_reached", {
			"outcome": "failure", "phase": "warning", "level": "ERROR",
			"code": "LOG_LIMIT_REACHED", "count": _dropped_limit,
			"detail": "log retention capacity reached",
		})
	return {"error": ERR_OUT_OF_MEMORY, "limit_rejected": true}

func _append_memory_entry(entry: Dictionary) -> void:
	if _max_entries > 0 and _entries.size() >= _max_entries:
		var replace_index := 0
		var lowest_priority := _priority(_entries[0])
		for index in range(1, _entries.size()):
			var priority := _priority(_entries[index])
			if priority < lowest_priority:
				replace_index = index
				lowest_priority = priority
		if lowest_priority > _priority(entry):
			_dropped_limit += 1
			_meta["complete"] = false
			_sync_drop_metadata()
			return
		_unwritten_bytes -= JSON.stringify(_entries[replace_index]).to_utf8_buffer().size() + 1
		_entries.remove_at(replace_index)
		_dropped_limit += 1
		if _has_storage_failed:
			_dropped_fallback += 1
		_meta["complete"] = false
		_sync_drop_metadata()
	_entries.append(entry)
	_unwritten_bytes += JSON.stringify(entry).to_utf8_buffer().size() + 1

func _store_fallback_entry(entry: Dictionary) -> void:
	_meta["complete"] = false
	_trim_fallback_bytes(entry)
	_append_memory_entry(entry)
	if entry.get("level", "INFO") in ["WARN", "ERROR"] and not _has_write_error_reported:
		_has_write_error_reported = true
		printerr("AgentLuo log fallback: ", JSON.stringify(entry))

func _trim_fallback_bytes(entry: Dictionary) -> void:
	var required := JSON.stringify(entry).to_utf8_buffer().size() + 1
	# Each pass removes one entry; no write, signal or retry is performed here.
	for _index in range(_entries.size()):
		if _unwritten_bytes + required <= _max_bytes:
			break
		_unwritten_bytes -= JSON.stringify(_entries[0]).to_utf8_buffer().size() + 1
		_entries.pop_front()
		_dropped_limit += 1
		_dropped_fallback += 1
		_meta["complete"] = false
		_sync_drop_metadata()

func _on_write_error(error: int) -> void:
	_meta["complete"] = false
	_write_failures += 1
	_has_storage_failed = true
	# 同一个运行内的写失败只提示、只同步一次元数据，避免坏目录下每条日志都弹窗/写盘。
	if not _has_write_error_reported:
		_has_write_error_reported = true
		# 已在写错误汇总上报路径内，不再对元数据同步失败二次递归触发 _on_write_error。
		var _meta_error := _save_metadata()
		write_failed.emit(error)

func _remove_history_run(run_id: String) -> Dictionary:
	var result := {"ok": false, "freed_bytes": 0}
	if run_id == _id or _id_pattern.search(run_id) == null:
		return result
	for suffix in _archive_suffixes() + [".json.tmp", ".json"]:
		var path := _path(run_id, suffix)
		if not FileAccess.file_exists(path):
			continue
		var size := _jsonl_size(path)
		if size < 0 or DirAccess.remove_absolute(path) != OK:
			return result
		result["freed_bytes"] = int(result.get("freed_bytes", 0)) + size
	result["ok"] = true
	return result

func _all_runs() -> Array[Dictionary]:
	var runs: Array[Dictionary] = []
	if not DirAccess.dir_exists_absolute(_directory):
		return runs
	for file in DirAccess.get_files_at(_directory):
		var data := _read_run_metadata(file)
		if not data.is_empty():
			runs.append(data)
	runs.sort_custom(func(left: Dictionary, right: Dictionary) -> bool:
		return str(left.get("id", "")) > str(right.get("id", ""))
	)
	return runs

func _read_run_metadata(file: String) -> Dictionary:
	var id := file.trim_suffix(".json")
	if not file.ends_with(".json") or _id_pattern.search(id) == null:
		return {}
	var parsed: Variant = JSON.parse_string(FileAccess.get_file_as_string(_path(id, ".json")))
	if not _valid_run_metadata(parsed, id):
		return {}
	var data: Dictionary = parsed
	data["active"] = not bool(data.get("closed", false)) and _environment.is_process_running(int(data.get("pid", 0)))
	_finalize_run_metadata(data, id)
	data["schema_version"] = int(data.get("schema_version", 1))
	return data

func _finalize_run_metadata(data: Dictionary, id: String) -> void:
	if id == _id:
		data["complete"] = bool(_meta.get("complete", false))
		data["entries"] = _entries.size()
	elif data.has("entries"):
		# 新格式把条数/完整性写进元数据；只确认归档仍在，不再逐行解析 8 MiB JSONL。
		data["complete"] = bool(data.get("complete", false)) and _has_archive(id)
	else:
		data["complete"] = false

func _export_metadata(run_id: String) -> Dictionary:
	if run_id == _id:
		_sync_drop_metadata()
		return _meta.duplicate(true)
	for run in list_runs():
		if str(run.get("id", "")) == run_id:
			return run
	return {}

func _build_export_content(entries: Array[Dictionary]) -> Dictionary:
	var events := ""
	var readable := ""
	var counts := {}
	var origin_counts := {}
	for entry in entries:
		events += JSON.stringify(entry) + "\n"
		var origin: String = entry.get("origin", "unknown")
		var origin_label: String = Schema.ORIGIN_LABELS.get(origin, origin)
		readable += "%s [%s] [%s] [%s] [%s] %s (%s) %s\n" % [
			entry.get("time", ""), entry.get("level", "INFO"), entry.get("category", "info"),
			origin_label, entry.get("module", "app"), entry.get("message", ""),
			entry.get("event", ""), entry.get("code", ""),
		]
		var category: String = entry.get("category", "info")
		counts[category] = int(counts.get(category, 0)) + 1
		origin_counts[origin] = int(origin_counts.get(origin, 0)) + 1
	return {
		"events": events, "readable": readable,
		"counts_by_category": counts, "counts_by_origin": origin_counts,
	}

func _build_export_summary(
	metadata: Dictionary, archive_complete: bool, entry_count: int,
	category_counts: Dictionary, origin_counts: Dictionary
) -> Dictionary:
	# 只导出白名单摘要，不携带任意磁盘元数据、路径或环境变量。
	return {
		"release": metadata.get("release", _environment.get_release_info()),
		"engine": Engine.get_version_info().string, "os": _environment.get_os_name(),
		"architecture": Engine.get_architecture_name(),
		"schema_version": int(metadata.get("schema_version", SCHEMA_VERSION)),
		"closed": metadata.get("closed", false),
		"complete": bool(metadata.get("complete", false)) and archive_complete,
		"debug_enabled": metadata.get("debug_enabled", false), "count": entry_count,
		"counts_by_category": category_counts, "counts_by_origin": origin_counts,
		"dropped_limit": int(metadata.get("dropped_limit", 0)),
		"dropped_pending": int(metadata.get("dropped_pending", 0)),
		"dropped_debug": int(metadata.get("dropped_debug", 0)),
		"dropped_fallback": int(metadata.get("dropped_fallback", 0)),
		"retention": metadata.get("retention", {
			"max_bytes": _max_bytes, "max_entries": _max_entries, "max_runs": MAX_RUNS,
		}),
	}

func _sync_drop_metadata() -> void:
	_meta["dropped_limit"] = _dropped_limit
	_meta["dropped_debug"] = _dropped_debug
	_meta["dropped_fallback"] = _dropped_fallback

func _ensure_directory() -> Error:
	if _is_initialized:
		return OK
	var ancestor := _directory
	while not ancestor.is_empty():
		if FileAccess.file_exists(ancestor):
			return ERR_CANT_CREATE
		var parent := ancestor.get_base_dir()
		if parent == ancestor:
			break
		ancestor = parent
	var error := DirAccess.make_dir_recursive_absolute(_directory)
	if error != OK:
		return error
	for name in DirAccess.get_files_at(_directory):
		if _metadata_tmp_pattern.search(name) == null:
			continue
		error = DirAccess.remove_absolute(_directory.path_join(name))
		if error != OK:
			return error
	error = _save_metadata()
	if error == OK:
		_is_initialized = true
		_prune()
	return error

func _save_metadata() -> Error:
	var temporary := _path(_id, ".json.tmp")
	var file := FileAccess.open(temporary, FileAccess.WRITE)
	if file == null:
		return FileAccess.get_open_error()
	file.store_string(JSON.stringify(_meta))
	file.flush()
	var error := file.get_error()
	file.close()
	if error == OK:
		error = DirAccess.rename_absolute(temporary, _path(_id, ".json"))
	if error != OK and FileAccess.file_exists(temporary):
		DirAccess.remove_absolute(temporary)
	return error

func _prune() -> void:
	var runs := _all_runs()
	var excess := runs.size() - MAX_RUNS
	runs.reverse()
	for run in runs:
		if excess <= 0:
			break
		if bool(run.get("active", false)) or str(run.get("id", "")) == _id:
			continue
		var error := OK
		for suffix in _archive_suffixes() + [".json"]:
			var path := _path(str(run.get("id", "")), suffix)
			if FileAccess.file_exists(path):
				error = DirAccess.remove_absolute(path)
				if error != OK:
					break
		if error == OK:
			excess -= 1
		else:
			_on_write_error(error)

func _path(id: String, suffix: String) -> String:
	return _directory.path_join(id + suffix)

func _jsonl_size(path: String) -> int:
	if not FileAccess.file_exists(path):
		return 0
	var file := FileAccess.open(path, FileAccess.READ)
	if file == null:
		return -1
	var size := file.get_length()
	file.close()
	return size

## 写入前只探测一次已有 JSONL 大小；后续由 _append_entry_file 增量维护。
func _archive_size() -> int:
	if _has_archive_failed:
		return -1
	if _archive_bytes < 0:
		_archive_bytes = _jsonl_size(_path(_id, ".jsonl"))
		if _archive_bytes < 0:
			_has_archive_failed = true
	return _archive_bytes

func _archive_suffixes() -> Array[String]:
	var suffixes: Array[String] = [".jsonl"]
	for index in range(1, MAX_SEGMENTS):
		suffixes.append(".%d.jsonl" % index)
	return suffixes

func _has_archive(id: String) -> bool:
	for suffix in _archive_suffixes():
		if FileAccess.file_exists(_path(id, suffix)):
			return true
	return false

func _archive_total_size() -> int:
	if _archive_total_bytes >= 0:
		return _archive_total_bytes
	_archive_total_bytes = 0
	for suffix in _archive_suffixes():
		var size := _jsonl_size(_path(_id, suffix))
		if size < 0:
			return -1
		_archive_total_bytes += size
	return _archive_total_bytes

func _rotate_archive() -> Error:
	_close_archive()
	var oldest := _path(_id, ".%d.jsonl" % (MAX_SEGMENTS - 1))
	if FileAccess.file_exists(oldest):
		var size := _jsonl_size(oldest)
		var remove_error := DirAccess.remove_absolute(oldest)
		if remove_error != OK:
			return remove_error
		_archive_total_bytes = maxi(0, _archive_total_size() - maxi(0, size))
		_meta["complete"] = false
	for index in range(MAX_SEGMENTS - 2, 0, -1):
		var source := _path(_id, ".%d.jsonl" % index)
		if FileAccess.file_exists(source):
			var move_error := DirAccess.rename_absolute(source, _path(_id, ".%d.jsonl" % (index + 1)))
			if move_error != OK:
				return move_error
	var current := _path(_id, ".jsonl")
	if FileAccess.file_exists(current):
		var move_error := DirAccess.rename_absolute(current, _path(_id, ".1.jsonl"))
		if move_error != OK:
			return move_error
	_archive_bytes = 0
	_archive_path = ""
	return OK

func _read_archive(id: String) -> Dictionary:
	var result := {"entries": [], "complete": true}
	if _id_pattern.search(id) == null or not _has_archive(id):
		result["complete"] = false
		return result
	var files := _archive_suffixes()
	files.reverse()
	for suffix in files:
		var path := _path(id, suffix)
		if not FileAccess.file_exists(path):
			continue
		var file := FileAccess.open(path, FileAccess.READ)
		if file == null:
			result["complete"] = false
			continue
		while file.get_position() < file.get_length():
			var position := file.get_position()
			var value: Variant = JSON.parse_string(file.get_line())
			if file.get_position() <= position:
				result["complete"] = false
				break
			if not _valid_archive_entry(value):
				result["complete"] = false
				continue
			var result_entries: Array[Dictionary] = []
			result_entries.assign(result.get("entries", []))
			result_entries.append(_safe_archive_entry(value))
			result["entries"] = result_entries
		file.close()
	return result

func _apply_fields(entry: Dictionary, fields: Dictionary) -> void:
	_apply_metrics(entry, fields)
	for key in Schema.STRING_FIELDS:
		if key in RESERVED_STRING_FIELDS:
			continue
		var value: Variant = fields.get(key)
		if value is String:
			_apply_string_field(entry, key, value)
	_apply_payload(entry, fields)

func _apply_metrics(entry: Dictionary, fields: Dictionary) -> void:
	for key in Schema.METRICS:
		var value: Variant = fields.get(key)
		if value is bool or value is int or (value is float and is_finite(value)):
			entry[key] = value

func _apply_payload(entry: Dictionary, fields: Dictionary) -> void:
	var stack: Variant = fields.get("stack")
	if stack is Array:
		entry["stack"] = Schema.sanitize_stack(stack)
	var data: Variant = fields.get("data")
	if data is Dictionary:
		entry["data"] = Schema.sanitize_data(data)
	var level: Variant = fields.get("level")
	if level is String and Schema.is_level(level):
		entry["level"] = level

func _apply_string_field(entry: Dictionary, key: String, value: String) -> void:
	if key in ENUM_FIELDS:
		_apply_enum_field(entry, key, value)
	elif key in ACTION_FIELDS:
		_apply_action_field(entry, key, value)
	elif key in TOKEN_FIELDS:
		_apply_token_field(entry, key, value)
	else:
		_apply_detail_field(entry, key, value)

func _apply_enum_field(entry: Dictionary, key: String, value: String) -> void:
	if key in ["code", "reason_code"] and value.is_empty():
		entry[key] = ""
		return
	entry[key] = _enum_value(key, value)

func _enum_value(key: String, value: String) -> String:
	if key in ["code", "reason_code"]:
		return Schema.safe_code(value)
	var simple := {
		"origin": value if Schema.is_origin(value) else "unknown",
		"phase": Schema.safe_phase(value),
		"outcome": value if Schema.is_outcome(value) else "unknown",
		"channel": value if Schema.is_channel(value) else "app",
		"scope": value if Schema.is_scope(value) else "unknown",
	}
	return str(simple.get(key, value))

func _apply_action_field(entry: Dictionary, key: String, value: String) -> void:
	match key:
		"route":
			entry[key] = Schema.safe_route(value)
		"method":
			entry[key] = Schema.safe_method(value)
		_:
			entry[key] = Schema.safe_action(value)

func _apply_token_field(entry: Dictionary, key: String, value: String) -> void:
	if key == "reply_id":
		entry[key] = value.sha256_text().left(12)
	elif key == "trace_id":
		entry[key] = value if Schema.is_trace_id(value) else ""
	else:
		entry[key] = value if Schema.is_token(value) else ""

func _apply_detail_field(entry: Dictionary, key: String, value: String) -> void:
	entry[key] = (
		Schema.sanitize_text(value)
		if key == "detail" else Schema.sanitize_text(value, SHORT_FIELD_MAX_CHARS)
	)

func _normalize_entry(entry: Dictionary, category: String) -> void:
	if not Schema.is_level(entry.get("level")):
		entry["level"] = Schema.get_default_level(category, entry)
	if not Schema.is_category(entry.get("category")):
		entry["category"] = category
	if not Schema.is_outcome(entry.get("outcome")):
		entry["outcome"] = "unknown"
	if not Schema.is_origin(entry.get("origin")):
		entry["origin"] = "unknown"
	_normalize_trace(entry)
	_normalize_runtime(entry, category)

func _normalize_trace(entry: Dictionary) -> void:
	if entry.has("trace_id") and not Schema.is_trace_id(entry.get("trace_id")):
		entry.erase("trace_id")
	elif not entry.has("trace_id") and entry.get("category") == "network":
		entry["trace_id"] = Schema.new_trace_id("net")

func _normalize_runtime(entry: Dictionary, category: String) -> void:
	if category == "runtime":
		entry["uptime_ms"] = int(entry.get("uptime_ms", entry.get("elapsed_ms", 0)))
		entry["pid"] = int(entry.get("pid", _environment.get_process_id()))

func _write_entry(serialized: PackedByteArray) -> Dictionary:
	var size := serialized.size() + 1
	if _archive_size() < 0 or _archive_total_size() < 0:
		return {"error": ERR_FILE_CANT_READ, "limit_rejected": false}
	var segment_limit := maxi(1, floori(float(_max_bytes) / float(MAX_SEGMENTS)))
	if _archive_bytes > 0 and _archive_bytes + size > segment_limit:
		var rotate_error := _rotate_archive()
		if rotate_error != OK:
			return {"error": rotate_error, "limit_rejected": false}
	var error := _evict_archive_bytes(size)
	if error == OK:
		error = _append_entry_file(_path(_id, ".jsonl"), serialized)
	return {"error": error, "limit_rejected": false}

func _evict_archive_bytes(required: int) -> Error:
	# Fixed segment count bounds eviction, including a single entry larger than a segment.
	for index in range(MAX_SEGMENTS - 1, 0, -1):
		if _archive_total_size() + required <= _max_bytes:
			return OK
		var path := _path(_id, ".%d.jsonl" % index)
		if not FileAccess.file_exists(path):
			continue
		var size := _jsonl_size(path)
		if size < 0:
			return ERR_FILE_CANT_READ
		var error := DirAccess.remove_absolute(path)
		if error != OK:
			return error
		_archive_total_bytes -= size
		_meta["complete"] = false
	return OK if _archive_total_size() + required <= _max_bytes else ERR_OUT_OF_MEMORY

func _append_entry_file(path: String, serialized: PackedByteArray) -> Error:
	var error := OK
	var file := _archive_handle
	if file == null or _archive_path != path:
		_close_archive()
		file = FileAccess.open(path, FileAccess.READ_WRITE if FileAccess.file_exists(path) else FileAccess.WRITE)
		_archive_handle = file
		_archive_path = path if file != null else ""
	if file == null:
		error = FileAccess.get_open_error()
		_archive_bytes = -1
		_has_archive_failed = true
	else:
		file.seek_end()
		file.store_buffer(serialized)
		file.store_8(LINE_FEED_BYTE)
		error = file.get_error()
		if error == OK:
			_archive_bytes += serialized.size() + 1
			_archive_total_bytes = maxi(0, _archive_total_size()) + serialized.size() + 1
			_has_archive_failed = false
		else:
			_archive_bytes = -1
			_has_archive_failed = true
			_close_archive()
	return error

func _flush_archive() -> void:
	if _archive_handle == null:
		return
	_archive_handle.flush()
	var error := _archive_handle.get_error()
	if error != OK:
		_on_write_error(error)

func _close_archive() -> void:
	if _archive_handle != null:
		_archive_handle.flush()
		_archive_handle.close()
	_archive_handle = null
	_archive_path = ""

func _valid_run_metadata(data: Variant, id: String) -> bool:
	return data is Dictionary and data.get("id") == id and (data.get("pid") is float or data.get("pid") is int)

func _write_export(destination_zip: String, events: String, readable: String, environment: String) -> Error:
	var zip := ZIPPacker.new()
	var error := zip.open(destination_zip)
	if error != OK:
		return error
	var files: Array[Dictionary] = [
		{"name": "events.jsonl", "content": events},
		{"name": "readable.txt", "content": readable},
		{"name": "environment.json", "content": environment},
	]
	for item in files:
		error = _write_export_file(zip, str(item.get("name", "")), str(item.get("content", "")))
		if error != OK:
			break
	var closed := zip.close()
	if error == OK:
		error = closed
	if error != OK:
		DirAccess.remove_absolute(destination_zip)
	return error

func _write_export_file(zip: ZIPPacker, name: String, content: String) -> Error:
	var error := zip.start_file(name)
	if error != OK:
		return error
	error = zip.write_file(content.to_utf8_buffer())
	if error != OK:
		return error
	return zip.close_file()

func _valid_archive_entry(value: Variant) -> bool:
	if not value is Dictionary:
		return false
	var event: Variant = value.get("event")
	var timestamp: Variant = value.get("time")
	var level: Variant = value.get("level")
	var module: Variant = value.get("module")
	if not event is String or _token.search(event) == null or not timestamp is String:
		return false
	if level not in Schema.LEVELS or module not in MODULES:
		return false
	return not value.has("category") or Schema.is_category(value.get("category"))

func _safe_archive_entry(value: Dictionary) -> Dictionary:
	var event := str(value.get("event", ""))
	var timestamp := str(value.get("time", ""))
	var level := str(value.get("level", "INFO"))
	var module := str(value.get("module", "app"))
	var category := Schema.get_category_for(event, value)
	var safe := {
		"event": event, "time": timestamp.left(METADATA_TIME_MAX_CHARS), "level": level,
		"module": module, "message": Schema.explain_event(event),
		"category": category, "code": "", "detail": "",
	}
	_copy_metrics(safe, value)
	_copy_strings(safe, value)
	_copy_identifiers(safe, value)
	_copy_enums(safe, value)
	_copy_actions(safe, value)
	_copy_payload(safe, value)
	if not safe.has("origin"):
		safe["origin"] = Schema.infer_origin(event, value, category)
	return safe

func _copy_metrics(safe: Dictionary, value: Dictionary) -> void:
	for key in Schema.METRICS + ARCHIVE_METRIC_FIELDS:
		var metric: Variant = value.get(key)
		if metric is bool or metric is int or metric is float:
			safe[key] = metric

func _copy_strings(safe: Dictionary, value: Dictionary) -> void:
	for key in ARCHIVE_STRING_FIELDS:
		var item: Variant = value.get(key)
		if item is String and (key == "schema_missing" or _token.search(item) != null):
			safe[key] = _safe_archive_string(key, item)

func _safe_archive_string(key: String, value: String) -> String:
	if key in ["reply_id", "run_id"]:
		return value
	if key == "code":
		return Schema.safe_code(value)
	if key == "phase":
		return Schema.safe_phase(value)
	return Schema.sanitize_text(value, ARCHIVE_STRING_MAX_CHARS)

func _copy_identifiers(safe: Dictionary, value: Dictionary) -> void:
	var trace_id: Variant = value.get("trace_id")
	if trace_id is String and Schema.is_trace_id(trace_id):
		safe["trace_id"] = trace_id
	for key in ARCHIVE_IDENTIFIER_FIELDS:
		var identifier: Variant = value.get(key)
		if identifier is String and Schema.is_token(identifier):
			safe[key] = identifier

func _copy_enums(safe: Dictionary, value: Dictionary) -> void:
	for key in ARCHIVE_ENUM_FIELDS:
		var item: Variant = value.get(key)
		if not item is String:
			continue
		var valid := _is_valid_archive_enum(key, item)
		if valid:
			safe[key] = item

func _is_valid_archive_enum(key: String, value: String) -> bool:
	match key:
		"channel":
			return Schema.is_channel(value)
		"scope":
			return Schema.is_scope(value)
		"outcome":
			return Schema.is_outcome(value)
		"origin":
			return Schema.is_origin(value)
		_:
			return false

func _copy_actions(safe: Dictionary, value: Dictionary) -> void:
	for key in ARCHIVE_ACTION_FIELDS:
		var action: Variant = value.get(key)
		if action is String:
			safe[key] = Schema.safe_action(action)
	var method: Variant = value.get("method")
	if method is String:
		safe["method"] = Schema.safe_method(method)
	var route: Variant = value.get("route")
	if route is String:
		safe["route"] = Schema.safe_route(route)

func _copy_payload(safe: Dictionary, value: Dictionary) -> void:
	var detail: Variant = value.get("detail")
	if detail is String:
		safe["detail"] = Schema.sanitize_text(detail)
	var stack: Variant = value.get("stack")
	if stack is Array:
		safe["stack"] = Schema.sanitize_stack(stack)
	var data: Variant = value.get("data")
	if data is Dictionary:
		safe["data"] = Schema.sanitize_data(data)
