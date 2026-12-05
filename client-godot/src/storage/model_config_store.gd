extends RefCounted

const SecretProtection = preload("res://src/platform/secret_protection.gd")
const ClientLog = preload("res://src/logging/client_log.gd")
const ServerAddress = preload("res://src/domain/server_address.gd")
const Schema = preload("res://src/logging/log_schema.gd")
const LogEvents = preload("res://src/logging/log_events.gd")
const AtomicFileWriter = preload("res://src/storage/atomic_file_writer.gd")

const VERSION := 1
const CONFIG_FIELDS := [
	"enabled", "provider", "base_url", "model", "model_kind", "model_capabilities", "params",
]
const CODE_NOT_FOUND := "NOT_FOUND"
const CODE_INVALID_CONFIG := "INVALID_CONFIG"
const CODE_KEY_UNAVAILABLE := "KEY_UNAVAILABLE"
const CODE_SAVE_FAILED := "SAVE_FAILED"
const CODE_PLAINTEXT_CONFIRMATION_REQUIRED := "PLAINTEXT_CONFIRMATION_REQUIRED"

var _security: SecretProtection
var _root: String
var _scope := ""
var _directory := ""
var _logger: ClientLog


func _init(security: SecretProtection, root: String, logger: ClientLog) -> void:
	_security = security
	_root = root
	_logger = logger


func set_scope(server: String, username: String) -> void:
	var base := ServerAddress.normalize(server)
	_scope = "" if base.is_empty() or username.is_empty() else JSON.stringify([base, username])
	_directory = "" if _scope.is_empty() else _root.path_join(_scope.sha256_text())


func read(type_id: String) -> Dictionary:
	if _directory.is_empty() or type_id.is_empty() or not FileAccess.file_exists(_path(type_id)):
		return {"ok": false, "code": CODE_NOT_FOUND, "config": {}}
	var data: Variant = JSON.parse_string(FileAccess.get_file_as_string(_path(type_id)))
	if not data is Dictionary or data.get("version") != VERSION or not data.get("config") is Dictionary:
		return {"ok": false, "code": CODE_INVALID_CONFIG, "config": {}}
	var stored_config: Dictionary = data.get("config", {})
	var config := stored_config.duplicate(true)
	config["api_key"] = ""
	return _read_key(type_id, data, config)


func save(type_id: String, config: Dictionary, allow_plain: bool = false) -> Dictionary:
	if _invalid_save(type_id, config):
		return {"ok": false, "code": CODE_INVALID_CONFIG}
	var values := {}
	for key in CONFIG_FIELDS:
		values[key] = config.get(key)
	var data := {"version": VERSION, "config": values}
	var key_result := _protect_key(type_id, config, data, allow_plain)
	if not key_result.get("ok", false):
		_log_token("write", type_id, Schema.OUTCOME_FAILURE,
			str(key_result.get("code", CODE_KEY_UNAVAILABLE)))
		return key_result
	var error := _write_config(type_id, data)
	var outcome := Schema.OUTCOME_SUCCESS if error == OK else Schema.OUTCOME_FAILURE
	var code := "OK" if error == OK else CODE_SAVE_FAILED
	_log_token("write", type_id, outcome, code)
	return {"ok": error == OK, "code": code}


func _invalid_save(type_id: String, config: Dictionary) -> bool:
	return _directory.is_empty() or type_id.is_empty() or not config.get("api_key") is String


func _path(type_id: String) -> String:
	return _directory.path_join(type_id.sha256_text() + ".json")


func _read_key(type_id: String, data: Dictionary, config: Dictionary) -> Dictionary:
	var plain_key: Variant = data.get("api_key_plain")
	if plain_key is String:
		config["api_key"] = plain_key
	else:
		var protected_key: Variant = data.get("api_key_dpapi")
		if protected_key is String and not protected_key.is_empty():
			var encrypted := Marshalls.base64_to_raw(protected_key)
			var plain: Dictionary = _security.unprotect_secret(
				encrypted, (_scope + "/" + type_id).to_utf8_buffer()
			)
			if not plain.get("ok", false):
				config["enabled"] = false
				_log_token("read", type_id, Schema.OUTCOME_FAILURE,
					str(plain.get("code", SecretProtection.UNPROTECT_FAILED_CODE)))
				return {"ok": false, "code": CODE_KEY_UNAVAILABLE, "config": config}
			var bytes: PackedByteArray = plain.get("data", PackedByteArray())
			config["api_key"] = bytes.get_string_from_utf8()
	_log_token("read", type_id, Schema.OUTCOME_SUCCESS, "OK")
	return {"ok": true, "code": "OK", "config": config}


func _protect_key(type_id: String, config: Dictionary, data: Dictionary, allow_plain: bool) -> Dictionary:
	var api_key: String = config.get("api_key", "")
	if not api_key.is_empty():
		var protected: Dictionary = _security.protect_secret(
			api_key.to_utf8_buffer(), (_scope + "/" + type_id).to_utf8_buffer()
		)
		if protected.get("ok", false):
			data["api_key_dpapi"] = Marshalls.raw_to_base64(
				protected.get("data", PackedByteArray())
			)
		elif not allow_plain:
			_log_token("write", type_id, Schema.OUTCOME_FAILURE,
				str(protected.get("code", SecretProtection.PROTECT_FAILED_CODE)))
			return {"ok": false, "code": CODE_PLAINTEXT_CONFIRMATION_REQUIRED}
		else:
			data["api_key_plain"] = api_key
	return {"ok": true}


func _log_token(action: String, type_id: String, outcome: String, code: String) -> void:
	LogEvents.record_credential_access(_logger, action, Schema.hash_subject(_scope, type_id), outcome, code)


func _write_config(type_id: String, data: Dictionary) -> Error:
	return AtomicFileWriter.write_text(_path(type_id), JSON.stringify(data))
