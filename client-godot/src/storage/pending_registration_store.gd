extends RefCounted
## 只写请求身份与确认状态；显式白名单禁止凭据及其可离线猜测摘要落盘。
const Scope = preload("res://src/domain/account_scope.gd")
const ServerAddress = preload("res://src/domain/server_address.gd")
const AtomicFileWriter = preload("res://src/storage/atomic_file_writer.gd")
const RegistrationFlow = preload("res://src/session/registration_flow.gd")
const FIELDS := ["registration_request_id", "server", "username", "agreement_version", "mode", "confirmation_required"]
var _directory: String

func _init(directory: String) -> void:
	_directory = directory

func read_pending(server: String, username: String) -> Dictionary:
	var path := _path(server, username)
	if path.is_empty():
		return _failure()
	if not FileAccess.file_exists(path):
		return {"ok":true, "data":{}}
	var file := FileAccess.open(path, FileAccess.READ)
	if file == null:
		return _failure()
	var parser := JSON.new()
	if parser.parse(file.get_as_text()) != OK or not _valid(parser.data, server, username):
		return _failure()
	var data: Dictionary = parser.data
	return {"ok": true, "data": data}

func save_pending(server: String, username: String, record: Dictionary) -> Error:
	var clean := {}
	for key in FIELDS:
		if not record.get(key) is String:
			return ERR_INVALID_DATA
		clean[key] = record[key]
	if not _valid(clean, server, username):
		return ERR_INVALID_DATA
	var path := _path(server, username)
	if path.is_empty():
		return ERR_INVALID_PARAMETER
	return AtomicFileWriter.write_text(path, JSON.stringify(clean))

func clear_pending(server: String, username: String) -> Error:
	var path := _path(server, username)
	if path.is_empty():
		return ERR_INVALID_PARAMETER
	return DirAccess.remove_absolute(path) if FileAccess.file_exists(path) else OK

func _valid(value: Variant, server: String, username: String) -> bool:
	if not value is Dictionary or value.size() != FIELDS.size():
		return false
	for key in FIELDS:
		if not value.get(key) is String:
			return false
	return _valid_identity(value, server, username)

func _valid_identity(value: Dictionary, server: String, username: String) -> bool:
	if value.get("server", "") != ServerAddress.normalize(server) or value.get("username", "") != username:
		return false
	var mode: String = value.get("mode", "")
	if str(value.get("registration_request_id", "")).is_empty() or mode not in RegistrationFlow.MODES:
		return false
	if (mode != RegistrationFlow.MODE_LEGACY) == str(value.get("agreement_version", "")).is_empty():
		return false
	return value.get("confirmation_required", "") in RegistrationFlow.CONFIRMATION_STATES

func _path(server: String, username: String) -> String:
	var key := Scope.compute_key(server, username)
	return "" if key.is_empty() else _directory.path_join(key + ".json")

func _failure() -> Dictionary:
	return {"ok":false, "code":"STORAGE_ERROR", "data":{}}
