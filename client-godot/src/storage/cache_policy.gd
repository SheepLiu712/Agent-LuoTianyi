extends RefCounted
## 缓存策略：容量档位、分类统计、LRU 淘汰与安全清理计划。
## 本模块只读文件与清单，不持有连接；执行删除必须由调用方显式传入 remove。
## 扫描中的 SQLite 计数只在用户显式扫描时执行只读短查询，不参与后台轮询。

const CAPACITY_OPTIONS_MIB: Array[int] = [128, 256, 512, 1024]
const DEFAULT_CAPACITY_MIB := 512
const MONTH_OPTIONS: Array[int] = [1, 3, 6]
const MODE_MONTHS := "months"
const MODE_ALL_MEDIA := "all_media"
const MODE_ALL_CACHE := "all_cache"
const CATEGORY_USER_AUDIO := "user_audio"
const CATEGORY_ASSISTANT_TTS := "assistant_tts"
const CATEGORY_IMAGES := "images"
const CATEGORY_DATABASE := "database"
const MEDIA_CATEGORIES: Array[String] = [CATEGORY_USER_AUDIO, CATEGORY_IMAGES]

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
		total += int(entry.get("bytes", 0))
		if bool(entry.get("protected", false)):
			protected_bytes += int(entry.get("bytes", 0))
			skipped += 1
			continue
		if str(entry.get("category", "")) not in MEDIA_CATEGORIES:
			continue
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
	if category == CATEGORY_DATABASE:
		return ERR_UNAUTHORIZED
	var path := str(entry.get("path", ""))
	if path.is_empty():
		return ERR_INVALID_PARAMETER
	var result := OK
	if category == CATEGORY_USER_AUDIO:
		var manifest := str(entry.get("manifest_path", ""))
		if manifest.is_empty():
			manifest = path.get_basename() + ".json"
		if FileAccess.file_exists(path):
			result = DirAccess.remove_absolute(path)
		if result == OK and FileAccess.file_exists(manifest):
			result = DirAccess.remove_absolute(manifest)
		return result
	if FileAccess.file_exists(path):
		return DirAccess.remove_absolute(path)
	return OK


## 统计当前账号（或给定目录）的消息库、图片、用户语音与受保护 TTS。
static func scan(
	audio_directory: String, image_directory: String, history_directory: String
) -> Dictionary:
	var entries: Array[Dictionary] = []
	var messages := -1
	var database_count := 0
	var database_bytes := 0
	entries.append_array(scan_audio(audio_directory))
	entries.append_array(scan_images(image_directory))
	for db_path in _find_files(history_directory, "history.db"):
		var db_entry := _database_entry(db_path)
		if db_entry.is_empty():
			continue
		entries.append(db_entry)
		database_count += 1
		database_bytes += int(db_entry.get("bytes", 0))
		var count := _count_messages(db_path)
		if count >= 0:
			messages = (0 if messages < 0 else messages) + count
	var stats: Dictionary = {
		"ok": true,
		"total_bytes": 0,
		"messages": messages,
		"database_count": database_count,
		"database_bytes": database_bytes,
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
			"last_used": _modified_time(path),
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


# 只读短查询；由设置页显式扫描触发，不在后台轮询。
static func _count_messages(path: String) -> int:
	if not FileAccess.file_exists(path) or not ClassDB.class_exists("SQLite"):
		return -1
	if not _is_sqlite_file(path):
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
		header.slice(0, SQLITE_HEADER_TEXT_SIZE).get_string_from_ascii()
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
