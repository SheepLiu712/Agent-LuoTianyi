extends Node
## 账号认证 HTTP 入口：公钥获取、密码加密、登录/注册/重置/协议接受。
## 返回统一的 {ok, code, status, detail, data, request_sent} 信封。

const HistoryApi = preload("res://src/network/history_api.gd")
const Character = preload("res://src/domain/character.gd")
const PasswordEncryption = preload("res://src/platform/password_encryption.gd")
const Transport = preload("res://src/network/http_transport.gd")
const Defaults = preload("res://src/network/network_defaults.gd")
const ServerAddress = preload("res://src/domain/server_address.gd")
const LogEvents = preload("res://src/logging/log_events.gd")
const Response = preload("res://src/network/account_response.gd")
const Result = preload("res://src/domain/result.gd")

const FIELDS: Dictionary = {
	"login": ["username", "password"],
	"register": ["username", "password", "invite_code"],
	"reset": ["invite_code", "new_username", "new_password"],
	"auto_login": ["username", "token"],
}
const KEY_REQUEST_SENT := "request_sent"
const MAX_KEY_ROTATION_ATTEMPTS := 2

var _identity: HistoryApi
var _security: PasswordEncryption
var _is_busy := false
var _generation := 0
var _transport: Transport


func _init(
	security: PasswordEncryption, timeout: float, logger: RefCounted
) -> void:
	_security = security
	_transport = Transport.new(timeout, Defaults.ACCOUNT_MAX_BODY_BYTES, logger)
	add_child(_transport)
	_identity = HistoryApi.new(timeout, logger)
	add_child(_identity)


func _exit_tree() -> void:
	cancel()


func cancel() -> void:
	_generation += 1
	_transport.cancel()
	_identity.cancel()


static func _failure(
	code: String, status: int = 0, detail: String = ""
) -> Dictionary:
	var result := Result.fail(code, detail)
	result["status"] = status
	result[KEY_REQUEST_SENT] = false
	return result


func request_async(
	operation: String, server: String, fields: Dictionary
) -> Dictionary:
	if _is_busy:
		return _failure("BUSY")
	var base := ServerAddress.normalize(server)
	if base.is_empty() or not is_inside_tree():
		return _failure("INVALID_INPUT")
	if not ServerAddress.allows_insecure(base):
		return _failure("INSECURE_SERVER")
	var prepared := _payload_for(operation, fields)
	if not bool(prepared.get("ok", false)):
		return prepared
	_is_busy = true
	var generation := _generation
	var response: Dictionary = await _perform_async(
		operation, base, prepared.get("data", {}), generation
	)
	_is_busy = false
	if not is_inside_tree():
		return _failure("CANCELLED")
	return response


func probe_server_async(address: String) -> Dictionary:
	if _is_busy:
		return _failure("BUSY")
	var base := ServerAddress.normalize(address)
	if base.is_empty() or not is_inside_tree():
		return _failure("INVALID_INPUT")
	if not ServerAddress.allows_insecure(base):
		return _failure("INSECURE_SERVER")
	_is_busy = true
	var generation := _generation
	var response: Dictionary = await _exchange_async(
		base + "/auth/public_key", HTTPClient.METHOD_GET
	)
	_is_busy = false
	if generation != _generation or not is_inside_tree():
		return _failure("CANCELLED")
	if not bool(response.get("ok", false)):
		if str(response.get("code", "")) in ["TIMEOUT", "CANCELLED"]:
			return response
		return _failure(
			"PUBLIC_KEY_ERROR",
			int(response.get("status", 0)),
			str(response.get("detail", "")),
		)
	var data: Dictionary = response.get("data", {})
	var public_key: Variant = data.get("public_key")
	if not public_key is String or str(public_key).is_empty():
		return _failure(
			"PUBLIC_KEY_ERROR",
			int(response.get("status", 0)),
			"public_key missing from response",
		)
	var success := Result.ok({"server": base})
	success["status"] = int(response.get("status", 0))
	return success


func accept_agreement_async(
	server: String, version: String, credential: Dictionary
) -> Dictionary:
	var prepared := _prepare_agreement_accept(server, version, credential)
	if not bool(prepared.get("ok", false)):
		return prepared
	var prepared_data: Dictionary = prepared.get("data", {})
	var base: String = prepared_data["base"]
	var kind: String = prepared_data["kind"]
	_is_busy = true
	var generation := _generation
	var response := await _accept_with_rotation_async(
		base, version, kind, credential, prepared_data["payload"], generation
	)
	_is_busy = false
	if not is_inside_tree():
		return _failure("CANCELLED")
	return response


func _prepare_agreement_accept(
	server: String, version: String, credential: Dictionary
) -> Dictionary:
	if _is_busy:
		return _failure("BUSY")
	var base := ServerAddress.normalize(server)
	if base.is_empty() or version.is_empty() or not is_inside_tree():
		return _failure("INVALID_INPUT")
	if not ServerAddress.allows_insecure(base):
		return _failure("INSECURE_SERVER")
	var kind := str(credential.get("kind", ""))
	if kind not in ["password", "auto_login"]:
		return _failure("INVALID_INPUT")
	var prepared := _payload_for(
		"login" if kind == "password" else "auto_login", credential
	)
	if not bool(prepared.get("ok", false)):
		return _failure("INVALID_INPUT")
	var success := Result.ok({
		"base": base, "kind": kind, "payload": prepared.get("data", {})
	})
	success[KEY_REQUEST_SENT] = false
	return success


func _accept_with_rotation_async(
	base: String,
	version: String,
	kind: String,
	credential: Dictionary,
	payload: Dictionary,
	generation: int
) -> Dictionary:
	var attempts := MAX_KEY_ROTATION_ATTEMPTS if kind == "password" else 1
	var response := _failure("INVALID_RESPONSE")
	for attempt in attempts:
		var attempt_payload: Dictionary = (
			payload
			if attempt == 0
			else _payload_for(
				"login" if kind == "password" else "auto_login", credential
			).get("data", {})
		)
		response = await _accept_async(
			base, version, kind, attempt_payload, generation
		)
		if (
			str(response.get("code", "")) != "PASSWORD_DECRYPT_FAILED"
			or attempt == attempts - 1
		):
			break
	return response


func _payload_for(operation: String, fields: Dictionary) -> Dictionary:
	if not FIELDS.has(operation):
		return _failure("INVALID_INPUT")
	var payload: Dictionary = {}
	var required: Array[String] = []
	var raw_required: Variant = FIELDS.get(operation, [])
	if raw_required is Array:
		required.assign(raw_required)
	for field in required:
		var value: Variant = fields.get(field)
		if not value is String or str(value).is_empty():
			return _failure("INVALID_INPUT")
		payload[field] = value
	if operation == "register":
		for field in [
			"registration_request_id", "agreement_version", "accepted",
		]:
			if fields.has(field):
				payload[field] = fields[field]
	var success := Result.ok(payload)
	success["status"] = 0
	return success


func _perform_async(
	operation: String,
	base: String,
	payload: Dictionary,
	generation: int
) -> Dictionary:
	# 每次都从原明文重新构造密文。换钥重试保留同一个 registration_request_id。
	var attempts := (
		MAX_KEY_ROTATION_ATTEMPTS if operation == "register" else 1
	)
	for attempt in attempts:
		var response: Dictionary = await _perform_once_async(
			operation, base, payload.duplicate(true), generation
		)
		if (
			str(response.get("code", "")) != "PASSWORD_DECRYPT_FAILED"
			or attempt == attempts - 1
		):
			return response
	return _failure("INVALID_RESPONSE")


func _perform_once_async(
	operation: String,
	base: String,
	payload: Dictionary,
	generation: int
) -> Dictionary:
	if operation != "auto_login":
		var prepared: Dictionary = await _encrypt_payload_async(
			operation, base, payload, generation
		)
		if not bool(prepared.get("ok", false)):
			return prepared
	var endpoint := "reset_account" if operation == "reset" else operation
	var response: Dictionary = await _exchange_async(
		base + "/auth/" + endpoint, HTTPClient.METHOD_POST, payload
	)
	if generation != _generation:
		response = _failure("CANCELLED")
		response[KEY_REQUEST_SENT] = true
	if not bool(response.get("ok", false)):
		return response
	var validated := _validated_response(operation, response)
	if validated.ok and operation in ["login", "auto_login"]:
		return await _resolve_identity_async(base, payload.username, validated, generation)
	return validated


# 登录协议的 user_id 是用户名。历史接口按消息令牌返回真正的账号标识，
# 必须在打开本地数据库、头像和模型配置之前确认，避免同名账号复用目录。
func _resolve_identity_async(base: String, username: String, login: Dictionary, generation: int) -> Dictionary:
	var state := await _identity.fetch_state_async({
		"server": base, "username": username, "message_token": login.data.message_token,
	})
	if generation != _generation or not is_inside_tree():
		return _failure("CANCELLED")
	if not state.ok:
		state[KEY_REQUEST_SENT] = true
		return state
	var identity: Variant = state.data.get("user_id")
	if not identity is String or identity.strip_edges().is_empty() or state.data.get("character_id") != Character.DEFAULT_ID:
		var invalid := _failure("INVALID_RESPONSE", 200, "invalid history identity")
		invalid[KEY_REQUEST_SENT] = true
		return invalid
	login.data["user_id"] = identity
	return login


func _accept_async(
	base: String,
	version: String,
	kind: String,
	payload: Dictionary,
	generation: int
) -> Dictionary:
	if kind == "password":
		var prepared: Dictionary = await _encrypt_payload_async(
			"login", base, payload, generation
		)
		if not bool(prepared.get("ok", false)):
			return prepared
	payload["kind"] = kind
	var response: Dictionary = await _exchange_async(
		base + "/auth/agreement/accept",
		HTTPClient.METHOD_POST,
		{
			"agreement_version": version,
			"accepted": true,
			"credential": payload,
		},
	)
	if generation != _generation:
		return _failure("CANCELLED")
	if bool(response.get("ok", false)):
		var data: Dictionary = response.get("data", {})
		var accepted_at: Variant = data.get("accepted_at")
		if (
			data.get("agreement_version") != version
			or not accepted_at is String
			or str(accepted_at).is_empty()
		):
			return _failure(
				"INVALID_RESPONSE", int(response.get("status", 0))
			)
	return response


func _exchange_async(
	url: String, method: int, payload: Dictionary = {}
) -> Dictionary:
	var response: Dictionary = await _transport.send_async(
		url,
		method,
		PackedStringArray(["Content-Type: application/json"]),
		JSON.stringify(payload) if method == HTTPClient.METHOD_POST else "",
		_decode,
	)
	response[KEY_REQUEST_SENT] = (
		method == HTTPClient.METHOD_POST
		and bool(response.get(KEY_REQUEST_SENT, false))
	)
	return response


func _decode(
	result: int, status: int, _headers: PackedStringArray, body: PackedByteArray
) -> Dictionary:
	var response := Response.decode(result, status, body)
	if result != HTTPRequest.RESULT_SUCCESS:
		response["detail"] = LogEvents.get_http_result_name(result)
	return response


func _encrypt_payload_async(
	operation: String,
	base: String,
	payload: Dictionary,
	generation: int
) -> Dictionary:
	var public_key: Dictionary = await _exchange_async(
		base + "/auth/public_key", HTTPClient.METHOD_GET
	)
	if generation != _generation:
		return _failure("CANCELLED")
	if not bool(public_key.get("ok", false)):
		if str(public_key.get("code", "")) in ["TIMEOUT", "CANCELLED"]:
			return public_key
		return _failure(
			"PUBLIC_KEY_ERROR",
			int(public_key.get("status", 0)),
			str(public_key.get("detail", "")),
		)
	var key_data: Dictionary = public_key.get("data", {})
	var key: Variant = key_data.get("public_key")
	if not key is String or str(key).is_empty():
		return _failure(
			"PUBLIC_KEY_ERROR",
			int(public_key.get("status", 0)),
			"public_key missing from response",
		)
	var password_field := "new_password" if operation == "reset" else "password"
	var encrypted: Dictionary = _security.encrypt_password(
		str(key), str(payload.get(password_field, ""))
	)
	payload[password_field] = ""
	if not bool(encrypted.get("ok", false)):
		return _failure(
			str(encrypted.get("code", PasswordEncryption.ERROR_CODE)),
			0,
			str(encrypted.get("detail", "password encryption failed")),
		)
	payload[password_field] = Marshalls.raw_to_base64(
		encrypted.get("data", PackedByteArray())
	)
	return {"ok": true}


func _validated_response(
	operation: String, response: Dictionary
) -> Dictionary:
	var required: Array[String] = [
		"user_id", "login_token", "message_token",
	]
	if operation == "register":
		required = ["message", "user_id"]
	elif operation == "reset":
		required = ["message", "username"]
	var source: Dictionary = response.get("data", {})
	var data: Dictionary = {}
	for field in required:
		var value: Variant = source.get(field)
		if not value is String or str(value).is_empty():
			var invalid := _failure(
				"INVALID_RESPONSE", int(response.get("status", 0))
			)
			invalid[KEY_REQUEST_SENT] = true
			return invalid
		data[field] = value
	var success := Result.ok(data)
	success["status"] = int(response.get("status", 0))
	success[KEY_REQUEST_SENT] = bool(response.get(KEY_REQUEST_SENT, false))
	success["trace_id"] = str(response.get("trace_id", ""))
	success["duration_ms"] = int(response.get("duration_ms", 0))
	return success
