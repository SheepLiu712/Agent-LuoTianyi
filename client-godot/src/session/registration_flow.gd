extends RefCounted
## 注册恢复只信服务端结果。磁盘记录只存身份；原凭据仅在本进程内用于阻止误换表单。
const RequestId = preload("res://src/domain/message_uuid.gd")
const Scope = preload("res://src/domain/account_scope.gd")
const ServerAddress = preload("res://src/domain/server_address.gd")
var _api: Node
var _agreements: Node
var _storage: RefCounted
var _context: Dictionary = {}
var _unresolved: Dictionary = {}
var _generation := 0

func _init(api: Node, agreements: Node, storage: RefCounted) -> void:
	_api = api
	_agreements = agreements
	_storage = storage

func prepare(server: String, fields: Dictionary) -> Dictionary:
	var address := ServerAddress.normalize(server)
	if address.is_empty() or not _valid_fields(fields): return _result("INVALID_INPUT")
	fields = {"username":fields.username, "password":fields.password, "invite_code":fields.invite_code}
	var scope := Scope.compute_key(address, fields.username)
	if _changed_inputs(scope, fields):
		return _result("REGISTRATION_INPUT_CHANGED")
	var pending: Dictionary = _storage.read_registration(address, fields.username)
	if not pending.ok: return _result("STORAGE_ERROR", true)
	_context = {"server":address, "fields":fields.duplicate(true), "record":pending.data.duplicate(true),
		"resuming":not pending.data.is_empty()}
	if not pending.data.is_empty():
		return _pending_action()
	var generation := _generation
	var policy: Dictionary = await _agreements.fetch_policy(address)
	if generation != _generation: return _result("CANCELLED")
	if not policy.ok: return policy
	_context.record = _new_record("signed" if policy.data.require_acceptance else "legacy")
	if policy.data.require_acceptance: return _result("AGREEMENT_REQUIRED")
	return await submit("")

func _changed_inputs(scope: String, fields: Dictionary) -> bool:
	return _unresolved.has(scope) and _unresolved[scope] != fields

func _valid_fields(fields: Dictionary) -> bool:
	for key in ["username", "password", "invite_code"]:
		if not fields.get(key) is String or fields[key].is_empty(): return false
	return true

func _pending_action() -> Dictionary:
	var record: Dictionary = _context.record
	if record.confirmation_required == "same_user_login":
		return _result("REGISTRATION_LOGIN_REQUIRED")
	return _result("REGISTRATION_RESUME_REQUIRED")

func resume_pending() -> Dictionary:
	if _context.is_empty(): return _result("CANCELLED")
	if _context.record.mode == "legacy":
		# 旧路径没有服务端幂等回执。只在明确恢复操作后重交原信息；占用错误须登录确认。
		return await submit("")
	return _result("AGREEMENT_REQUIRED")

func submit(version: String) -> Dictionary:
	if _context.is_empty(): return _result("CANCELLED")
	var record: Dictionary = _context.record
	if record.mode != "legacy" and record.agreement_version.is_empty():
		if version.is_empty(): return _result("INVALID_INPUT")
		record.agreement_version = version
	var had_pending: bool = _context.resuming
	var stored: Error = _storage.save_registration(record.server, record.username, record)
	if stored != OK: return _result("STORAGE_ERROR", true)
	var fields: Dictionary = _context.fields.duplicate(true)
	var scope := Scope.compute_key(record.server, record.username)
	_unresolved[scope] = _context.fields.duplicate(true)
	if record.mode != "legacy":
		fields.merge({"registration_request_id":record.registration_request_id,
			"agreement_version":record.agreement_version, "accepted":true})
	var generation := _generation
	var response: Dictionary = await _api.request("register", record.server, fields)
	if generation != _generation: return _result("CANCELLED")
	return _settle(response, had_pending)

func _settle(response: Dictionary, had_pending: bool) -> Dictionary:
	if response.ok:
		response.recovered = _context.resuming
		response.storage_error = _clear_record() != OK
		_context.clear()
		return response
	if _legacy_needs_login(response, had_pending):
		response = _require_confirmation(response, "same_user_login")
		response.code = "REGISTRATION_LOGIN_REQUIRED"
		return response
	if response.code in ["AGREEMENT_CHANGED", "AGREEMENT_REQUIRED"]:
		return _change_version(response)
	if response.code == "REGISTRATION_REQUEST_CONFLICT":
		return _require_confirmation(response, "conflict")
	if response.code == "REGISTRATION_REQUEST_UNVERIFIABLE":
		response = _require_confirmation(response, "same_user_login")
		response.code = "REGISTRATION_LOGIN_REQUIRED"
		return response
	if _no_side_effect(response, had_pending):
		response.storage_error = _clear_record() != OK
		_context.resuming = false
		response.close_flow = response.get("request_sent", false)
		return response
	_context.resuming = true
	response.cause_code = response.code
	response.code = "REGISTRATION_RESULT_UNKNOWN"
	return response

func _legacy_needs_login(response: Dictionary, had_pending: bool) -> bool:
	return had_pending and _context.record.mode in ["legacy", "legacy_signing"] and int(response.get("status", 0)) == 400 and response.code == "HTTP_ERROR"

func _change_version(response: Dictionary) -> Dictionary:
	if _context.record.mode in ["legacy", "legacy_signing"] and _context.resuming:
		# 策略在未知结果期间开启：保留原身份，等用户阅读后升级为可重放的签署请求。
		_context.record.mode = "legacy_signing"
		_context.record.agreement_version = ""
		return response
	if _clear_record() != OK: return _result("STORAGE_ERROR", true)
	_context.record = _new_record("signed")
	_context.resuming = false
	return response

func _require_confirmation(response: Dictionary, confirmation: String) -> Dictionary:
	_context.record.confirmation_required = confirmation
	_context.resuming = true
	var record: Dictionary = _context.record
	response.storage_error = _storage.save_registration(record.server, record.username, record) != OK
	return response

func _no_side_effect(response: Dictionary, had_pending: bool) -> bool:
	# 本次未发送不能证明上次请求没成功。未知 code / 409 / 429 / 5xx 一律保留。
	if not response.get("request_sent", true): return not had_pending
	var status := int(response.get("status", 0))
	if status == 400: return response.code == "HTTP_ERROR"
	return status == 422 and response.code == "INVALID_AGREEMENT_INPUT"

func _new_record(mode: String) -> Dictionary:
	return {"registration_request_id":RequestId.create(), "server":_context.server,
		"username":_context.fields.username, "agreement_version":"", "mode":mode, "confirmation_required":""}

func _clear_record() -> Error:
	var record: Dictionary = _context.record
	var error: Error = _storage.clear_registration(record.server, record.username)
	if error == OK:
		_unresolved.erase(Scope.compute_key(record.server, record.username))
	return error

func discard_conflict(request_id: String) -> Dictionary:
	if _context.is_empty(): return _result("CANCELLED")
	var record: Dictionary = _context.record
	if record.confirmation_required != "conflict" or record.registration_request_id != request_id:
		return _result("INVALID_INPUT")
	if _clear_record() != OK: return _result("STORAGE_ERROR", true)
	_context.clear()
	return {"ok":true, "code":"REGISTRATION_DISCARDED", "storage_error":false}

func settle_login(server: String, username: String) -> Error:
	var pending: Dictionary = _storage.read_registration(server, username)
	if not pending.ok: return ERR_CANT_OPEN
	if pending.data.is_empty(): return OK
	var error: Error = _storage.clear_registration(server, username)
	if error == OK:
		_unresolved.erase(Scope.compute_key(server, username))
	return error

func public_context() -> Dictionary:
	return {} if _context.is_empty() else _context.record.duplicate(true)

func cancel() -> void:
	_generation += 1
	_context.clear()

func _result(code: String, storage_error: bool = false) -> Dictionary:
	return {"ok":false, "code":code, "status":0, "data":{}, "storage_error":storage_error}
