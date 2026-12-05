extends "res://src/storage/account_store.gd"
## 平台 API 只出现在本实现内，调用方只依赖 AccountStore。

const PendingRegistrationStore = preload("res://src/storage/pending_registration_store.gd")
const LoginTokenStore = preload("res://src/storage/login_token_store.gd")
const AtomicFileWriter = preload("res://src/storage/atomic_file_writer.gd")
const CODE_SCAN_FAILED := "SCAN_FAILED"
const CODE_CAPACITY_UNAVAILABLE := "CAPACITY_UNAVAILABLE"

var _volume: Object
var _profile_path: String
var _credentials: LoginTokenStore
var _registrations: PendingRegistrationStore


func _init(profile_path: String = "user://account.cfg", credentials: LoginTokenStore = null) -> void:
	_profile_path = profile_path
	_credentials = credentials
	_registrations = PendingRegistrationStore.new(profile_path.get_base_dir().path_join("registrations"))
	if ClassDB.class_exists("StorageVolume"):
		_volume = ClassDB.instantiate("StorageVolume")


func read_login_profile() -> Dictionary:
	if not FileAccess.file_exists(_profile_path):
		return {"ok": true, "code": "OK", "data": {}}
	var file := FileAccess.open(_profile_path, FileAccess.READ)
	if file == null:
		return {"ok": false, "code": "STORAGE_ERROR", "data": {}}
	var parser := JSON.new()
	var parse_error := parser.parse(file.get_as_text())
	file.close()
	if parse_error != OK or not parser.data is Dictionary:
		return {"ok": false, "code": "INVALID_DATA", "data": {}}
	var data: Dictionary = parser.data
	return {"ok": true, "code": "OK", "data": data}


func write_login_profile(data: Dictionary) -> Error:
	if _profile_path.is_empty():
		return ERR_INVALID_PARAMETER
	return AtomicFileWriter.write_text(_profile_path, JSON.stringify(data))


func read_login_token(server: String, username: String) -> Dictionary:
	if _credentials == null:
		return super.read_login_token(server, username)
	return _credentials.read(server, username)


func save_login_token(server: String, username: String, token: String) -> Error:
	if _credentials == null:
		return ERR_UNAVAILABLE
	return _credentials.save(server, username, token)


func forget_login_token(server: String, username: String) -> Error:
	if _credentials == null:
		return ERR_UNAVAILABLE
	return _credentials.forget(server, username)


func read_registration(server: String, username: String) -> Dictionary:
	return _registrations.read_pending(server, username)


func save_registration(server: String, username: String, record: Dictionary) -> Error:
	return _registrations.save_pending(server, username, record)


func clear_registration(server: String, username: String) -> Error:
	return _registrations.clear_pending(server, username)


func query_directory(path: String) -> Dictionary:
	var result := {
		KEY_DIRECTORY_BYTES: UNKNOWN_SIZE,
		KEY_TOTAL_BYTES: UNKNOWN_SIZE,
		KEY_FREE_BYTES: UNKNOWN_SIZE,
		KEY_FILE_COUNT: UNKNOWN_SIZE,
		"code": CODE_STORAGE_UNAVAILABLE,
	}
	if path.is_empty():
		return result
	var absolute := ProjectSettings.globalize_path(path)
	if _volume != null and _volume.has_method("query"):
		var capacity: Dictionary = _volume.call("query", absolute)
		for key in [KEY_TOTAL_BYTES, KEY_FREE_BYTES]:
			var value: Variant = capacity.get(key, UNKNOWN_SIZE)
			if value is int and value >= 0:
				result[key] = value
	if result.get(KEY_TOTAL_BYTES) == 0:
		result[KEY_TOTAL_BYTES] = UNKNOWN_SIZE
	var measured := _measure(absolute)
	result[KEY_DIRECTORY_BYTES] = measured.get("bytes", UNKNOWN_SIZE)
	result[KEY_FILE_COUNT] = measured.get("count", UNKNOWN_SIZE)
	if int(result.get(KEY_DIRECTORY_BYTES, UNKNOWN_SIZE)) < 0:
		result["code"] = CODE_SCAN_FAILED
	elif int(result.get(KEY_TOTAL_BYTES, UNKNOWN_SIZE)) < 0:
		result["code"] = CODE_CAPACITY_UNAVAILABLE
	else:
		result["code"] = "OK"
	_fill_free_bytes(result, absolute)
	return result


func _measure(path: String) -> Dictionary:
	var directory := DirAccess.open(path)
	if directory == null:
		return {"bytes": UNKNOWN_SIZE, "count": UNKNOWN_SIZE}
	directory.include_hidden = true
	directory.include_navigational = false
	if directory.list_dir_begin() != OK:
		return {"bytes": UNKNOWN_SIZE, "count": UNKNOWN_SIZE}
	var total := 0
	var count := 0
	var scan_error := OK
	var name := directory.get_next()
	while not name.is_empty() and scan_error == OK:
		if not directory.is_link(name):
			if directory.current_is_dir():
				var nested := _measure(path.path_join(name))
				if int(nested.get("bytes", UNKNOWN_SIZE)) < 0:
					scan_error = ERR_FILE_CANT_READ
				else:
					total += int(nested.get("bytes", 0))
					count += int(nested.get("count", 0))
			else:
				var file := FileAccess.open(path.path_join(name), FileAccess.READ)
				if file == null:
					scan_error = FileAccess.get_open_error()
				else:
					total += file.get_length()
					file.close()
					count += 1
		name = directory.get_next()
	directory.list_dir_end()
	if scan_error != OK:
		return {"bytes": UNKNOWN_SIZE, "count": UNKNOWN_SIZE}
	return {"bytes": total, "count": count}


func _fill_free_bytes(result: Dictionary, absolute: String) -> void:
	if int(result.get(KEY_FREE_BYTES, UNKNOWN_SIZE)) >= 0:
		return
	var directory := DirAccess.open(absolute)
	if directory == null:
		return
	var available := directory.get_space_left()
	# Godot 无法区分「不支持」与「真的为 0」，只能按 >0 采信。
	if available > 0:
		result[KEY_FREE_BYTES] = available
