extends "res://tests/support/test_harness.gd"

const AccountApi = preload("res://src/network/account_api.gd")
const Encryption = preload("res://src/platform/windows_password_encryption.gd")

var _base: String = ""
var _api: AccountApi


func _run_all() -> void:
	_base = OS.get_environment("GODOT_TEST_SERVER")
	if not _base.begins_with("http://127.0.0.1:"):
		_fail("missing loopback fixture address")
		return
	var security: Encryption = Encryption.new()
	_check(security.is_available(), "production WindowsSecurity RSA adapter available")
	_api = AccountApi.new(security, 3.0, null)
	root.add_child(_api)
	await _control("reset")
	var result: Dictionary = await _login("tester", "fixture-password")
	_eq(result.get("ok", false), true, "RSA login accepted")
	_eq(result.get("status", 0), 200, "login HTTP status")
	_eq(result.get("request_sent", false), true, "encrypted request sent")
	var data: Dictionary = result.get("data", {})
	_eq(data.get("user_id", ""), "fixture-user", "login resolves stable history identity before opening caches")
	_eq(data.get("login_token", ""), "fixture-login-token", "login token")
	_eq(data.get("message_token", ""), "fixture-message-token", "message token")
	for credentials: Dictionary in [
		{"username": "tester", "password": "incorrect"},
		{"username": "missing-user", "password": "fixture-password"},
	]:
		result = await _api.request_async("login", _base, credentials)
		_eq(result.get("ok", true), false, "invalid credentials denied")
		_eq(result.get("code", ""), "AUTH_REJECTED", "business error decoded")
		_eq(result.get("status", 0), 401, "business error HTTP status")
		_eq(result.get("detail", ""), "账号或密码错误", "Unicode business error")
	await _control("config", {"password": "密碼🌍 é 空格"})
	result = await _login("tester", "密碼🌍 é 空格")
	_eq(result.get("ok", false), true, "Unicode password survives production RSA path")
	await _rotation()
	await _check_login_scope()
	await _control("reset")
	_api.queue_free()
	await _frames(2)


func _check_login_scope() -> void:
	await _control("reset")
	var saved := {"username": "tester", "token": "fixture-login-token"}
	var result := await _api.request_async("auto_login", _base, saved)
	_check(result.ok, "automatic login resolves account")
	_eq(result.get("data", {}).get("user_id"), "fixture-user", "automatic login shares the same cache")
	await _control("config", {"user_id": ""})
	result = await _api.request_async("auto_login", _base, saved)
	_check(not result.ok, "missing stable identity must not open a username cache")


func _rotation() -> void:
	await _control("reset")
	await _control("config", {"rotate_once": true})
	var result: Dictionary = await _api.request_async("register", _base, {
		"username": "tester", "password": "fixture-password", "invite_code": "fixture-invite",
	})
	_eq(result.get("ok", false), true, "registration refreshes rotated key")
	var state: Dictionary = await _control("state")
	var counters: Dictionary = state.get("counters", {})
	_eq(counters.get("auth_requests", 0), 2, "rotation makes exactly two encrypted attempts")
	_eq(counters.get("public_keys", 0), 2, "rotation fetches fresh public key")
	await _control("reset")
	await _control("config", {"accept_key_id": "fixture-key-2"})
	result = await _api.request_async("register", _base, {
		"username": "tester", "password": "fixture-password", "invite_code": "fixture-invite",
	})
	_eq(result.get("ok", true), false, "persistent key mismatch fails")
	_eq(result.get("code", ""), "PASSWORD_DECRYPT_FAILED", "decrypt error preserved")
	state = await _control("state")
	counters = state.get("counters", {})
	_eq(counters.get("auth_requests", 0), 2, "persistent decrypt failure retries only once")
	_eq(counters.get("public_keys", 0), 2, "persistent mismatch fetches only twice")


func _login(username: String, password: String) -> Dictionary:
	return await _api.request_async("login", _base, {"username": username, "password": password})


func _control(action: String, payload: Dictionary = {}) -> Dictionary:
	var http: HTTPRequest = HTTPRequest.new()
	http.timeout = 3.0
	root.add_child(http)
	var method: int = HTTPClient.METHOD_GET if action == "state" else HTTPClient.METHOD_POST
	var error: Error = http.request(_base + "/__fixture__/" + action,
		PackedStringArray(["Content-Type: application/json"]), method, JSON.stringify(payload))
	_eq(error, OK, "fixture control starts")
	var result: Dictionary = {}
	if error == OK:
		var response: Array[Variant] = await http.request_completed
		_eq(response[0], HTTPRequest.RESULT_SUCCESS, "fixture control completes")
		_eq(response[1], 200, "fixture control HTTP status")
		var parser: JSON = JSON.new()
		_eq(parser.parse((response[3] as PackedByteArray).get_string_from_utf8()), OK, "fixture JSON")
		if parser.data is Dictionary:
			result = parser.data
	http.queue_free()
	return result
