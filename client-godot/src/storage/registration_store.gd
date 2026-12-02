extends RefCounted
## 只写请求身份与确认状态；显式白名单禁止凭据及其可离线猜测摘要落盘。
const Scope = preload("res://src/domain/account_scope.gd")
const ServerAddress = preload("res://src/domain/server_address.gd")
const AtomicFile = preload("res://src/storage/atomic_file.gd")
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
	return {"ok":true, "data":parser.data}

func save_pending(server: String, username: String, record: Dictionary) -> Error:
	var clean := {}
	for key in FIELDS:
		if not record.get(key) is String:
			return ERR_INVALID_DATA
		clean[key] = record[key]
	if not _valid(clean, server, username):
		return ERR_INVALID_DATA
	return AtomicFile.write_text(_path(server, username), JSON.stringify(clean))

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
	if value.server != ServerAddress.normalize(server) or value.username != username:
		return false
	if value.registration_request_id.is_empty() or value.mode not in ["signed", "legacy", "legacy_signing"]:
		return false
	if (value.mode != "legacy") == value.agreement_version.is_empty():
		return false
	return value.confirmation_required in ["", "same_user_login", "conflict"]

func _path(server: String, username: String) -> String:
	var key := Scope.compute_key(server, username)
	return "" if key.is_empty() else _directory.path_join(key + ".json")

func _failure() -> Dictionary:
	return {"ok":false, "code":"STORAGE_ERROR", "data":{}}
