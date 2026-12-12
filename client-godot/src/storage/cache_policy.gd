extends RefCounted
## 缓存策略：容量档位、分类统计、LRU 淘汰与安全清理计划。
## 自动淘汰和手动清理共用媒体分类和文件删除规则。
## 扫描中的 SQLite 计数只在用户显式扫描时执行只读短查询，不参与后台轮询。

const CAPACITY_OPTIONS_MIB: Array[int] = [256, 512, 1024, 2048]
const DEFAULT_CAPACITY_MIB := 512
const MONTH_OPTIONS: Array[int] = [6, 3, 1]
const MODE_MONTHS := "months"
const MODE_ALL_MEDIA := "all_media"
const MODE_ALL_CACHE := "all_cache"
const CATEGORY_USER_AUDIO := "user_audio"
const CATEGORY_ASSISTANT_TTS := "assistant_tts"
const CATEGORY_IMAGES := "images"
const CATEGORY_DATABASE := "database"
const CATEGORY_RECOVERY := "recovery"
const MEDIA_CATEGORIES: Array[String] = [CATEGORY_USER_AUDIO, CATEGORY_IMAGES]
const RECOVERY_KEEP := 3
const RECOVERY_PREFIX := "history.db.recovery-"
const RECOVERY_METADATA := "metadata.json"
const RECOVERY_CLEANUP_SUFFIX := ".cleanup"
const Access = preload("res://src/storage/sqlite_statement_executor.gd")
const Schema = preload("res://src/storage/local_database_schema.gd")
const UNSENT_SQL := """
SELECT content, state FROM local_messages
WHERE role='user' AND state IN ('pending','waiting_history','sending','failed')
ORDER BY local_seq
"""

const BYTES_PER_MIB := 1024 * 1024
const MONTHS_PER_YEAR := 12
const MINUTES_PER_HOUR := 60
const SQLITE_HEADER_TEXT_SIZE := 15
const SQLITE_HEADER_SIZE := 16
const MISSING_LAST_USED := 1 << 62
const MAX_MANIFEST_BYTES := 8192


static func list_capacity_options() -> Array[int]:
	return CAPACITY_OPTIONS_MIB.duplicate()


static func normalize_capacity_mib(value: Variant) -> int:
	if not (value is int or value is float):
		return DEFAULT_CAPACITY_MIB
	var candidate := int(value)
	return candidate if CAPACITY_OPTIONS_MIB.has(candidate) else DEFAULT_CAPACITY_MIB


static func compute_capacity_bytes(mib: int) -> int:
	return maxi(0, mib) * BYTES_PER_MIB


static func create_months_mode(months: int) -> Dictionary:
	return {"kind": MODE_MONTHS, "months": maxi(1, months)}


static func create_all_media_mode() -> Dictionary:
	return {"kind": MODE_ALL_MEDIA}


static func create_all_cache_mode() -> Dictionary:
	return {"kind": MODE_ALL_CACHE}


# 自然月：保留日/时/分/秒，日期溢出时夹到目标月份最后一天。
static func _compute_month_cutoff(now_unix: int, months: int, bias_minutes: int) -> int:
	var local := Time.get_datetime_dict_from_unix_time(
		now_unix + bias_minutes * MINUTES_PER_HOUR
	)
	var month_index := (
		int(local.year) * MONTHS_PER_YEAR + int(local.month) - 1 - maxi(0, months)
	)
	var year := int(floor(float(month_index) / float(MONTHS_PER_YEAR)))
	var month := month_index - year * MONTHS_PER_YEAR + 1
	var day := mini(int(local.day), _days_in_month(year, month))
	var value := {
		"year": year,
		"month": month,
		"day": day,
		"hour": int(local.hour),
		"minute": int(local.minute),
		"second": int(local.second),
	}
	return Time.get_unix_time_from_datetime_dict(value) - bias_minutes * MINUTES_PER_HOUR


# bias_minutes 为 null 时使用系统时区；显式传入 0 表示按 UTC 计算。
static func _resolve_bias_minutes(value: Variant) -> int:
	if value is int or value is float:
		return int(value)
	return int(Time.get_time_zone_from_system().get("bias", 0))


static func create_cleanup_plan(
	entries: Array[Dictionary],
	mode: Dictionary,
	now_unix: int,
	bias_minutes: Variant = null
) -> Dictionary:
	var cutoff := -1
	if str(mode.get("kind", MODE_MONTHS)) == MODE_MONTHS:
		cutoff = _compute_month_cutoff(
			now_unix, int(mode.get("months", 1)), _resolve_bias_minutes(bias_minutes)
		)
	var files: Array[Dictionary] = []
	var bytes := 0
	var protected_bytes := 0
	var protected_count := 0
	var pinned_bytes := 0
	var pinned_count := 0
	for raw in entries:
		var entry := _normalize(raw)
		if bool(entry.get("protected", false)):
			protected_count += 1
			protected_bytes += int(entry.get("bytes", 0))
			continue
		if bool(entry.get("pinned", false)):
			pinned_count += 1
			pinned_bytes += int(entry.get("bytes", 0))
			continue
		if not _eligible(entry, mode, cutoff):
			continue
		files.append(entry)
		bytes += int(entry.get("bytes", 0))
	return {
		"ok": true,
		"mode": mode.duplicate(true),
		"cutoff": cutoff,
		"files": files,
		"count": files.size(),
		"bytes": bytes,
		"protected_count": protected_count,
		"protected_bytes": protected_bytes,
		"pinned_count": pinned_count,
		"pinned_bytes": pinned_bytes,
		"skipped_count": protected_count + pinned_count,
	}


static func enforce_limit(audio: String, images: String, limit: int) -> Dictionary:
	var entries := scan_audio(audio)
	entries.append_array(scan_images(images))
	var plan := create_capacity_plan(entries, limit)
	return execute(plan, remove_entry)


## 容量淘汰只处理未受保护的普通媒体；TTS 与数据库永不参与。
static func create_capacity_plan(
	entries: Array[Dictionary], max_bytes: int
) -> Dictionary:
	var total := 0
	var candidates: Array[Dictionary] = []
	var protected_bytes := 0
	var pinned_bytes := 0
	var skipped := 0
	for raw in entries:
		var entry := _normalize(raw)
		if bool(entry.get("protected", false)):
			protected_bytes += int(entry.get("bytes", 0))
			skipped += 1
			continue
		if str(entry.get("category", "")) not in MEDIA_CATEGORIES:
			continue
		total += int(entry.get("bytes", 0))
		if bool(entry.get("pinned", false)):
			pinned_bytes += int(entry.get("bytes", 0))
			skipped += 1
			continue
		candidates.append(entry)
	var limit := maxi(0, max_bytes)
	if total <= limit:
		return {
			"ok": true,
			"files": [],
			"count": 0,
			"bytes": 0,
			"total_bytes": total,
			"remaining_bytes": total,
			"limit_bytes": limit,
			"protected_bytes": protected_bytes,
			"pinned_bytes": pinned_bytes,
			"skipped_count": skipped,
		}
	candidates.sort_custom(
		func(a: Dictionary, b: Dictionary) -> bool:
			return _lru_key(a) < _lru_key(b)
	)
	var files: Array[Dictionary] = []
	var freed := 0
	for entry in candidates:
		if total <= limit:
			break
		files.append(entry)
		freed += int(entry.get("bytes", 0))
		total -= int(entry.get("bytes", 0))
	return {
		"ok": true,
		"files": files,
		"count": files.size(),
		"bytes": freed,
		"total_bytes": total + freed,
		"remaining_bytes": total,
		"limit_bytes": limit,
		"protected_bytes": protected_bytes,
		"pinned_bytes": pinned_bytes,
		"skipped_count": skipped,
	}


## 预览与执行共用同一份冻结计划：预览不删除，执行只删除计划内的条目。
static func execute(plan_result: Dictionary, remove: Callable) -> Dictionary:
	var raw_files: Variant = plan_result.get("files", [])
	var files: Array[Dictionary] = []
	if raw_files is Array:
		files.assign(raw_files)
	if not remove.is_valid():
		return {
			"ok": false,
			"code": "REMOVE_UNAVAILABLE",
			"removed_count": 0,
			"freed_bytes": 0,
			"skipped": files.duplicate(true),
			"skipped_count": files.size(),
		}
	var removed := 0
	var freed := 0
	var skipped: Array[Dictionary] = []
	for raw in files:
		if not raw is Dictionary:
			continue
		var entry := _normalize(raw)
		var result := int(remove.call(entry))
		if result == OK:
			removed += 1
			freed += int(entry.get("bytes", 0))
		else:
			entry["reason"] = error_string(result)
			skipped.append(entry)
	return {
		"ok": skipped.is_empty(),
		"code": "OK" if skipped.is_empty() else "PARTIAL",
		"removed_count": removed,
		"freed_bytes": freed,
		"skipped": skipped,
		"skipped_count": skipped.size(),
	}


static func remove_entry(entry: Dictionary) -> Error:
	var category := str(entry.get("category", ""))
	if category in [CATEGORY_DATABASE, CATEGORY_RECOVERY]:
		return ERR_UNAUTHORIZED
	var path := str(entry.get("path", ""))
	if path.is_empty():
		return ERR_INVALID_PARAMETER
	var result := OK
	if not FileAccess.file_exists(path):
		return ERR_FILE_NOT_FOUND
	if category == CATEGORY_USER_AUDIO:
		var manifest := str(entry.get("manifest_path", ""))
		if manifest.is_empty():
			manifest = path.get_basename() + ".json"
		var metadata := read_manifest(manifest)
		if _audio_purpose(metadata) != CATEGORY_USER_AUDIO or metadata.get("pinned", false):
			return ERR_BUSY
		if get_entry_last_used(metadata, path) != entry.last_used:
			return ERR_BUSY
		result = DirAccess.remove_absolute(path)
		if result == OK and FileAccess.file_exists(manifest):
			result = DirAccess.remove_absolute(manifest)
		return result
	if category != CATEGORY_IMAGES or image_last_used(path) != entry.last_used:
		return ERR_BUSY
	result = DirAccess.remove_absolute(path)
	if result == OK and FileAccess.file_exists(path + ".used"):
		result = DirAccess.remove_absolute(path + ".used")
	return result


## 统计当前账号（或给定目录）的消息库、图片、用户语音与受保护 TTS。
static func scan(
	audio_directory: String, image_directory: String, history_directory: String
) -> Dictionary:
	var entries: Array[Dictionary] = []
	var messages := -1
	var database_count := 0
	var database_bytes := 0
	var recovery_count := 0
	var recovery_bytes := 0
	entries.append_array(scan_audio(audio_directory))
	entries.append_array(scan_images(image_directory))
	var history := open_safe_history_directory(history_directory)
	if history != null:
		if _safe_database_files(history):
			var db_path := history.get_current_dir().path_join("history.db")
			var db_entry := _database_entry(db_path)
			entries.append(db_entry)
			database_count = 1
			database_bytes = int(db_entry.get("bytes", 0))
			messages = _count_messages(db_path)
		var groups := _scan_recovery(history)
		entries.append_array(groups)
		recovery_count = groups.size()
		recovery_bytes = _sum_recovery_bytes(groups)
	var stats: Dictionary = {
		"ok": true,
		"total_bytes": 0,
		"messages": messages,
		"database_count": database_count,
		"database_bytes": database_bytes,
		"recovery_count": recovery_count,
		"recovery_bytes": recovery_bytes,
		"images_bytes": 0,
		"user_audio_bytes": 0,
		"assistant_tts_bytes": 0,
		"entries": entries,
	}
	for entry in entries:
		var size := int(entry.get("bytes", 0))
		stats["total_bytes"] = int(stats.get("total_bytes", 0)) + size
		match str(entry.get("category", "")):
			CATEGORY_IMAGES:
				stats["images_bytes"] = int(stats.get("images_bytes", 0)) + size
			CATEGORY_USER_AUDIO:
				stats["user_audio_bytes"] = int(stats.get("user_audio_bytes", 0)) + size
			CATEGORY_ASSISTANT_TTS:
				stats["assistant_tts_bytes"] = (
					int(stats.get("assistant_tts_bytes", 0)) + size
				)
	return stats


static func create_recovery_cleanup_plan(entries: Array[Dictionary], keep: int = RECOVERY_KEEP) -> Dictionary:
	var sorted: Array[Dictionary] = []
	for entry in entries:
		if entry.get("category", "") == CATEGORY_RECOVERY:
			sorted.append(entry)
	sorted.sort_custom(_newest_recovery_first)
	var kept_count := clampi(keep, 0, sorted.size())
	var kept: Array[Dictionary] = sorted.slice(0, kept_count)
	var groups: Array[Dictionary] = sorted.slice(kept_count)
	return {
		"ok": true, "groups": groups, "count": groups.size(), "bytes": _sum_recovery_bytes(groups),
		"kept_count": kept_count, "kept_bytes": _sum_recovery_bytes(kept), "kept": kept, "skipped": [],
	}


static func scan_recovery(history_directory: String) -> Array[Dictionary]:
	var history := open_safe_history_directory(history_directory)
	return _scan_recovery(history) if history != null else []


static func execute_recovery_cleanup(plan: Dictionary, remove_group: Callable) -> Dictionary:
	var removed := 0
	var freed := 0
	var skipped: Array[Dictionary] = []
	for group: Dictionary in plan.get("groups", []):
		var result: Dictionary = remove_group.call(group)
		if result.get("ok", false):
			removed += 1
			freed += int(result.get("bytes", 0))
		else:
			var candidate := group.duplicate()
			candidate["reason"] = result.get("code", "RECOVERY_REMOVE_FAILED")
			candidate["backup_id"] = result.get("backup_id", group.get("backup_id", ""))
			skipped.append(candidate)
	return {
		"ok": skipped.is_empty(), "code": "OK" if skipped.is_empty() else "PARTIAL",
		"removed_count": removed, "freed_bytes": freed, "skipped": skipped, "skipped_count": skipped.size(),
	}


static func remove_recovery_group(history_directory: String, group_path: String) -> Dictionary:
	var history := open_safe_history_directory(history_directory)
	if history == null:
		return _recovery_failure("RECOVERY_DIRECTORY_UNAVAILABLE", "备份目录不可用。")
	var name := group_path.get_file()
	if _normalized_path(group_path) != history.get_current_dir().path_join(name):
		return _recovery_failure("RECOVERY_PATH_INVALID", "备份不在当前账号目录。")
	var group := _recovery_entry(history, name)
	if group.is_empty():
		return _recovery_failure("RECOVERY_GROUP_UNAVAILABLE", "备份无法读取或已移动。")
	var original := name.trim_suffix(RECOVERY_CLEANUP_SUFFIX)
	var staged := original + RECOVERY_CLEANUP_SUFFIX
	if name != staged:
		if path_exists(history, staged) or history.rename(name, staged) != OK:
			return _recovery_failure("RECOVERY_STAGE_FAILED", "无法改名待清理备份。")
	var staged_path := history.get_current_dir().path_join(staged)
	if OS.get_name() == "Windows":
		staged_path = staged_path.replace("/", "\\")
	var error := OS.move_to_trash(staged_path)
	if error == OK and not path_exists(history, staged):
		return {"ok": true, "code": "OK", "bytes": group.get("bytes", 0)}
	if path_exists(history, original) or history.rename(staged, original) != OK:
		var failure := _recovery_failure("RECOVERY_RESTORE_FAILED", "清理失败，待清理备份无法改回原名。")
		failure["backup_id"] = staged
		return failure
	return _recovery_failure("RECOVERY_REMOVE_FAILED", "清理失败，备份已保留。")


static func read_unsent_from_recovery(group_path: String, expected_scope: String) -> Dictionary:
	var path := _normalized_path(group_path)
	var directory := path.get_base_dir()
	if expected_scope.is_empty() or directory.get_file() != expected_scope:
		return _recovery_failure("RECOVERY_SCOPE_UNKNOWN", "不可提取，备份归属未知。")
	var history := open_safe_history_directory(directory)
	if history == null:
		return _recovery_failure("RECOVERY_DIRECTORY_UNAVAILABLE", "备份目录不可用。")
	var group := _recovery_entry(history, path.get_file())
	if group.is_empty():
		return _recovery_failure("RECOVERY_GROUP_UNAVAILABLE", "备份无法读取或已移动。")
	var legacy: bool = group.get("metadata_status", "") == "legacy"
	var source := path if legacy else path.path_join("history.db")
	var has_wal := false
	if not legacy:
		var metadata := read_manifest(path.path_join(RECOVERY_METADATA))
		if metadata.get("scope", "") != expected_scope:
			return _recovery_failure("RECOVERY_SCOPE_UNKNOWN", "不可提取，备份归属未知。")
		var contents: Variant = metadata.get("contents", [])
		if not contents is Array or not contents.has("history.db"):
			return _recovery_failure("RECOVERY_DATABASE_UNAVAILABLE", "不可提取，备份未包含主库。")
		has_wal = FileAccess.file_exists(source + "-wal")
		if has_wal != contents.has("history.db-wal"):
			return _recovery_failure("RECOVERY_METADATA_INVALID", "不可提取，备份文件与元数据不一致。")
	if not bool(group.get("readable", false)):
		return _recovery_failure("RECOVERY_DATABASE_UNAVAILABLE", "不可提取，备份缺少可读数据库。")
	return query_database_copy(source, has_wal, directory, _query_unsent.bind(expected_scope, legacy))


static func _query_unsent(access: Access, expected_scope: String, legacy: bool) -> Dictionary:
	if legacy:
		var owner := access.query(Schema.READ_SCOPE_KEY)
		if not owner.get("ok", false) or access.get_first_row(owner).get("scope_key", "") != expected_scope:
			return _recovery_failure("RECOVERY_SCOPE_UNKNOWN", "不可提取，备份归属未知。")
	var result := access.query(UNSENT_SQL)
	if not result.get("ok", false):
		return _recovery_failure("RECOVERY_QUERY_FAILED", "无法读取备份中的未发送消息。")
	return {"ok": true, "code": "OK", "entries": access.get_rows(result)}


static func _scan_recovery(history: DirAccess) -> Array[Dictionary]:
	var groups: Array[Dictionary] = []
	if history.list_dir_begin() != OK:
		return groups
	var name := history.get_next()
	while not name.is_empty():
		var entry := _recovery_entry(history, name)
		if not entry.is_empty():
			groups.append(entry)
		name = history.get_next()
	history.list_dir_end()
	return groups


static func _recovery_entry(history: DirAccess, name: String) -> Dictionary:
	var id := name.trim_suffix(RECOVERY_CLEANUP_SUFFIX)
	if not _recovery_name_valid(history, name, id):
		return {}
	var parts := id.trim_prefix(RECOVERY_PREFIX).split("-")
	if parts.size() not in [1, 2] or not _recovery_id_parts_valid(parts):
		return {}
	var root := history.get_current_dir()
	var path := root.path_join(name)
	if not _normalized_path(path).begins_with(root + "/"):
		return {}
	var is_group := parts.size() == 2
	if not _recovery_kind_matches(history, name, is_group):
		return {}
	var size := _safe_tree_bytes(path) if is_group else readable_file_size(path)
	if size < 0:
		return {}
	var metadata := read_manifest(path.path_join(RECOVERY_METADATA)) if is_group else {}
	var state := _recovery_metadata_state(metadata, root, path, is_group)
	return {
		"path": path, "bytes": size, "category": CATEGORY_RECOVERY,
		"created_at": _recovery_timestamp(metadata, path, is_group), "backup_id": name,
		"metadata_status": str(state["metadata_status"]), "readable": bool(state["readable"]),
	}


static func _recovery_name_valid(
	history: DirAccess, name: String, id: String
) -> bool:
	if not id.begins_with(RECOVERY_PREFIX):
		return false
	if name.get_file() != name:
		return false
	return not history.is_link(name)


static func _recovery_kind_matches(
	history: DirAccess, name: String, is_group: bool
) -> bool:
	if is_group != history.dir_exists(name):
		return false
	return is_group or history.file_exists(name)


static func _recovery_metadata_state(
	metadata: Dictionary, root: String, path: String, is_group: bool
) -> Dictionary:
	var scope: Variant = metadata.get("scope", "")
	var valid: bool = scope is String and scope == root.get_file() and not metadata.is_empty()
	if not is_group:
		return {"metadata_status": "legacy", "readable": _is_sqlite_file(path)}
	var readable := valid and _is_sqlite_file(path.path_join("history.db"))
	return {
		"metadata_status": "valid" if valid else "invalid",
		"readable": readable,
	}


static func _recovery_id_parts_valid(parts: PackedStringArray) -> bool:
	for part in parts:
		if not part.is_valid_int() or part.begins_with("+") or part.begins_with("-"):
			return false
	return true


static func _recovery_timestamp(metadata: Dictionary, path: String, is_group: bool) -> int:
	var value: Variant = metadata.get("created_at_utc_ms", 0)
	if (value is int or value is float) and is_finite(float(value)) and value > 0:
		return int(value)
	if is_group:
		for name in [RECOVERY_METADATA, "history.db", "history.db-wal", "history.db-shm"]:
			var stamp := _modified_time(path.path_join(name))
			if stamp > 0:
				return stamp * 1000
	return _modified_time(path) * 1000


static func _sum_recovery_bytes(groups: Array[Dictionary]) -> int:
	var bytes := 0
	for group in groups:
		bytes += int(group.get("bytes", 0))
	return bytes


static func _newest_recovery_first(first: Dictionary, second: Dictionary) -> bool:
	var first_time: int = first.get("created_at", 0)
	var second_time: int = second.get("created_at", 0)
	if first_time == second_time:
		return str(first.get("backup_id", "")) > str(second.get("backup_id", ""))
	return first_time > second_time


static func _safe_tree_bytes(path: String) -> int:
	var directory := DirAccess.open(path)
	if directory == null:
		return -1
	directory.include_hidden = true
	if directory.list_dir_begin() != OK:
		return -1
	var total := 0
	var name := directory.get_next()
	while not name.is_empty():
		var child := path.path_join(name)
		if directory.is_link(name) or not _normalized_path(child).begins_with(path + "/"):
			return -1
		var size := _safe_tree_bytes(child) if directory.current_is_dir() else readable_file_size(child)
		if size < 0:
			return -1
		total += size
		name = directory.get_next()
	directory.list_dir_end()
	return total


static func open_safe_history_directory(path: String) -> DirAccess:
	var cursor := _normalized_path(path)
	if cursor.is_empty():
		return null
	while not cursor.get_file().is_empty():
		var parent := cursor.get_base_dir()
		var access := DirAccess.open(parent)
		if access == null or access.is_link(cursor.get_file()):
			return null
		cursor = parent
	return DirAccess.open(path)


static func _normalized_path(path: String) -> String:
	if not path.is_absolute_path():
		return ""
	return ProjectSettings.globalize_path(path).replace("\\", "/").simplify_path()


static func path_exists(directory: DirAccess, name: String) -> bool:
	return directory.file_exists(name) or directory.dir_exists(name) or directory.is_link(name)


static func readable_file_size(path: String) -> int:
	var file := FileAccess.open(path, FileAccess.READ)
	if file == null:
		return -1
	var size := file.get_length()
	file.close()
	return size


static func copy_checked(source: String, target: String) -> int:
	var size := readable_file_size(source)
	if size < 0 or DirAccess.copy_absolute(source, target) != OK:
		return -1
	return size if readable_file_size(target) == size else -1


static func query_database_copy(source: String, has_wal: bool, workspace: String, query: Callable) -> Dictionary:
	var temp := workspace.path_join(".history-read-%d-%d" % [Time.get_ticks_usec(), randi()])
	if DirAccess.make_dir_absolute(temp) != OK:
		return _recovery_failure("CACHE_TEMP_CREATE_FAILED", "无法创建只读临时副本目录。")
	var target := temp.path_join("history.db")
	var result: Dictionary
	if copy_checked(source, target) < 0 or (has_wal and copy_checked(source + "-wal", target + "-wal") < 0):
		result = _recovery_failure("CACHE_TEMP_COPY_FAILED", "无法复制备份数据库或 WAL。")
	else:
		result = query_read_only(target, query)
	var error := remove_temporary_directory(temp)
	if error != OK:
		var failure := _recovery_failure("CACHE_TEMP_CLEANUP_FAILED", "无法删除临时副本（%s）。" % temp.get_file())
		failure["previous_code"] = result.get("code", "")
		return failure
	return result


static func query_read_only(path: String, query: Callable) -> Dictionary:
	var db: Object = ClassDB.instantiate("SQLite") if ClassDB.class_exists("SQLite") else null
	if db == null:
		return _recovery_failure("STORAGE_UNAVAILABLE", "SQLite 暂不可用。")
	var absolute := _normalized_path(path)
	if not absolute.begins_with("/"):
		absolute = "/" + absolute
	var uri_path := absolute.uri_encode().replace("%2F", "/").replace("%3A", ":")
	db.default_extension = ""
	db.path = "file://%s?mode=ro" % uri_path
	db.verbosity_level = 0
	if not db.open_db():
		return _recovery_failure("CACHE_OPEN_FAILED", "无法以只读方式打开数据库。")
	var result: Dictionary = query.call(Access.new(db))
	if not db.close_db():
		return _recovery_failure("CACHE_CLOSE_FAILED", "无法关闭只读数据库。")
	return result


static func remove_temporary_directory(path: String) -> Error:
	var directory := DirAccess.open(path)
	if directory == null:
		return ERR_CANT_OPEN
	directory.include_hidden = true
	if directory.list_dir_begin() != OK:
		return ERR_CANT_OPEN
	var name := directory.get_next()
	while not name.is_empty():
		if directory.current_is_dir() or directory.is_link(name) or directory.remove(name) != OK:
			return ERR_CANT_CREATE
		name = directory.get_next()
	directory.list_dir_end()
	return DirAccess.remove_absolute(path)


static func _recovery_failure(code: String, message: String) -> Dictionary:
	return {"ok": false, "code": code, "error": message, "entries": []}


## 扫描语音目录，供容量策略与缓存实现共用。
static func scan_audio(directory: String) -> Array[Dictionary]:
	var entries: Array[Dictionary] = []
	if directory.is_empty() or not DirAccess.dir_exists_absolute(directory):
		return entries
	for name in DirAccess.get_files_at(directory):
		if not name.ends_with(".audio"):
			continue
		var path := directory.path_join(name)
		var manifest_path := path.get_basename() + ".json"
		var metadata := read_manifest(manifest_path)
		var purpose := _audio_purpose(metadata)
		entries.append({
			"path": path,
			"manifest_path": manifest_path,
			"bytes": get_file_size(path),
			"category": purpose,
			"protected": purpose == CATEGORY_ASSISTANT_TTS,
			"pinned": bool(metadata.get("pinned", false)),
			"last_used": get_entry_last_used(metadata, path),
			"id": str(metadata.get("id", name.trim_suffix(".audio"))),
		})
	return entries


## 图片本身保持原始字节，旁边的时间文件仅在成功读取图片后更新。
static func image_last_used(path: String) -> int:
	var marker := path + ".used"
	return _modified_time(marker) if FileAccess.file_exists(marker) else _modified_time(path)


## 扫描图片目录，供容量策略与缓存实现共用。
static func scan_images(directory: String) -> Array[Dictionary]:
	var entries: Array[Dictionary] = []
	for path in _find_files(directory, ".image"):
		entries.append({
			"path": path,
			"bytes": get_file_size(path),
			"category": CATEGORY_IMAGES,
			"protected": false,
			"pinned": false,
			"last_used": image_last_used(path),
		})
	return entries


static func _database_entry(path: String) -> Dictionary:
	var total := get_file_size(path)
	var last_used := _modified_time(path)
	for suffix in ["-wal", "-shm"]:
		var sidecar: String = path + str(suffix)
		if FileAccess.file_exists(sidecar):
			total += get_file_size(sidecar)
			last_used = maxi(last_used, _modified_time(sidecar))
	return {
		"path": path,
		"bytes": total,
		"category": CATEGORY_DATABASE,
		"protected": true,
		"pinned": false,
		"last_used": last_used,
	}


static func _safe_database_files(directory: DirAccess) -> bool:
	if not directory.file_exists("history.db"):
		return false
	for name in ["history.db", "history.db-wal", "history.db-shm"]:
		if directory.is_link(name) or directory.dir_exists(name):
			return false
	return true


# 只读短查询；由设置页显式扫描触发，不在后台轮询。
static func _count_messages(path: String) -> int:
	if not _is_sqlite_file(path):
		return -1
	if not ClassDB.class_exists("SQLite"):
		return -1
	var db: Object = ClassDB.instantiate("SQLite")
	if db == null:
		return -1
	db.path = path
	db.verbosity_level = 0
	if not db.open_db():
		return -1
	var count := -1
	if db.query("SELECT COUNT(*) AS count FROM messages") and not db.query_result.is_empty():
		count = int(db.query_result[0].get("count", -1))
	db.close_db()
	return count


static func _is_sqlite_file(path: String) -> bool:
	var file := FileAccess.open(path, FileAccess.READ)
	if file == null or file.get_length() < SQLITE_HEADER_SIZE:
		if file != null:
			file.close()
		return false
	var header := file.get_buffer(SQLITE_HEADER_SIZE)
	file.close()
	return (
		header.size() == SQLITE_HEADER_SIZE
		and header.slice(0, SQLITE_HEADER_TEXT_SIZE).get_string_from_ascii()
		== "SQLite format 3"
		and header[SQLITE_HEADER_TEXT_SIZE] == 0
	)


static func _eligible(
	entry: Dictionary, mode: Dictionary, cutoff: int
) -> bool:
	var kind := str(mode.get("kind", MODE_MONTHS))
	var category := str(entry.get("category", ""))
	if kind == MODE_MONTHS:
		if category not in MEDIA_CATEGORIES:
			return false
		var saved := int(entry.get("last_used", 0))
		return saved > 0 and saved < cutoff
	if kind == MODE_ALL_MEDIA:
		return category in MEDIA_CATEGORIES
	if kind == MODE_ALL_CACHE:
		# 历史库由 cache_settings_controller 单独清理；策略层只覆盖媒体。
		return category in MEDIA_CATEGORIES
	return false


static func _normalize(raw: Dictionary) -> Dictionary:
	return {
		"path": str(raw.get("path", "")),
		"manifest_path": str(raw.get("manifest_path", "")),
		"bytes": maxi(0, int(raw.get("bytes", 0))),
		"category": str(raw.get("category", "")),
		"protected": bool(raw.get("protected", false)),
		"pinned": bool(raw.get("pinned", false)),
		"last_used": int(raw.get("last_used", 0)),
		"id": str(raw.get("id", "")),
		"reason": str(raw.get("reason", "")),
	}


static func _lru_key(entry: Dictionary) -> int:
	var value := int(entry.get("last_used", 0))
	return value if value > 0 else MISSING_LAST_USED


static func _audio_purpose(metadata: Dictionary) -> String:
	var purpose := str(metadata.get("purpose", CATEGORY_ASSISTANT_TTS))
	if purpose == CATEGORY_USER_AUDIO:
		return CATEGORY_USER_AUDIO
	return CATEGORY_ASSISTANT_TTS


static func get_entry_last_used(metadata: Dictionary, path: String) -> int:
	for key in ["last_used", "last_used_unix", "saved_at_unix"]:
		var value: Variant = metadata.get(key)
		if (
			(value is int or value is float)
			and is_finite(float(value))
			and float(value) > 0.0
		):
			return int(value)
	return _modified_time(path)


static func read_manifest(path: String) -> Dictionary:
	if not FileAccess.file_exists(path):
		return {}
	var file := FileAccess.open(path, FileAccess.READ)
	if file == null:
		return {}
	if file.get_length() > MAX_MANIFEST_BYTES:
		file.close()
		return {}
	var text := file.get_as_text()
	file.close()
	var value: Variant = JSON.parse_string(text)
	return value if value is Dictionary else {}


static func _find_files(directory: String, suffix: String) -> Array[String]:
	var result: Array[String] = []
	if directory.is_empty() or not DirAccess.dir_exists_absolute(directory):
		return result
	for name in DirAccess.get_files_at(directory):
		if name.ends_with(suffix):
			result.append(directory.path_join(name))
	for child in DirAccess.get_directories_at(directory):
		result.append_array(_find_files(directory.path_join(child), suffix))
	return result


static func _modified_time(path: String) -> int:
	var value := int(FileAccess.get_modified_time(path))
	return value if value > 0 else 0


static func get_file_size(path: String) -> int:
	var file := FileAccess.open(path, FileAccess.READ)
	if file == null:
		return 0
	var size := file.get_length()
	file.close()
	return size


static func _days_in_month(year: int, month: int) -> int:
	match month:
		2:
			var is_leap_year := (
				year % 4 == 0 and (year % 100 != 0 or year % 400 == 0)
			)
			return 29 if is_leap_year else 28
		4, 6, 9, 11:
			return 30
		_:
			return 31
