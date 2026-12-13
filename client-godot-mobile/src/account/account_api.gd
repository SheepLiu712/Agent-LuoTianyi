extends Node
## Login-only HTTP flow: fetch the rotating public key, encrypt the password,
## submit credentials, validate the token envelope. Passwords and tokens stay in
## memory and are never included in errors or logs.

const Defaults = preload("res://src/network/network_defaults.gd")
const PasswordEncryption = preload("res://src/account/password_encryption.gd")

const PUBLIC_KEY_PATH := "/auth/public_key"
const LOGIN_PATH := "/auth/login"
const REQUIRED_LOGIN_FIELDS := ["user_id", "login_token", "message_token"]

var _http: Node
var _encryptor: Variant


func setup(http_client: Node, encryptor: Variant = null) -> void:
	_http = http_client
	_encryptor = encryptor if encryptor != null else PasswordEncryption.new()


func login(server_address: String, username: String, password: String) -> Dictionary:
	var account := username.strip_edges()
	if account.is_empty() or password.is_empty():
		return _failure("INVALID_INPUT", "请输入用户名和密码")
	if _http == null:
		return _failure("INTERNAL_ERROR", "网络组件未初始化")
	return await _login_with_key(server_address, account, password)


func _login_with_key(server_address: String, account: String, password: String) -> Dictionary:
	var key_result := await _fetch_public_key(server_address)
	if not bool(key_result.get("ok", false)):
		return key_result
	if _encryptor == null:
		return _failure("ENCRYPTION_UNAVAILABLE", "当前平台不支持密码加密")
	var encrypted: Dictionary = _encryptor.encrypt_password(
		str(key_result.get("public_key", "")), password
	)
	if not bool(encrypted.get("ok", false)):
		return _failure(
			str(encrypted.get("code", "ENCRYPTION_ERROR")),
			str(encrypted.get("detail", "密码加密失败"))
		)
	return await _submit_login(server_address, account, encrypted)


func _submit_login(server_address: String, account: String, encrypted: Dictionary) -> Dictionary:
	var payload := {
		"username": account,
		"password": Marshalls.raw_to_base64(encrypted.get("data", PackedByteArray())),
	}
	var response: Dictionary = await _http.request_json(
		server_address, LOGIN_PATH, HTTPClient.METHOD_POST, payload
	)
	# Drop the encrypted copy immediately; the payload dictionary is not reused.
	payload.erase("password")
	if not bool(response.get("ok", false)):
		return _failure(
			str(response.get("code", "LOGIN_FAILED")),
			_auth_detail(response),
			int(response.get("status", 0))
		)
	return _decode_login(response)


func _fetch_public_key(server_address: String) -> Dictionary:
	var key_response: Dictionary = await _http.request_json(
		server_address, PUBLIC_KEY_PATH, HTTPClient.METHOD_GET
	)
	if not bool(key_response.get("ok", false)):
		if str(key_response.get("code", "")) in ["TIMEOUT", "CANCELLED"]:
			return key_response
		return _failure(
			"PUBLIC_KEY_ERROR",
			str(key_response.get("detail", "获取服务器公钥失败")),
			int(key_response.get("status", 0))
		)
	var key_data: Dictionary = key_response.get("data", {})
	var public_key: Variant = key_data.get("public_key")
	if not public_key is String or str(public_key).is_empty():
		return _failure("PUBLIC_KEY_ERROR", "服务器公钥缺失", int(key_response.get("status", 0)))
	return {"ok": true, "public_key": str(public_key)}


func _decode_login(response: Dictionary) -> Dictionary:
	var source: Dictionary = response.get("data", {})
	var data := {}
	for field in REQUIRED_LOGIN_FIELDS:
		var value: Variant = source.get(field)
		if not value is String or str(value).is_empty():
			return _failure(
				"INVALID_RESPONSE", "登录响应缺少必要字段", int(response.get("status", 0))
			)
		data[field] = str(value)
	return {
		"ok": true,
		"code": "",
		"status": int(response.get("status", 200)),
		"detail": "",
		"data": data,
	}


func _auth_detail(response: Dictionary) -> String:
	var detail := str(response.get("detail", ""))
	if str(response.get("code", "")) == "AUTH_REJECTED" and detail.is_empty():
		return "用户名或密码错误"
	return detail


func _failure(code: String, detail: String, status: int = 0) -> Dictionary:
	return {"ok": false, "code": code, "status": status, "detail": detail, "data": {}}
