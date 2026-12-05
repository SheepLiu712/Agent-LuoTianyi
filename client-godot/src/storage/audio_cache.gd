extends RefCounted
## 单账号语音缓存：`.part` 流式写入、`.audio` 原子提交、manifest 与配额淘汰。
## 每个条目由 `<sha256(id)>.audio` + `<sha256(id)>.json` 成对组成；
## 用户语音参与容量淘汰，角色语音缓存与 pinned 条目一律保留。

const AccountScope = preload("res://src/domain/account_scope.gd")
const JsonNumber = preload("res://src/domain/json_number.gd")
const ServerAddress = preload("res://src/domain/server_address.gd")
const LogSchema = preload("res://src/logging/log_schema.gd")
const LogEvents = preload("res://src/logging/log_events.gd")
const CachePolicy = preload("res://src/storage/cache_policy.gd")
const ClientLog = preload("res://src/logging/client_log.gd")
const GodotReadStream = preload("res://src/storage/godot_read_stream.gd")

## 单条与单账号配额：长会话/多账号使用不能无限占用磁盘。
const MAX_ITEM_BYTES := 16 * 1024 * 1024
const MAX_SCOPE_BYTES := 256 * 1024 * 1024
const MAX_PENDING_ITEMS := 16
const MAX_APPEND_BYTES := 8 * 1024 * 1024
const MAX_MANIFEST_BYTES := 8192
const MANIFEST_VERSION := 1
const WAVEFORM_POINTS := 24
const MIN_SAMPLE_RATE := 8000
const MAX_SAMPLE_RATE := 192000
const MIN_WAV_HEADER_BYTES := 44
const MAX_AUDIO_SECONDS := 1800
const SECONDS_PER_DAY := 86400.0
const AUDIO_PURPOSES: Array[String] = [
	CachePolicy.CATEGORY_USER_AUDIO, CachePolicy.CATEGORY_ASSISTANT_TTS,
]

var _root: String
var _max_scope_bytes := MAX_SCOPE_BYTES
var _directory := ""
var _logger: ClientLog
var _pending: Dictionary = {}
var _owned := RegEx.new()
var _now_seconds: Callable


func _init(root: String, logger: ClientLog, now_seconds: Callable = Callable()) -> void:
	_root = root.trim_suffix("/")
	_logger = logger
	_now_seconds = now_seconds
	_owned.compile("^[0-9a-f]{64}\\.(part|audio|json|json\\.tmp)$")


func set_scope(server: String, username: String) -> Error:
	abort_all()
	_directory = ""
	var address := ServerAddress.normalize(server)
	if address.is_empty() or username.is_empty():
		return ERR_INVALID_PARAMETER
	var target := _root.path_join(AccountScope.compute_key(server, username))
	var ancestor := target
	while not ancestor.is_empty():
		if FileAccess.file_exists(ancestor):
			return ERR_FILE_BAD_PATH
		var parent := ancestor.get_base_dir()
		if ancestor == parent:
			break
		ancestor = parent
	var result := DirAccess.make_dir_recursive_absolute(target)
	if result != OK:
		return result
	_directory = target
	result = _cleanup_incomplete_and_orphans()
	if result != OK:
		_directory = ""
	else:
		_prune_scope_bytes()
	return result


func get_directory() -> String:
	return _directory


func set_max_scope_bytes(limit_bytes: int) -> void:
	_max_scope_bytes = maxi(0, limit_bytes)
	_prune_scope_bytes()


func get_max_scope_bytes() -> int:
	return _max_scope_bytes


func get_root() -> String:
	return _root


func is_busy() -> bool:
	return not _pending.is_empty()


func set_root(new_root: String) -> void:
	var root := new_root.strip_edges().replace("\\", "/").trim_suffix("/")
	if root.is_empty() or root == _root:
		return
	var target := "" if _directory.is_empty() else root.path_join(_directory.get_file())
	if not target.is_empty() and DirAccess.make_dir_recursive_absolute(target) != OK:
		_error("", ERR_CANT_CREATE)
		return
	abort_all()
	_root = root
	_directory = target
	_prune_scope_bytes()


func read_cached_bytes(path: String) -> PackedByteArray:
	if path.is_empty() or not FileAccess.file_exists(path):
		return PackedByteArray()
	return FileAccess.get_file_as_bytes(path)


func begin(id: String) -> Error:
	if _directory.is_empty() or id.is_empty():
		return ERR_UNCONFIGURED
	if _pending.has(id) or not lookup(id).is_empty():
		return ERR_ALREADY_EXISTS
	if _pending.size() >= MAX_PENDING_ITEMS:
		return ERR_OUT_OF_MEMORY
	var file := FileAccess.open(_path(id, ".part"), FileAccess.WRITE)
	if file == null:
		return _error(id, FileAccess.get_open_error())
	_pending[id] = file
	return OK


func append(id: String, bytes: PackedByteArray) -> Error:
	if not _pending.has(id):
		return ERR_DOES_NOT_EXIST
	var file: FileAccess = _pending[id]
	if (
		bytes.size() > MAX_APPEND_BYTES
		or file.get_position() + bytes.size() > MAX_ITEM_BYTES
	):
		abort(id)
		return _error(id, ERR_OUT_OF_MEMORY)
	file.store_buffer(bytes)
	var result := file.get_error()
	if result != OK:
		abort(id)
		return _error(id, result)
	return OK


func commit(
	id: String,
	status: Dictionary,
	waveform: PackedFloat32Array,
	purpose: String = CachePolicy.CATEGORY_ASSISTANT_TTS,
	extra: Dictionary = {}
) -> Error:
	var started := Time.get_ticks_usec()
	var transaction_id := LogSchema.new_transaction_id()
	if not _pending.has(id):
		return ERR_DOES_NOT_EXIST
	var file: FileAccess = _pending[id]
	var metadata := {
		"version": MANIFEST_VERSION,
		"sample_rate": int(status.get("sample_rate", 0)),
		"channels": int(status.get("channels", 0)),
		"bits": int(status.get("bits", 0)),
		"frames": int(status.get("decoded_frames", 0)),
		"bytes": file.get_position(),
		"waveform": Array(waveform),
	}
	metadata["saved_at_unix"] = _now()
	metadata["purpose"] = (
		purpose
		if purpose in AUDIO_PURPOSES
		else CachePolicy.CATEGORY_ASSISTANT_TTS
	)
	# 媒体类型与历史代次由调用方写入，不参与缓存有效性判断。
	for key in ["mime_type", "history_epoch"]:
		if extra.get(key) is String and not str(extra.get(key)).is_empty():
			metadata[key] = str(extra.get(key))
	if not _valid_completion(status, metadata):
		abort(id)
		return _error(id, ERR_INVALID_DATA)
	file.flush()
	var result := file.get_error()
	file.close()
	_pending.erase(id)
	if result == OK:
		result = DirAccess.rename_absolute(_path(id, ".part"), _path(id, ".audio"))
	if result == OK:
		result = _write_manifest(id, metadata)
	if result == OK:
		result = DirAccess.rename_absolute(_path(id, ".json.tmp"), _path(id, ".json"))
	if result != OK:
		for extension in [".part", ".audio", ".json.tmp"]:
			if FileAccess.file_exists(_path(id, extension)):
				DirAccess.remove_absolute(_path(id, extension))
		_log_transaction(transaction_id, id, metadata, false, started)
		return _error(id, result)
	LogEvents.record_file_transaction(
		_logger, "cache", "cache_commit", transaction_id, true, started, "OK",
		{
			"reply_id": id,
			"bytes": int(metadata.get("bytes", 0)),
			"frames": int(metadata.get("frames", 0)),
		},
	)
	_prune_scope_bytes()
	return OK


func lookup(id: String) -> Dictionary:
	if _directory.is_empty() or id.is_empty():
		return {}
	var manifest_path := _path(id, ".json")
	if not FileAccess.file_exists(manifest_path):
		return {}
	var file := FileAccess.open(manifest_path, FileAccess.READ)
	if file == null:
		return {}
	if file.get_length() > MAX_MANIFEST_BYTES:
		file.close()
		return {}
	var parsed: Variant = JSON.parse_string(file.get_as_text())
	file.close()
	if not parsed is Dictionary:
		return {}
	var metadata: Dictionary = (parsed as Dictionary).duplicate()
	if not _valid(metadata):
		return {}
	var audio := FileAccess.open(_path(id, ".audio"), FileAccess.READ)
	if audio == null:
		return {}
	var audio_length := audio.get_length()
	audio.close()
	if audio_length != int(metadata.get("bytes", -1)):
		return {}
	metadata["path"] = _path(id, ".audio")
	metadata["saved_at_unix"] = _saved_at(metadata, str(metadata.get("path", "")))
	var rate := float(metadata.get("sample_rate", 1))
	metadata["duration"] = float(metadata.get("frames", 0)) / maxf(1.0, rate)
	metadata["waveform"] = PackedFloat32Array(metadata.get("waveform", []))
	return metadata


func abort(id: String) -> void:
	if _pending.has(id):
		_pending[id].close()
		_pending.erase(id)
		DirAccess.remove_absolute(_path(id, ".part"))


func abort_all() -> void:
	for id in _pending.keys():
		abort(id)


func clear(older_than_days: int = 0) -> Error:
	# 清理范围只包括用户语音；角色语音缓存由 manifest purpose 保护。
	return clear_user_audio(older_than_days)


## 语音清理只处理 user_audio；现有 TTS 缓存一律保留。
func clear_user_audio(older_than_days: int = 0) -> Error:
	if older_than_days < 0:
		return ERR_INVALID_PARAMETER
	if _directory.is_empty():
		return OK
	if older_than_days > 0:
		return _clear_older(older_than_days)
	var result := OK
	var removed_count := 0
	var pairs := _cache_pairs()
	for stem in pairs:
		var files: Dictionary = pairs[stem]
		if not files.has(".audio") or not _user_audio_files(files):
			continue
		if _is_active_stem(stem):
			continue
		if _is_pinned_stem(stem):
			continue
		var removed := _remove_cache_pair(
			_directory.path_join(files[".audio"]),
			_directory.path_join(files.get(".json", "")),
		)
		if removed != OK:
			result = removed
		else:
			removed_count += 1
	_log_clear(result, removed_count)
	return result


func open_stream(id: String) -> GodotReadStream:
	if lookup(id).is_empty():
		return null
	var file := FileAccess.open(_path(id, ".audio"), FileAccess.READ)
	return GodotReadStream.new(file) if file != null else null


## pin 复用 manifest 的既有 pinned 字段，不引入新 schema。
func set_pinned(id: String, pinned: bool) -> Error:
	if _directory.is_empty() or id.is_empty():
		return ERR_UNCONFIGURED
	var manifest_path := _path(id, ".json")
	if not FileAccess.file_exists(manifest_path):
		return ERR_DOES_NOT_EXIST
	var metadata := CachePolicy.read_manifest(manifest_path)
	if metadata.is_empty():
		return ERR_INVALID_DATA
	metadata["pinned"] = pinned
	var result := _write_manifest(id, metadata)
	if result != OK:
		DirAccess.remove_absolute(_path(id, ".json.tmp"))
		return result
	var temporary := _path(id, ".json.tmp")
	var backup := manifest_path + ".bak"
	if FileAccess.file_exists(backup):
		DirAccess.remove_absolute(backup)
	if DirAccess.rename_absolute(manifest_path, backup) != OK:
		DirAccess.remove_absolute(temporary)
		return ERR_FILE_CANT_WRITE
	if DirAccess.rename_absolute(temporary, manifest_path) != OK:
		DirAccess.rename_absolute(backup, manifest_path)
		DirAccess.remove_absolute(temporary)
		return ERR_FILE_CANT_WRITE
	DirAccess.remove_absolute(backup)
	return OK


## 单条删除只针对 user_audio；assistant_tts 与 pinned 条目一律拒绝。
## 用于历史代次变化后丢弃同 uuid 的旧用户语音。
func remove(id: String) -> Error:
	if _directory.is_empty() or id.is_empty():
		return ERR_UNCONFIGURED
	var metadata := CachePolicy.read_manifest(_path(id, ".json"))
	if metadata.is_empty():
		return ERR_DOES_NOT_EXIST
	if (
		_purpose(metadata) != CachePolicy.CATEGORY_USER_AUDIO
		or bool(metadata.get("pinned", false))
	):
		return ERR_UNAUTHORIZED
	return _remove_cache_pair(_path(id, ".audio"), _path(id, ".json"))


func _now() -> int:
	return (
		int(_now_seconds.call())
		if _now_seconds.is_valid()
		else int(Time.get_unix_time_from_system())
	)


func _saved_at(metadata: Dictionary, audio_path: String) -> int:
	var saved: Variant = metadata.get("saved_at_unix")
	if saved is int or saved is float:
		return int(saved)
	if not FileAccess.file_exists(audio_path):
		return -1
	var modified := FileAccess.get_modified_time(audio_path)
	return modified if modified > 0 else -1


func _clear_older(days: int) -> Error:
	if _directory.is_empty():
		return ERR_UNCONFIGURED
	var cutoff := float(_now()) - float(days) * SECONDS_PER_DAY
	var result := OK
	var removed_count := 0
	var pairs := _cache_pairs()
	for stem in pairs:
		var files: Dictionary = pairs[stem]
		if not files.has(".json") or not files.has(".audio"):
			continue
		if _is_active_stem(stem):
			continue
		var removed := _clear_old_manifest(
			_directory.path_join(files[".json"]), cutoff
		)
		if removed != OK:
			result = removed
		else:
			removed_count += 1
	_log_clear(result, removed_count)
	return result


func _error(id: String, result: Error) -> Error:
	if _logger != null:
		_logger.record_as("storage", "storage_cache_write_failed", {
			"scope": "file",
			"operation": "cache_write",
			"outcome": "failure",
			"duration_ms": 0,
			"reply_id": id,
			"code": "CACHE_WRITE_FAILED",
			"detail": error_string(result),
			"phase": "error",
			"level": "ERROR",
		})
	return result


func _log_transaction(
	transaction_id: String,
	id: String,
	metadata: Dictionary,
	success: bool,
	started: int
) -> void:
	LogEvents.record_file_transaction(
		_logger, "cache", "cache_commit", transaction_id, success, started,
		"OK" if success else "CACHE_WRITE_FAILED",
		{
			"reply_id": id,
			"bytes": int(metadata.get("bytes", 0)),
			"frames": int(metadata.get("frames", 0)),
		},
	)


func _cache_pairs() -> Dictionary:
	var pairs: Dictionary = {}
	for file in DirAccess.get_files_at(_directory):
		if _owned.search(file) == null:
			continue
		var extension := ""
		if file.ends_with(".part"):
			extension = ".part"
		elif file.ends_with(".json.tmp"):
			extension = ".json.tmp"
		elif file.ends_with(".audio"):
			extension = ".audio"
		elif file.ends_with(".json"):
			extension = ".json"
		if extension.is_empty():
			continue
		var stem := file.trim_suffix(extension)
		if not pairs.has(stem):
			pairs[stem] = {}
		pairs[stem][extension] = file
	return pairs


func _incomplete_files(files: Dictionary) -> Array[String]:
	var remove_names: Array[String] = []
	for extension in [".part", ".json.tmp"]:
		if files.has(extension):
			remove_names.append(files[extension])
	var has_audio := files.has(".audio")
	var has_metadata := files.has(".json")
	if has_audio != has_metadata:
		if has_audio:
			remove_names.append(files[".audio"])
		if has_metadata:
			remove_names.append(files[".json"])
	return remove_names


func _cleanup_incomplete_and_orphans() -> Error:
	var pairs := _cache_pairs()
	for stem in pairs:
		var files: Dictionary = pairs[stem]
		for file in _incomplete_files(files):
			var result := DirAccess.remove_absolute(_directory.path_join(file))
			if result != OK:
				return result
	return OK


func _valid(data: Dictionary) -> bool:
	return (
		_valid_saved_time(data)
		and _valid_metadata_shape(data)
		and _valid_integer_fields(data)
		and _valid_audio_ranges(data)
		and _valid_waveform(data.get("waveform", []))
	)


func _valid_saved_time(data: Dictionary) -> bool:
	if not data.has("saved_at_unix"):
		return true
	var saved: Variant = data.get("saved_at_unix")
	return (
		(saved is int or saved is float)
		and is_finite(float(saved))
		and float(saved) >= 0.0
	)


func _valid_metadata_shape(data: Dictionary) -> bool:
	var version: Variant = data.get("version")
	var waveform: Variant = data.get("waveform")
	return (
		(version is int or version is float)
		and int(version) == MANIFEST_VERSION
		and waveform is Array
		and waveform.size() == WAVEFORM_POINTS
	)


func _valid_integer_fields(data: Dictionary) -> bool:
	for key in ["sample_rate", "channels", "bits", "frames", "bytes"]:
		if JsonNumber.parse_index(data.get(key)) < 0:
			return false
	return true


func _valid_audio_ranges(data: Dictionary) -> bool:
	var rate := int(data.get("sample_rate", 0))
	var channels := int(data.get("channels", 0))
	var bits := int(data.get("bits", 0))
	var frames := int(data.get("frames", 0))
	if (
		rate < MIN_SAMPLE_RATE or rate > MAX_SAMPLE_RATE
		or channels not in [1, 2]
		or bits not in [8, 16, 24, 32]
	):
		return false
	return (
		frames > 0
		and frames <= rate * MAX_AUDIO_SECONDS
		and int(data.get("bytes", 0)) >= MIN_WAV_HEADER_BYTES
	)


func _valid_waveform(waveform: Variant) -> bool:
	if not waveform is Array:
		return false
	for value in waveform:
		if (
			not (value is int or value is float)
			or not is_finite(float(value))
			or float(value) < 0.0
			or float(value) > 1.0
		):
			return false
	return true


func _valid_completion(status: Dictionary, metadata: Dictionary) -> bool:
	var status_ok: Variant = status.get("ok")
	var status_finished: Variant = status.get("finished")
	var input_bytes: Variant = status.get("input_bytes")
	var is_completed := (
		status_ok is bool and bool(status_ok)
		and status_finished is bool and bool(status_finished)
	)
	var has_matching_size := (
		(input_bytes is int or input_bytes is float)
		and int(input_bytes) == int(metadata.get("bytes", 0))
	)
	return is_completed and has_matching_size and _valid(metadata)


func _write_manifest(id: String, metadata: Dictionary) -> Error:
	var result := OK
	var manifest := FileAccess.open(_path(id, ".json.tmp"), FileAccess.WRITE)
	if manifest == null:
		result = FileAccess.get_open_error()
	else:
		manifest.store_string(JSON.stringify(metadata))
		manifest.flush()
		result = manifest.get_error()
		manifest.close()
	return result


func _clear_old_manifest(manifest_path: String, cutoff: float) -> Error:
	var data := CachePolicy.read_manifest(manifest_path)
	if data.is_empty() or not _valid(data):
		return OK
	if (
		_purpose(data) != CachePolicy.CATEGORY_USER_AUDIO
		or bool(data.get("pinned", false))
	):
		return OK
	var audio_path := manifest_path.get_basename() + ".audio"
	var saved := _saved_at(data, audio_path)
	if saved < 0 or float(saved) >= cutoff:
		return OK
	return _remove_cache_pair(audio_path, manifest_path)


func _remove_cache_pair(audio_path: String, manifest_path: String) -> Error:
	var result := OK
	if FileAccess.file_exists(audio_path):
		result = DirAccess.remove_absolute(audio_path)
		if result != OK:
			return result
	if FileAccess.file_exists(manifest_path):
		result = DirAccess.remove_absolute(manifest_path)
	return result


# 只淘汰用户语音；角色语音缓存与 pinned 条目不进入候选。
func _prune_scope_bytes() -> void:
	if _directory.is_empty():
		return
	var entries: Array[Dictionary] = []
	for entry in CachePolicy.scan_audio(_directory):
		if str(entry.get("category", "")) == CachePolicy.CATEGORY_USER_AUDIO:
			entries.append(entry)
	var plan := CachePolicy.create_capacity_plan(entries, _max_scope_bytes)
	CachePolicy.execute(
		plan,
		func(entry: Dictionary) -> Error: return CachePolicy.remove_entry(entry),
	)


func _user_audio_files(files: Dictionary) -> bool:
	var manifest := str(files.get(".json", ""))
	return (
		not manifest.is_empty()
		and _user_audio_stem(manifest.trim_suffix(".json"))
	)


func _user_audio_stem(stem: String) -> bool:
	var metadata := CachePolicy.read_manifest(_directory.path_join(stem + ".json"))
	return _purpose(metadata) == CachePolicy.CATEGORY_USER_AUDIO


func _is_active_stem(stem: String) -> bool:
	for id in _pending.keys():
		if str(id).sha256_text() == stem:
			return true
	return false


func _is_pinned_stem(stem: String) -> bool:
	var metadata := CachePolicy.read_manifest(_directory.path_join(stem + ".json"))
	return bool(metadata.get("pinned", false))


func _purpose(metadata: Dictionary) -> String:
	return (
		CachePolicy.CATEGORY_USER_AUDIO
		if str(metadata.get("purpose", "")) == CachePolicy.CATEGORY_USER_AUDIO
		else CachePolicy.CATEGORY_ASSISTANT_TTS
	)


func _path(id: String, extension: String) -> String:
	return _directory.path_join(id.sha256_text() + extension)


func _log_clear(result: Error, count: int) -> void:
	if _logger == null:
		return
	_logger.record_as("storage", "storage_cache_cleared", {
		"scope": "file",
		"operation": "cache_clear",
		"outcome": "success" if result == OK else "failure",
		"duration_ms": 0,
		"code": "OK" if result == OK else "CACHE_CLEAR_FAILED",
		"phase": "complete",
		"count": count,
	})
