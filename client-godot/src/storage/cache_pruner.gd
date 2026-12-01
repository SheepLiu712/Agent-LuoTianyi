extends RefCounted
## 缓存策略：容量档位、分类统计、LRU 淘汰与安全清理计划。
## 本模块只读文件/清单，不持有连接；执行删除必须由调用方显式传入 remove。

const CAPACITY_OPTIONS_MIB: Array[int] = [256, 512, 1024, 2048]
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
const CACHE_CATEGORIES: Array[String] = [CATEGORY_USER_AUDIO, CATEGORY_IMAGES]


static func capacity_options() -> Array[int]:
	return CAPACITY_OPTIONS_MIB.duplicate()


static func normalize_capacity_mib(value: Variant) -> int:
	if not (value is int or value is float):
		return DEFAULT_CAPACITY_MIB
	var candidate := int(value)
	return candidate if CAPACITY_OPTIONS_MIB.has(candidate) else DEFAULT_CAPACITY_MIB


static func capacity_bytes(mib: int) -> int:
	return maxi(0, mib) * 1024 * 1024


static func mode_months(months: int) -> Dictionary:
	return {"kind": MODE_MONTHS, "months": maxi(1, months)}


static func mode_all_media() -> Dictionary:
	return {"kind": MODE_ALL_MEDIA}


static func mode_all_cache() -> Dictionary:
	return {"kind": MODE_ALL_CACHE}


## 自然月：保留日/时/分/秒，日期溢出时夹到目标月份最后一天。
static func month_cutoff(now_unix: int, months: int, bias_minutes: int = 0) -> int:
	var local := Time.get_datetime_dict_from_unix_time(now_unix + bias_minutes * 60)
	var month_index := int(local.year) * 12 + int(local.month) - 1 - maxi(0, months)
	var year := int(floor(float(month_index) / 12.0))
	var month := month_index - year * 12 + 1
	var day := mini(int(local.day), _days_in_month(year, month))
	var value := {
		"year": year,
		"month": month,
		"day": day,
		"hour": int(local.hour),
		"minute": int(local.minute),
		"second": int(local.second),
	}
	return Time.get_unix_time_from_datetime_dict(value) - bias_minutes * 60


static func plan(entries: Array, mode: Dictionary, now_unix: int, bias_minutes: int = 0) -> Dictionary:
	var cutoff := -1
	if str(mode.get("kind", MODE_MONTHS)) == MODE_MONTHS:
		cutoff = month_cutoff(now_unix, int(mode.get("months", 1)), bias_minutes)
	var files: Array[Dictionary] = []
	var bytes := 0
	var protected_bytes := 0
	var protected_count := 0
	var pinned_bytes := 0
	var pinned_count := 0
	for raw in entries:
		if not raw is Dictionary:
			continue
		var entry := _normalize(raw)
		if bool(entry.protected):
			protected_count += 1
			protected_bytes += int(entry.bytes)
			continue
		if bool(entry.pinned):
			pinned_count += 1
			pinned_bytes += int(entry.bytes)
			continue
		if not _eligible(entry, mode, cutoff):
			continue
		files.append(entry)
		bytes += int(entry.bytes)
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
static func capacity_plan(entries: Array, max_bytes: int) -> Dictionary:
	var total := 0
	var candidates: Array[Dictionary] = []
	var protected_bytes := 0
	var pinned_bytes := 0
	var skipped := 0
	for raw in entries:
		if not raw is Dictionary:
			continue
		var entry := _normalize(raw)
		total += int(entry.bytes)
		if bool(entry.protected):
			protected_bytes += int(entry.bytes)
			skipped += 1
			continue
		if not str(entry.category) in MEDIA_CATEGORIES:
			continue
		if bool(entry.pinned):
			pinned_bytes += int(entry.bytes)
			skipped += 1
			continue
		candidates.append(entry)
	var limit := maxi(0, max_bytes)
	if total <= limit:
		return {"ok": true, "files": [], "count": 0, "bytes": 0, "total_bytes": total,
			"limit_bytes": limit, "protected_bytes": protected_bytes, "pinned_bytes": pinned_bytes,
			"skipped_count": skipped}
	candidates.sort_custom(func(a, b): return _lru_key(a) < _lru_key(b))
	var files: Array[Dictionary] = []
	var freed := 0
	for entry in candidates:
		if total <= limit:
			break
		files.append(entry)
		freed += int(entry.bytes)
		total -= int(entry.bytes)
	return {"ok": true, "files": files, "count": files.size(), "bytes": freed, "total_bytes": total + freed,
		"remaining_bytes": total, "limit_bytes": limit, "protected_bytes": protected_bytes,
		"pinned_bytes": pinned_bytes, "skipped_count": skipped}


## 预览与执行共用同一份冻结计划：预览不删除，执行只删除计划内的条目。
static func execute(plan_result: Dictionary, remove: Callable) -> Dictionary:
	var files: Array = plan_result.get("files", [])
	if not remove.is_valid():
		return {"ok": false, "code": "REMOVE_UNAVAILABLE", "removed_count": 0, "freed_bytes": 0,
				"skipped": files.duplicate(true), "skipped_count": files.size()}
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
			freed += int(entry.bytes)
		else:
			entry.reason = error_string(result)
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
static func scan(audio_directory: String, image_directory: String, history_directory: String) -> Dictionary:
	var entries: Array[Dictionary] = []
	var messages := -1
	var database_count := 0
	var database_bytes := 0
	entries.append_array(_scan_audio(audio_directory))
	entries.append_array(_scan_images(image_directory))
	for db_path in _find_files(history_directory, "history.db"):
		var db_entry := _database_entry(db_path)
		if db_entry.is_empty():
			continue
		entries.append(db_entry)
		database_count += 1
		database_bytes += int(db_entry.bytes)
		var count := _count_messages(db_path)
		if count >= 0:
			messages = (0 if messages < 0 else messages) + count
	var stats := {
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
		stats.total_bytes += int(entry.bytes)
		match str(entry.category):
			CATEGORY_IMAGES:
				stats.images_bytes += int(entry.bytes)
			CATEGORY_USER_AUDIO:
				stats.user_audio_bytes += int(entry.bytes)
			CATEGORY_ASSISTANT_TTS:
				stats.assistant_tts_bytes += int(entry.bytes)
	return stats


## 旧调用点保留：按修改时间从旧到新删除，直到字节回到上限。
## 只处理调用方筛选出的文件，不解析文件内容。
static func prune(directory: String, include: Callable, remove: Callable, max_bytes: int) -> void:
	if directory.is_empty() or not DirAccess.dir_exists_absolute(directory):
		return
	var items: Array[Dictionary] = []
	var total := 0
	for name in DirAccess.get_files_at(directory):
		if not include.call(name):
			continue
		var path := directory.path_join(name)
		var size := _file_size(path)
		total += size
		items.append({"path": path, "size": size, "saved": _manifest_last_used(path)})
	if total <= max_bytes:
		return
	items.sort_custom(func(a, b): return int(a.saved) < int(b.saved))
	for item in items:
		if total <= max_bytes:
			break
		if int(remove.call(item)) == OK:
			total -= int(item.size)


static func _scan_audio(directory: String) -> Array[Dictionary]:
	var entries: Array[Dictionary] = []
	if directory.is_empty() or not DirAccess.dir_exists_absolute(directory):
		return entries
	for name in DirAccess.get_files_at(directory):
		if not name.ends_with(".audio"):
			continue
		var path := directory.path_join(name)
		var manifest_path := path.get_basename() + ".json"
		var metadata := _read_manifest(manifest_path)
		var purpose := _audio_purpose(metadata)
		var size := _file_size(path)
		entries.append({
			"path": path,
			"manifest_path": manifest_path,
			"bytes": size,
			"category": purpose,
			"protected": purpose == CATEGORY_ASSISTANT_TTS,
			"pinned": bool(metadata.get("pinned", false)),
			"last_used": _entry_last_used(metadata, path),
			"id": str(metadata.get("id", name.trim_suffix(".audio"))),
		})
	return entries


static func _scan_images(directory: String) -> Array[Dictionary]:
	var entries: Array[Dictionary] = []
	for path in _find_files(directory, ".image"):
		entries.append({
			"path": path,
			"bytes": _file_size(path),
			"category": CATEGORY_IMAGES,
			"protected": false,
			"pinned": FileAccess.file_exists(path.get_basename() + ".pin"),
			"last_used": _modified_time(path),
		})
	return entries


static func _database_entry(path: String) -> Dictionary:
	var total := _file_size(path)
	var last_used := _modified_time(path)
	for suffix in ["-wal", "-shm"]:
		var sidecar: String = path + str(suffix)
		if FileAccess.file_exists(sidecar):
			total += _file_size(sidecar)
			last_used = maxi(last_used, _modified_time(sidecar))
	return {
		"path": path,
		"bytes": total,
		"category": CATEGORY_DATABASE,
		"protected": true,
		"pinned": false,
		"last_used": last_used,
	}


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
	if file == null or file.get_length() < 16:
		if file != null:
			file.close()
		return false
	var header := file.get_buffer(16)
	file.close()
	return header.slice(0, 15).get_string_from_ascii() == "SQLite format 3" and header[15] == 0


static func _eligible(entry: Dictionary, mode: Dictionary, cutoff: int) -> bool:
	var kind := str(mode.get("kind", MODE_MONTHS))
	var category := str(entry.category)
	if kind == MODE_MONTHS:
		if not category in [CATEGORY_USER_AUDIO, CATEGORY_IMAGES]:
			return false
		var saved := int(entry.last_used)
		return saved > 0 and saved < cutoff
	if kind == MODE_ALL_MEDIA:
		return category in MEDIA_CATEGORIES
	if kind == MODE_ALL_CACHE:
		return category in CACHE_CATEGORIES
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
	}


static func _lru_key(entry: Dictionary) -> int:
	var value := int(entry.get("last_used", 0))
	return value if value > 0 else 1 << 62


static func _audio_purpose(metadata: Dictionary) -> String:
	var purpose := str(metadata.get("purpose", CATEGORY_ASSISTANT_TTS))
	if purpose == CATEGORY_USER_AUDIO:
		return CATEGORY_USER_AUDIO
	return CATEGORY_ASSISTANT_TTS


static func _entry_last_used(metadata: Dictionary, path: String) -> int:
	for key in ["last_used", "last_used_unix", "saved_at_unix"]:
		var value: Variant = metadata.get(key)
		if (value is int or value is float) and is_finite(float(value)) and float(value) > 0.0:
			return int(value)
	return _modified_time(path)


static func _manifest_last_used(path: String) -> int:
	var metadata := _read_manifest(path.get_basename() + ".json")
	return _entry_last_used(metadata, path)


static func _read_manifest(path: String) -> Dictionary:
	if not FileAccess.file_exists(path):
		return {}
	var file := FileAccess.open(path, FileAccess.READ)
	if file == null or file.get_length() > 8192:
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


static func _file_size(path: String) -> int:
	var file := FileAccess.open(path, FileAccess.READ)
	if file == null:
		return 0
	var size := file.get_length()
	file.close()
	return size


static func _days_in_month(year: int, month: int) -> int:
	match month:
		2:
			var leap := year % 4 == 0 and (year % 100 != 0 or year % 400 == 0)
			return 29 if leap else 28
		4, 6, 9, 11:
			return 30
		_:
			return 31
