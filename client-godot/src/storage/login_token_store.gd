extends RefCounted

const SecretProtection = preload("res://src/platform/secret_protection.gd")
const ClientLog = preload("res://src/logging/client_log.gd")
const AccountScope = preload("res://src/domain/account_scope.gd")
const Schema = preload("res://src/logging/log_schema.gd")
const LogEvents = preload("res://src/logging/log_events.gd")
const AtomicFileWriter = preload("res://src/storage/atomic_file_writer.gd")

const MAX_TOKEN_FILE_BYTES := 128 * 1024
const ACTION_WRITE := "write"
const ACTION_READ := "read"
const ACTION_FORGET := "forget"
const CODE_INVALID_INPUT := "INVALID_INPUT"
const CODE_PROTECT_FAILED := "PROTECT_FAILED"
const CODE_SAVE_FAILED := "SAVE_FAILED"
const CODE_NOT_FOUND := "NOT_FOUND"
const CODE_UNAVAILABLE := "UNAVAILABLE"
const CODE_UNPROTECT_FAILED := "UNPROTECT_FAILED"
const MODULE_ACCOUNT := "account"
const OP_CREDENTIAL_SAVE := "credential_save"

var _security: SecretProtection
var _root: String
var _logger: ClientLog


func _init(security: SecretProtection, root: String, logger: ClientLog) -> void:
	_security = security
	_root = root.trim_suffix("/")
	_logger = logger


func save(server: String, username: String, token: String) -> Error:
	var scope := _scope(server, username)
	if scope.is_empty() or username.is_empty() or token.is_empty():
		_log_token(ACTION_WRITE, server, username, Schema.OUTCOME_FAILURE, CODE_INVALID_INPUT)
		return ERR_INVALID_PARAMETER
	var started := Time.get_ticks_usec()
	var transaction_id := Schema.new_transaction_id()
	var encrypted: Dictionary = _security.protect_secret(
		token.to_utf8_buffer(), scope.to_utf8_buffer()
	)
	if not encrypted.get("ok", false):
		return _save_failure(server, username, transaction_id, started,
			str(encrypted.get("code", SecretProtection.PROTECT_FAILED_CODE)), ERR_UNAVAILABLE)
	return _write_encrypted(server, username, scope, encrypted, transaction_id, started)


func read(server: String, username: String) -> Dictionary:
	var failure := {"ok": false, "code": CODE_UNAVAILABLE, "token": ""}
	var scope := _scope(server, username)
	if scope.is_empty() or username.is_empty():
		failure["code"] = CODE_NOT_FOUND
		return failure
	var path := _root.path_join(scope + ".bin")
	if not FileAccess.file_exists(path):
		failure["code"] = CODE_NOT_FOUND
		_log_token(ACTION_READ, server, username, Schema.OUTCOME_FAILURE, CODE_NOT_FOUND)
		return failure
	var file := FileAccess.open(path, FileAccess.READ)
	if file == null:
		_log_token(ACTION_READ, server, username, Schema.OUTCOME_FAILURE, CODE_UNAVAILABLE)
		return failure
	var length := file.get_length()
	if length > MAX_TOKEN_FILE_BYTES:
		file.close()
		_log_token(ACTION_READ, server, username, Schema.OUTCOME_FAILURE, CODE_UNAVAILABLE)
		return failure
	var cipher := file.get_buffer(length)
	file.close()
	var restored: Dictionary = _security.unprotect_secret(cipher, scope.to_utf8_buffer())
	if not restored.get("ok", false):
		_log_token(ACTION_READ, server, username, Schema.OUTCOME_FAILURE,
			str(restored.get("code", SecretProtection.UNPROTECT_FAILED_CODE)))
		return failure
	var plain: PackedByteArray = restored.get("data", PackedByteArray())
	var token := plain.get_string_from_utf8()
	if token.is_empty():
		_log_token(ACTION_READ, server, username, Schema.OUTCOME_FAILURE, CODE_NOT_FOUND)
		return failure
	_log_token(ACTION_READ, server, username, Schema.OUTCOME_SUCCESS, "OK")
	return {"ok": true, "code": "OK", "token": token}


func forget(server: String, username: String) -> Error:
	var scope := _scope(server, username)
	if scope.is_empty() or username.is_empty():
		return ERR_INVALID_PARAMETER
	var path := _root.path_join(scope + ".bin")
	var result := DirAccess.remove_absolute(path) if FileAccess.file_exists(path) else OK
	var outcome := Schema.OUTCOME_SUCCESS if result == OK else Schema.OUTCOME_FAILURE
	_log_token(ACTION_FORGET, server, username, outcome,
		"OK" if result == OK else CODE_SAVE_FAILED)
	return result


func _write_encrypted(
	server: String,
	username: String,
	scope: String,
	encrypted: Dictionary,
	transaction_id: String,
	started: int
) -> Error:
	if FileAccess.file_exists(_root):
		return _save_failure(server, username, transaction_id, started,
			CODE_SAVE_FAILED, ERR_FILE_BAD_PATH)
	var target := _root.path_join(scope + ".bin")
	var result: Error = AtomicFileWriter.write_bytes(
		target, encrypted.get("data", PackedByteArray())
	)
	if result != OK:
		return _save_failure(server, username, transaction_id, started, CODE_SAVE_FAILED, result)
	_log_token(ACTION_WRITE, server, username, Schema.OUTCOME_SUCCESS, "OK")
	_log_transaction(transaction_id, true, started, "OK")
	return OK


func _save_failure(
	server: String,
	username: String,
	transaction_id: String,
	started: int,
	code: String,
	error: Error
) -> Error:
	_log_token(ACTION_WRITE, server, username, Schema.OUTCOME_FAILURE, code)
	_log_transaction(transaction_id, false, started, code, error)
	return error


func _log_token(action: String, server: String, username: String, outcome: String, code: String) -> void:
	LogEvents.record_credential_access(_logger, action, Schema.hash_subject(server, username), outcome, code)


func _log_transaction(
	transaction_id: String,
	is_success: bool,
	started: int,
	code: String,
	error: Error = OK
) -> void:
	LogEvents.record_file_transaction(
		_logger, MODULE_ACCOUNT, OP_CREDENTIAL_SAVE, transaction_id,
		is_success, started, code, {"detail": "" if is_success else error_string(error)}
	)


func _scope(server: String, username: String) -> String:
	return AccountScope.compute_key(server, username)
