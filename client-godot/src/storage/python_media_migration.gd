extends "res://src/storage/python_media_migration_port.gd"
## Python 媒体导入：用户选定 exe / 目录后，只读扫描并把 UUID 对齐的
## 语音与历史图片复制进当前账号缓存。文本历史仍由服务端提供。

const Locator = preload("res://src/storage/python_client_locator.gd")
const AudioImport = preload("res://src/storage/python_audio_importer.gd")
const ImageImport = preload("res://src/storage/python_image_importer.gd")
const MediaImportStatus = preload("res://src/storage/media_import_status.gd")
const Schema = preload("res://src/logging/log_schema.gd")
const LogEvents = preload("res://src/logging/log_events.gd")
const ServerAddress = preload("res://src/domain/server_address.gd")

const SETTINGS_SECTION := "migration"
const SETTINGS_KEY := "python_client_path"
const REPORT_MS := 150
const JOB_KIND_AUDIO := "audio"
const JOB_KIND_IMAGE := "image"
const LOG_SCOPE_FILE := "file"
const LOG_CATEGORY_STORAGE := "storage"
const LOG_CATEGORY_BUSINESS := "business"
const LOG_LEVEL_INFO := "INFO"
const LOG_LEVEL_WARN := "WARN"

var _audio_directory := Callable()
var _images_directory := Callable()
var _scope := Callable()
var _settings: Resource
var _logger: RefCounted

var _target_path := ""
var _loaded := false
var _dirs_checked := false
var _scan_result: Dictionary = {}
var _audio_dir := ""
var _images_dir := ""
var _audio_entries: Dictionary = {}
var _image_entries: Dictionary = {}
var _source_hash := ""
var _mismatch := false

var _jobs: Array[Dictionary] = []
var _results: Array[Dictionary] = []
var _mutex := Mutex.new()
var _semaphore := Semaphore.new()
var _thread: Thread
## 工作线程已启动并挂在信号量上；批量结束后仍为 true，`is_busy()` 只看队列进度。
var _worker_alive := false

var _mode := RunMode.IDLE
var _code := ""
var _total := 0
var _done := 0
var _imported := 0
var _skipped := 0
var _failed := 0
var _audio_total := 0
var _audio_done := 0
var _image_total := 0
var _image_done := 0
var _seen: Dictionary = {}
var _last_report := 0
var _last_done := 0


func _process(_delta: float) -> void:
	if not _worker_alive:
		return
	_drain()
	if _mode == RunMode.BULK and _total > 0 and _done >= _total and _jobs.is_empty():
		_complete_bulk()
	_report_if_moved()


func _exit_tree() -> void:
	stop()


func set_settings(store: Resource) -> void:
	_settings = store


func set_scope_provider(provider: Callable) -> void:
	_scope = provider


## 目录来自装配层：音频缓存与图片缓存都按账号作用域分桶。
func bind(audio_directory: Callable, images_directory: Callable) -> void:
	_audio_directory = audio_directory
	_images_directory = images_directory


func set_logger(logger: RefCounted) -> void:
	_logger = logger


func set_target(path: String) -> Dictionary:
	_target_path = path.strip_edges()
	_loaded = true
	_scan_result = Locator.inspect_target(_target_path, _current_session())
	if bool(_scan_result.get("ok", false)):
		_apply_scan(_scan_result)
		_save_path(_target_path)
	else:
		_reset_scan_state()
		_mark_no_import_state(_scan_result)
		_log_scan("failure")
	return _scan_result


func scan() -> Dictionary:
	_ensure_loaded()
	if _target_path.is_empty():
		_scan_result = _empty_import_scan()
		return _scan_result
	_scan_result = Locator.inspect_target(_target_path, _current_session())
	if bool(_scan_result.get("ok", false)):
		_apply_scan(_scan_result)
	else:
		_reset_scan_state()
		_mark_no_import_state(_scan_result)
	_log_scan("success" if bool(_scan_result.get("ok", false)) else "failure")
	return _scan_result


func get_target_path() -> String:
	_ensure_loaded()
	return _target_path


func get_images_directory() -> String:
	_ensure_dirs()
	return (
		_images_dir
		if not _images_dir.is_empty() and DirAccess.dir_exists_absolute(_images_dir)
		else ""
	)


func request_import() -> void:
	if is_busy():
		return
	_ensure_dirs()
	if not bool(_scan_result.get("ok", false)):
		_finish(RunMode.UNAVAILABLE, str(_scan_result.get("code", "TARGET_MISSING")))
		return
	if (
		bool(_scan_result.get("cache", false))
		and bool(_scan_result.get("cache_scope_mismatch", false))
	):
		_finish(RunMode.UNAVAILABLE, "ACCOUNT_MISMATCH")
		return
	if _cache_audio().is_empty() and _cache_images().is_empty():
		_finish(RunMode.UNAVAILABLE, "STORAGE_UNAVAILABLE")
		return
	_reset_run(RunMode.BULK)
	_seen.clear()
	_queue_audio()
	_queue_images()
	if _total == 0:
		_finish(RunMode.DONE, "SOURCE_EMPTY")
		return
	_start_worker()
	_report()


## 只处理刚进入视野的语音 id；图片在 history_image_cache 中按需兜底。
func request_ids(ids: Array[String]) -> void:
	if ids.is_empty() or is_busy():
		return
	_ensure_dirs()
	if not bool(_scan_result.get("ok", false)) or _audio_dir.is_empty():
		return
	if not _allows_incremental(_cache_audio()):
		return
	var queued := _queue_requested(ids)
	if queued == 0:
		return
	_audio_total += queued
	_mode = RunMode.INCREMENTAL
	_start_worker()
	_report()


func get_state() -> Dictionary:
	return {
		"mode": mode_text(_mode),
		"busy": is_busy(),
		"total": _total,
		"done": _done,
		"imported": _imported,
		"skipped": _skipped,
		"failed": _failed,
		"code": _code,
		"audio_total": _audio_total,
		"audio_done": _audio_done,
		"image_total": _image_total,
		"image_done": _image_done,
		"target": _target_path,
		"mismatch": _mismatch,
		"scan": _scan_result.duplicate(true),
	}


func is_busy() -> bool:
	return _mode in [RunMode.BULK, RunMode.INCREMENTAL] and _done < _total


func stop() -> void:
	var was_running := _worker_alive
	if was_running:
		_mutex.lock()
		_jobs.clear()
		_mutex.unlock()
		_semaphore.post()
		if _thread != null:
			_thread.wait_to_finish()
			_thread = null
		_worker_alive = false
		_mutex.lock()
		_jobs.clear()
		_results.clear()
		_mutex.unlock()
	_seen.clear()
	_reset_run(RunMode.IDLE)
	if was_running:
		_report()


func _ensure_loaded() -> void:
	if _loaded:
		return
	_loaded = true
	if _settings != null:
		var stored: Variant = _settings.get_value(SETTINGS_SECTION, SETTINGS_KEY, "")
		if stored is String:
			_target_path = str(stored).strip_edges()


func _ensure_dirs() -> void:
	_ensure_loaded()
	if _dirs_checked:
		return
	_dirs_checked = true
	if _target_path.is_empty():
		return
	var result := Locator.inspect_target(_target_path, _current_session())
	_scan_result = result
	if bool(result.get("ok", false)):
		_apply_scan(result)
	else:
		_reset_scan_state()
		_mark_no_import_state(_scan_result)


func _reset_scan_state() -> void:
	_audio_dir = ""
	_images_dir = ""
	_audio_entries.clear()
	_image_entries.clear()
	_source_hash = ""
	_mismatch = false
	_seen.clear()


func _apply_scan(result: Dictionary) -> void:
	var next_hash := str(result.get("root", "")).to_lower().sha256_text()
	if next_hash != _source_hash:
		_seen.clear()
	_audio_dir = str(result.get("audio_dir", ""))
	_images_dir = str(result.get("images_dir", ""))
	var audio_entries: Variant = result.get("audio_index")
	var image_entries: Variant = result.get("image_index")
	if audio_entries is Dictionary:
		_audio_entries = audio_entries.duplicate()
	else:
		_audio_entries = Locator.build_audio_index(_audio_dir)
	if image_entries is Dictionary:
		_image_entries = image_entries.duplicate()
	else:
		_image_entries = Locator.build_image_index(_images_dir)
	_source_hash = next_hash
	_mismatch = (
		bool(result.get("cache_scope_mismatch", false))
		or _accounts_differ(result.get("account", {}))
	)
	result.merge(_import_state(result), true)


func _import_state(result: Dictionary) -> Dictionary:
	var cache := _cache_audio()
	var has_previous := _has_previous_import(cache)
	var scoped_out := bool(result.get("cache_scope_mismatch", false))
	var pending_audio := 0 if scoped_out else _pending_audio_count()
	var pending_images := 0 if scoped_out else _pending_image_count()
	var total := int(result.get("audio_count", 0)) + int(result.get("image_count", 0))
	return {
		"has_previous_import": has_previous,
		"pending_audio_count": pending_audio,
		"pending_image_count": pending_images,
		"already_imported": has_previous and pending_audio + pending_images == 0 and total > 0,
	}


func _has_previous_import(cache: String) -> bool:
	if cache.is_empty() or _source_hash.is_empty():
		return false
	var marker := AudioImport.read_marker(cache)
	return not marker.is_empty() and str(marker.get("source_hash", "")) == _source_hash


func _pending_audio_count() -> int:
	var cache := _cache_audio()
	var pending := 0
	for id in _audio_entries:
		if str(_audio_entries[id]).get_extension().to_lower() != "wav":
			continue
		if not AudioImport.has_entry(cache, str(id)):
			pending += 1
	return pending


func _pending_image_count() -> int:
	var cache := _cache_images()
	var pending := 0
	for id in _image_entries:
		if not ImageImport.has_entry(cache, str(id)):
			pending += 1
	return pending


func _mark_no_import_state(result: Dictionary) -> void:
	result["has_previous_import"] = false
	result["pending_audio_count"] = 0
	result["pending_image_count"] = 0
	result["already_imported"] = false


func _empty_import_scan() -> Dictionary:
	return {
		"ok": false,
		"code": "TARGET_MISSING",
		"has_previous_import": false,
		"pending_audio_count": 0,
		"pending_image_count": 0,
		"already_imported": false,
	}


func _current_session() -> Dictionary:
	if not _scope.is_valid():
		return {}
	var value: Variant = _scope.call()
	return value if value is Dictionary else {}


func _accounts_differ(account: Variant) -> bool:
	if not account is Dictionary or not bool(account.get("available", false)):
		return false
	if not _scope.is_valid():
		return false
	var current: Variant = _scope.call()
	if not current is Dictionary:
		return false
	var python_user := str(account.get("username", ""))
	var python_server := ServerAddress.normalize(str(account.get("server_url", "")))
	var current_user := str(current.get("username", ""))
	var current_server := ServerAddress.normalize(str(current.get("server", "")))
	if not python_user.is_empty() and python_user != current_user:
		return true
	return not python_server.is_empty() and python_server != current_server


func _queue_audio() -> void:
	var cache := _cache_audio()
	if cache.is_empty() or _audio_entries.is_empty():
		return
	var entries: Dictionary = {}
	for id in _audio_entries:
		if str(_audio_entries[id]).get_extension().to_lower() == "wav":
			entries[id] = _audio_entries[id]
	_audio_total = entries.size()
	for id in entries:
		_seen["audio:" + str(id)] = true
		_enqueue(JOB_KIND_AUDIO, str(id), str(entries[id]), cache)


func _queue_images() -> void:
	var cache := _cache_images()
	if cache.is_empty() or _image_entries.is_empty():
		return
	var entries := _image_entries
	_image_total = entries.size()
	for id in entries:
		_seen["image:" + str(id)] = true
		_enqueue(JOB_KIND_IMAGE, str(id), str(entries[id]), cache)


func _queue_requested(ids: Array[String]) -> int:
	var cache := _cache_audio()
	var queued := 0
	for value in ids:
		var id := str(value)
		if id.is_empty() or _seen.has("audio:" + id) or not Locator.is_uuid(id):
			continue
		var source := str(_audio_entries.get(id, ""))
		if source.is_empty():
			source = Locator.find_audio(_audio_dir, id)
		if source.is_empty() or source.get_extension().to_lower() != "wav":
			continue
		_seen["audio:" + id] = true
		_enqueue(JOB_KIND_AUDIO, id, source, cache)
		queued += 1
	return queued


func _start_worker() -> void:
	if _worker_alive:
		return
	_thread = Thread.new()
	if _thread.start(_run) != OK:
		_thread = null
		_mutex.lock()
		_jobs.clear()
		_mutex.unlock()
		_finish(RunMode.UNAVAILABLE, "STORAGE_UNAVAILABLE")
		return
	_worker_alive = true


func _enqueue(kind: String, id: String, source: String, cache: String) -> void:
	if cache.is_empty():
		return
	_mutex.lock()
	_jobs.append({"kind": kind, "id": id, "source": source, "cache": cache})
	_mutex.unlock()
	_semaphore.post()
	_total += 1


func _run() -> void:
	while true:
		_semaphore.wait()
		var job: Variant = _take()
		if job == null or str(job.get("id", "")).is_empty():
			break
		var started := Time.get_ticks_usec()
		var result := _import(job)
		result["kind"] = str(job.get("kind", JOB_KIND_AUDIO))
		result["id"] = str(job.get("id", ""))
		result["duration_ms"] = int((Time.get_ticks_usec() - started) / 1000)
		_mutex.lock()
		_results.append(result)
		_mutex.unlock()


func _import(job: Dictionary) -> Dictionary:
	var kind := str(job.get("kind", JOB_KIND_AUDIO))
	var cache := str(job.get("cache", ""))
	var id := str(job.get("id", ""))
	var source := str(job.get("source", ""))
	if kind == JOB_KIND_IMAGE:
		return ImageImport.import_file(cache, id, source)
	return AudioImport.import_file(cache, id, source)


func _take() -> Variant:
	_mutex.lock()
	var job: Variant = null if _jobs.is_empty() else _jobs.pop_front()
	_mutex.unlock()
	return job


func _drain() -> void:
	_mutex.lock()
	var entries := _results.duplicate()
	_results.clear()
	_mutex.unlock()
	if entries.is_empty():
		return
	var audio_ids: Array[String] = []
	var image_ids: Array[String] = []
	for entry: Dictionary in entries:
		_done += 1
		_count(entry)
		_log_import(entry)
		if MediaImportStatus.is_imported(str(entry.get("status", MediaImportStatus.FAILED))):
			var id := str(entry.get("id", ""))
			if str(entry.get("kind", JOB_KIND_AUDIO)) == JOB_KIND_IMAGE:
				image_ids.append(id)
			else:
				audio_ids.append(id)
	_emit_landed(JOB_KIND_AUDIO, audio_ids)
	_emit_landed(JOB_KIND_IMAGE, image_ids)


func _count(entry: Dictionary) -> void:
	var kind := str(entry.get("kind", JOB_KIND_AUDIO))
	if kind == JOB_KIND_IMAGE:
		_image_done += 1
	else:
		_audio_done += 1
	var status := str(entry.get("status", MediaImportStatus.FAILED))
	if MediaImportStatus.is_imported(status):
		_imported += 1
	elif status == MediaImportStatus.SKIPPED:
		_skipped += 1
	else:
		_failed += 1


func _emit_landed(kind: String, ids: Array[String]) -> void:
	if not ids.is_empty():
		items_imported.emit(kind, ids)


func _log_import(entry: Dictionary) -> void:
	if _logger == null:
		return
	var status := str(entry.get("status", MediaImportStatus.FAILED))
	var success := MediaImportStatus.is_success(status)
	var kind := str(entry.get("kind", JOB_KIND_AUDIO))
	var code := str(entry.get("code", MediaImportStatus.CODE_SOURCE_UNREADABLE))
	LogEvents.record_file_transaction(
		_logger, "cache", "python_media_import", Schema.new_transaction_id(),
		success, Time.get_ticks_usec() - int(entry.get("duration_ms", 0)) * 1000,
		"OK" if success else code,
		{"detail": kind + ":" + code},
	)


func _complete_bulk() -> void:
	_mode = RunMode.DONE
	_code = "" if _failed == 0 else "PARTIAL"
	var cache := _cache_audio()
	if _failed == 0 and not cache.is_empty():
		AudioImport.write_marker(cache, _source_hash)
	_report()


func _reset_run(mode: int) -> void:
	_mode = mode
	_code = ""
	_total = 0
	_done = 0
	_imported = 0
	_skipped = 0
	_failed = 0
	_audio_total = 0
	_audio_done = 0
	_image_total = 0
	_image_done = 0
	_last_done = 0


func _finish(mode: int, code: String) -> void:
	if mode == RunMode.UNAVAILABLE:
		_reset_run(mode)
	_mode = mode
	_code = code
	_report()


## 全量导入成功后仍允许后续按需补入新语音：marker 只表示「曾经完成过」，
## 不能当成「以后永远不再导入」的闸门。
func _allows_incremental(cache: String) -> bool:
	return not cache.is_empty() and _mode != RunMode.BULK


func _cache_audio() -> String:
	return str(_audio_directory.call()) if _audio_directory.is_valid() else ""


func _cache_images() -> String:
	return str(_images_directory.call()) if _images_directory.is_valid() else ""


func _save_path(path: String) -> void:
	if _settings == null:
		return
	_settings.set_value(SETTINGS_SECTION, SETTINGS_KEY, path)
	if _settings.save_settings() != OK:
		_log_warning("SETTINGS_SAVE_FAILED")


func _log_scan(outcome: String) -> void:
	if _logger == null:
		return
	var counts := {
		"audio": int(_scan_result.get("audio_count", 0)),
		"images": int(_scan_result.get("image_count", 0)),
		"unmatched": int(_scan_result.get("unmatched_count", 0)),
	}
	var success := outcome == "success"
	var event := "storage_media_scan" if success else "storage_media_scan_failed"
	var fields := {
		"scope": LOG_SCOPE_FILE,
		"operation": "media_scan",
		"detail": str(_scan_result.get("code", "")),
		"phase": Schema.PHASE_COMPLETE if success else Schema.PHASE_FAILED,
		"outcome": outcome,
		"duration_ms": 0,
		"code": "OK" if success else "UNAVAILABLE",
		"data": counts,
		"module": "cache",
		"level": LOG_LEVEL_INFO if success else LOG_LEVEL_WARN,
	}
	_logger.record_as(LOG_CATEGORY_STORAGE, event, fields)


func _log_warning(code: String) -> void:
	if _logger == null:
		return
	_logger.record_as(LOG_CATEGORY_BUSINESS, "settings_save_failed", {
		"code": code,
		"detail": "Python 客户端路径保存失败",
		"phase": Schema.PHASE_FAILED,
		"level": LOG_LEVEL_WARN,
	})


func _report() -> void:
	_last_report = Time.get_ticks_msec()
	_last_done = _done
	progress_changed.emit(get_state())


func _report_if_moved() -> void:
	if _done == _last_done:
		return
	if _done < _total and Time.get_ticks_msec() - _last_report < REPORT_MS:
		return
	_report()
