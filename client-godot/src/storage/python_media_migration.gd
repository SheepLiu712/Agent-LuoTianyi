extends "res://src/storage/python_media_migration_port.gd"
## Python 媒体导入：用户选定 exe / 目录后，只读扫描并把 UUID 对齐的
## 语音与历史图片复制进当前账号缓存。文本历史仍由服务端提供。

const AccountScope = preload("res://src/domain/account_scope.gd")
const CachePolicy = preload("res://src/storage/cache_policy.gd")
const Locator = preload("res://src/storage/python_client_locator.gd")
const AudioImport = preload("res://src/storage/python_audio_importer.gd")
const ImageImport = preload("res://src/storage/python_image_importer.gd")
const MediaImportStatus = preload("res://src/storage/media_import_status.gd")
const Schema = preload("res://src/logging/log_schema.gd")
const LogEvents = preload("res://src/logging/log_events.gd")
const ServerAddress = preload("res://src/domain/server_address.gd")

const REPORT_MS := 150
const JOB_KIND_AUDIO := "audio"
const JOB_KIND_IMAGE := "image"
const LOG_SCOPE_FILE := "file"
const LOG_CATEGORY_STORAGE := "storage"
const LOG_LEVEL_INFO := "INFO"
const LOG_LEVEL_WARN := "WARN"

var _audio_directory := Callable()
var _images_directory := Callable()
var _scope := Callable()
var _logger: RefCounted

var _target_path := ""
var _scan_result: Dictionary = {}
var _audio_entries: Dictionary = {}
var _image_entries: Dictionary = {}
var _source_hash := ""
var _scan_scope := ""
var _skipped_images := 0
var _skipped_audio := 0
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
	_scan_result = Locator.inspect_target(_target_path, _current_session())
	if bool(_scan_result.get("ok", false)):
		_apply_scan(_scan_result)
	else:
		_reset_scan_state()
		_mark_no_import_state(_scan_result)
		_log_scan("failure")
	return _scan_result


func scan() -> Dictionary:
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
	return _target_path


func request_import() -> void:
	if is_busy():
		return
	if not bool(_scan_result.get("ok", false)):
		_finish(RunMode.UNAVAILABLE, str(_scan_result.get("code", "TARGET_MISSING")))
		return
	var session := _current_session()
	if _mismatch or _scan_scope.is_empty() or _scan_scope != AccountScope.cache_key(session):
		_finish(RunMode.UNAVAILABLE, "ACCOUNT_MISMATCH")
		return
	if _cache_audio().is_empty() and _cache_images().is_empty():
		_finish(RunMode.UNAVAILABLE, "STORAGE_UNAVAILABLE")
		return
	# 确认前可能清理了历史或替换了归档，不能沿用选择目录时的校验结果。
	_filter_verified(_scan_result, session)
	_reset_run(RunMode.BULK)
	_skipped = _skipped_audio + _skipped_images
	_audio_done = _skipped_audio
	_image_done = _skipped_images
	_done = _skipped
	_total = _done
	_queue_audio()
	_queue_images()
	_audio_total += _skipped_audio
	_image_total += _skipped_images
	if _total == _done:
		_finish(RunMode.DONE, "SOURCE_EMPTY" if _total == 0 else "")
		return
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
	return _mode == RunMode.BULK and _done < _total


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
	_reset_scan_state()
	_scan_result = {}
	_target_path = ""
	_reset_run(RunMode.IDLE)
	if was_running:
		_report()


func _reset_scan_state() -> void:
	_audio_entries.clear()
	_image_entries.clear()
	_source_hash = ""
	_scan_scope = ""
	_mismatch = false


func _apply_scan(result: Dictionary) -> void:
	_source_hash = str(result.get("root", "")).to_lower().sha256_text()
	var session := _current_session()
	_scan_scope = AccountScope.cache_key(session)
	_filter_verified(result, session)
	_mismatch = _accounts_differ(result.get("account", {}))
	result.merge(_import_state(result), true)


# 旧索引和文件名只提供候选项。正式历史只查本机已同步的消息，待发和未下载的历史不能证明归属。
func _filter_verified(result: Dictionary, session: Dictionary) -> void:
	var audio: Dictionary = result.audio_index
	var images: Dictionary = result.image_index
	var candidates := audio.duplicate()
	candidates.merge(images)
	var epoch := str(session.get("history_epoch", ""))
	var matches := _verified_messages(session, epoch, candidates.keys())
	_audio_entries.clear()
	_image_entries.clear()
	for id: String in matches:
		if audio.has(id) and matches[id].role == "agent":
			_audio_entries[id] = audio[id]
		if images.has(id) and matches[id].image and result.get("history_epoch", epoch) == epoch:
			_image_entries[id] = images[id]
	_skipped_images = images.size() - _image_entries.size()
	_skipped_audio = audio.size() - _audio_entries.size()
	result["unverified_count"] = _skipped_images + _skipped_audio


func _verified_messages(session: Dictionary, epoch: String, ids: Array) -> Dictionary:
	var root := str(session.get("history_root", ""))
	if root.is_empty() or _scan_scope.is_empty() or epoch.is_empty() or ids.is_empty():
		return {}
	var path := root.path_join(_scan_scope).path_join("history.db")
	if not FileAccess.file_exists(path):
		return {}
	var identity := [
		_scan_scope, session.user_id, session.get("character_id", AccountScope.Character.DEFAULT_ID), epoch,
	]
	var result := CachePolicy.query_read_only(path, _query_messages.bind(identity, ids))
	if not result.ok:
		push_error("无法核实旧媒体所属历史：" + str(result.code))
		return {}
	return result.data


static func _query_messages(db: CachePolicy.Access, identity: Array, ids: Array) -> Dictionary:
	const QUERY := """
SELECT m.id, m.role, (m.kind='image' AND mm.purpose IS NOT NULL) AS image
FROM messages m JOIN sync_state s USING (user_id,character_id,history_epoch)
LEFT JOIN message_media mm ON mm.message_id=m.id AND mm.purpose='image'
WHERE s.scope_key=? AND s.user_id=? AND s.character_id=? AND s.history_epoch=? AND m.id IN (%s)
"""
	# 分批绑定，约束每次查询的参数数量。
	var matches := {}
	for start in range(0, ids.size(), 400):
		var batch := ids.slice(start, start + 400)
		var result := db.query(QUERY % ("?,".repeat(batch.size() - 1) + "?"), identity + batch)
		if not result.ok:
			return result
		for row: Dictionary in result.data.rows:
			matches[row.id] = row
	return CachePolicy.Access.make_success(matches)


func _import_state(result: Dictionary) -> Dictionary:
	var cache := _cache_audio()
	var has_previous := _has_previous_import(cache)
	var scoped_out := _mismatch
	var pending_audio := 0 if scoped_out else _pending_audio_count()
	var pending_images := 0 if scoped_out else _pending_image_count()
	var total := int(result.get("audio_count", 0)) + int(result.get("image_count", 0))
	return {
		"has_previous_import": has_previous,
		"pending_audio_count": pending_audio,
		"pending_image_count": pending_images,
		"already_imported": (
			has_previous and pending_audio + pending_images == 0 and total > 0 and result.unverified_count == 0
		),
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
		_enqueue(JOB_KIND_AUDIO, str(id), str(entries[id]), cache)


func _queue_images() -> void:
	var cache := _cache_images()
	if cache.is_empty() or _image_entries.is_empty():
		return
	var entries := _image_entries
	_image_total = entries.size()
	for id in entries:
		_enqueue(JOB_KIND_IMAGE, str(id), str(entries[id]), cache)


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


func _cache_audio() -> String:
	return str(_audio_directory.call()) if _audio_directory.is_valid() else ""


func _cache_images() -> String:
	return str(_images_directory.call()) if _images_directory.is_valid() else ""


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
