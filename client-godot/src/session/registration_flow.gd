extends RefCounted
## 注册恢复只信服务端结果。磁盘记录只存身份；原凭据仅在本进程内用于阻止误换表单。

const RequestId = preload("res://src/domain/message_uuid.gd")
const Scope = preload("res://src/domain/account_scope.gd")
const ServerAddress = preload("res://src/domain/server_address.gd")
const AccountApi = preload("res://src/network/account_api.gd")
const AgreementApi = preload("res://src/network/agreement_api.gd")
const AccountStore = preload("res://src/storage/account_store.gd")

# 模式和确认状态同时用于 pending_registration_store 的磁盘白名单，保持字符串契约。
const MODE_SIGNED := "signed"
const MODE_LEGACY := "legacy"
const MODE_LEGACY_SIGNING := "legacy_signing"
const MODES: Array[String] = [MODE_SIGNED, MODE_LEGACY, MODE_LEGACY_SIGNING]
const CONFIRMATION_NONE := ""
const CONFIRMATION_SAME_USER_LOGIN := "same_user_login"
const CONFIRMATION_CONFLICT := "conflict"
const CONFIRMATION_STATES: Array[String] = [CONFIRMATION_NONE, CONFIRMATION_SAME_USER_LOGIN, CONFIRMATION_CONFLICT]
const HTTP_BAD_REQUEST := 400
const HTTP_UNPROCESSABLE_CONTENT := 422

const CODE_AGREEMENT_CHANGED := "AGREEMENT_CHANGED"
const CODE_AGREEMENT_REQUIRED := "AGREEMENT_REQUIRED"
const CODE_CANCELLED := "CANCELLED"
const CODE_HTTP_ERROR := "HTTP_ERROR"
const CODE_INVALID_AGREEMENT_INPUT := "INVALID_AGREEMENT_INPUT"
const CODE_INVALID_INPUT := "INVALID_INPUT"
const CODE_REGISTRATION_DISCARDED := "REGISTRATION_DISCARDED"
const CODE_REGISTRATION_INPUT_CHANGED := "REGISTRATION_INPUT_CHANGED"
const CODE_REGISTRATION_LOGIN_REQUIRED := "REGISTRATION_LOGIN_REQUIRED"
const CODE_REGISTRATION_REQUEST_CONFLICT := "REGISTRATION_REQUEST_CONFLICT"
const CODE_REGISTRATION_REQUEST_UNVERIFIABLE := "REGISTRATION_REQUEST_UNVERIFIABLE"
const CODE_REGISTRATION_RESULT_UNKNOWN := "REGISTRATION_RESULT_UNKNOWN"
const CODE_REGISTRATION_RESUME_REQUIRED := "REGISTRATION_RESUME_REQUIRED"
const CODE_STORAGE_ERROR := "STORAGE_ERROR"

var _api: AccountApi
var _agreements: AgreementApi
var _storage: AccountStore
var _context: Dictionary = {}
var _unresolved: Dictionary[String, Dictionary] = {}
var _generation := 0


func _init(api: AccountApi, agreements: AgreementApi, storage: AccountStore) -> void:
	_api = api
	_agreements = agreements
	_storage = storage


func prepare_async(server: String, fields: Dictionary) -> Dictionary:
	var address := ServerAddress.normalize(server)
	if address.is_empty() or not _is_valid_fields(fields):
		return _result(CODE_INVALID_INPUT)
	var normalized_fields := {
		"username": fields.get("username", ""),
		"password": fields.get("password", ""),
		"invite_code": fields.get("invite_code", ""),
	}
	var scope := Scope.compute_key(address, normalized_fields.get("username"))
	if _has_changed_inputs(scope, normalized_fields):
		return _result(CODE_REGISTRATION_INPUT_CHANGED)
	var pending: Dictionary = _storage.read_registration(address, normalized_fields.get("username"))
	if not pending.get("ok"):
		return _result(CODE_STORAGE_ERROR, true)
	_context = {
		"server": address,
		"fields": normalized_fields.duplicate(true),
		"record": pending.get("data").duplicate(true),
		"is_resuming": not pending.get("data").is_empty()
	}
	if not pending.get("data").is_empty():
		return _pending_action()
	var generation := _generation
	var policy: Dictionary = await _agreements.fetch_policy_async(address)
	if generation != _generation:
		return _result(CODE_CANCELLED)
	if not policy.get("ok"):
		return policy
	_context["record"] = _new_record(MODE_SIGNED if policy.get("data", {}).get("require_acceptance") else MODE_LEGACY)
	if policy.get("data", {}).get("require_acceptance"):
		return _result(CODE_AGREEMENT_REQUIRED)
	return await submit_async("")


func resume_pending_async() -> Dictionary:
	if _context.is_empty():
		return _result(CODE_CANCELLED)
	if _context.get("record", {}).get("mode") == MODE_LEGACY:
		# 旧路径没有服务端幂等回执。只在明确恢复操作后重交原信息；占用错误须登录确认。
		return await submit_async("")
	return _result(CODE_AGREEMENT_REQUIRED)


func submit_async(version: String) -> Dictionary:
	if _context.is_empty():
		return _result(CODE_CANCELLED)
	var record: Dictionary = _context.get("record")
	if record.get("mode") != MODE_LEGACY and record.get("agreement_version").is_empty():
		if version.is_empty():
			return _result(CODE_INVALID_INPUT)
		record["agreement_version"] = version
	var has_pending: bool = _context.get("is_resuming")
	var stored: Error = _storage.save_registration(record.get("server"), record.get("username"), record)
	if stored != OK:
		return _result(CODE_STORAGE_ERROR, true)
	var fields: Dictionary = _context.get("fields", {}).duplicate(true)
	var scope := Scope.compute_key(record.get("server"), record.get("username"))
	_unresolved[scope] = _context.get("fields", {}).duplicate(true)
	if record.get("mode") != MODE_LEGACY:
		fields.merge(
			{
				"registration_request_id": record.get("registration_request_id"),
				"agreement_version": record.get("agreement_version"),
				"accepted": true
			}
		)
	var generation := _generation
	var response: Dictionary = await _api.request_async("register", record.get("server"), fields)
	if generation != _generation:
		return _result(CODE_CANCELLED)
	return _settle(response, has_pending)


func discard_conflict(request_id: String) -> Dictionary:
	if _context.is_empty():
		return _result(CODE_CANCELLED)
	var record: Dictionary = _context.get("record")
	if (
		record.get("confirmation_required") != CONFIRMATION_CONFLICT
		or record.get("registration_request_id") != request_id
	):
		return _result(CODE_INVALID_INPUT)
	if _clear_record() != OK:
		return _result(CODE_STORAGE_ERROR, true)
	_context.clear()
	return {"ok": true, "code": CODE_REGISTRATION_DISCARDED, "storage_error": false}


func settle_login(server: String, username: String) -> Error:
	var pending: Dictionary = _storage.read_registration(server, username)
	if not pending.get("ok"):
		return ERR_CANT_OPEN
	if pending.get("data").is_empty():
		return OK
	var error: Error = _storage.clear_registration(server, username)
	if error == OK:
		_unresolved.erase(Scope.compute_key(server, username))
	return error


func public_context() -> Dictionary:
	return {} if _context.is_empty() else _context.get("record", {}).duplicate(true)


func cancel() -> void:
	_generation += 1
	_context.clear()


func _has_changed_inputs(scope: String, fields: Dictionary) -> bool:
	return _unresolved.has(scope) and _unresolved[scope] != fields


func _is_valid_fields(fields: Dictionary) -> bool:
	for key in ["username", "password", "invite_code"]:
		if not fields.get(key) is String or fields[key].is_empty():
			return false
	return true


func _pending_action() -> Dictionary:
	var record: Dictionary = _context.get("record")
	if record.get("confirmation_required") == CONFIRMATION_SAME_USER_LOGIN:
		return _result(CODE_REGISTRATION_LOGIN_REQUIRED)
	return _result(CODE_REGISTRATION_RESUME_REQUIRED)


func _settle(response: Dictionary, has_pending: bool) -> Dictionary:
	if response.get("ok"):
		response["recovered"] = _context.get("is_resuming")
		response["storage_error"] = _clear_record() != OK
		_context.clear()
		return response
	if _requires_legacy_login(response, has_pending):
		response = _require_confirmation(response, CONFIRMATION_SAME_USER_LOGIN)
		response["code"] = CODE_REGISTRATION_LOGIN_REQUIRED
		return response
	if response.get("code") in [CODE_AGREEMENT_CHANGED, CODE_AGREEMENT_REQUIRED]:
		return _change_version(response)
	if response.get("code") == CODE_REGISTRATION_REQUEST_CONFLICT:
		return _require_confirmation(response, CONFIRMATION_CONFLICT)
	if response.get("code") == CODE_REGISTRATION_REQUEST_UNVERIFIABLE:
		response = _require_confirmation(response, CONFIRMATION_SAME_USER_LOGIN)
		response["code"] = CODE_REGISTRATION_LOGIN_REQUIRED
		return response
	if _has_no_side_effect(response, has_pending):
		response["storage_error"] = _clear_record() != OK
		_context["is_resuming"] = false
		response["close_flow"] = response.get("request_sent", false)
		return response
	_context["is_resuming"] = true
	response["cause_code"] = response.get("code")
	response["code"] = CODE_REGISTRATION_RESULT_UNKNOWN
	return response


func _requires_legacy_login(response: Dictionary, has_pending: bool) -> bool:
	return (
		has_pending
		and _context.get("record", {}).get("mode") in [MODE_LEGACY, MODE_LEGACY_SIGNING]
		and int(response.get("status", 0)) == HTTP_BAD_REQUEST
		and response.get("code") == CODE_HTTP_ERROR
	)


func _change_version(response: Dictionary) -> Dictionary:
	if _context.get("record", {}).get("mode") in [MODE_LEGACY, MODE_LEGACY_SIGNING] and _context.get("is_resuming"):
		# 策略在未知结果期间开启：保留原身份，等用户阅读后升级为可重放的签署请求。
		_context.get("record", {})["mode"] = MODE_LEGACY_SIGNING
		_context.get("record", {})["agreement_version"] = ""
		return response
	if _clear_record() != OK:
		return _result(CODE_STORAGE_ERROR, true)
	_context["record"] = _new_record(MODE_SIGNED)
	_context["is_resuming"] = false
	return response


func _require_confirmation(response: Dictionary, confirmation: String) -> Dictionary:
	_context.get("record", {})["confirmation_required"] = confirmation
	_context["is_resuming"] = true
	var record: Dictionary = _context.get("record")
	response["storage_error"] = _storage.save_registration(record.get("server"), record.get("username"), record) != OK
	return response


func _has_no_side_effect(response: Dictionary, has_pending: bool) -> bool:
	# 本次未发送不能证明上次请求没成功。未知 code / 409 / 429 / 5xx 一律保留。
	if not response.get("request_sent", true):
		return not has_pending
	var status := int(response.get("status", 0))
	if status == HTTP_BAD_REQUEST:
		return response.get("code") == CODE_HTTP_ERROR
	return status == HTTP_UNPROCESSABLE_CONTENT and response.get("code") == CODE_INVALID_AGREEMENT_INPUT


func _new_record(mode: String) -> Dictionary:
	return {
		"registration_request_id": RequestId.create(),
		"server": _context.get("server"),
		"username": _context.get("fields", {}).get("username"),
		"agreement_version": "",
		"mode": mode,
		"confirmation_required": ""
	}


func _clear_record() -> Error:
	var record: Dictionary = _context.get("record")
	var error: Error = _storage.clear_registration(record.get("server"), record.get("username"))
	if error == OK:
		_unresolved.erase(Scope.compute_key(record.get("server"), record.get("username")))
	return error


func _result(code: String, storage_error: bool = false) -> Dictionary:
	return {"ok": false, "code": code, "status": 0, "data": {}, "storage_error": storage_error}
