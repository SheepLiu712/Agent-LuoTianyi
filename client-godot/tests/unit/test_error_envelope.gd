extends "res://tests/support/test_harness.gd"

const HttpBody = preload("res://src/network/http_error_body.gd")
const Account = preload("res://src/network/account_response.gd")


func _run_all() -> void:
	var body: PackedByteArray = JSON.stringify({"detail": {
		"code": "SYSTEM_RUNTIME_NOT_READY", "message": "warming up",
	}}).to_utf8_buffer()
	_eq(HttpBody.classify(503, body, "HTTP_ERROR", "fallback"),
		{"code": "SYSTEM_RUNTIME_NOT_READY", "detail": "warming up"}, "503 uses nested detail")
	_eq(HttpBody.classify(500, body, "HTTP_ERROR", "fallback"),
		{"code": "HTTP_ERROR", "detail": "fallback"}, "non-503 preserves fallback")
	_eq(HttpBody.classify(503, "<html>proxy</html>".to_utf8_buffer(), "HTTP_ERROR", "fallback"),
		{"code": "HTTP_ERROR", "detail": "fallback"}, "invalid JSON preserves fallback")
	var long_body: PackedByteArray = JSON.stringify({"detail": {
		"code": "E", "message": "测".repeat(300),
	}}).to_utf8_buffer()
	_eq(HttpBody.classify(503, long_body, "F", "f").get("detail", ""),
		"测".repeat(256), "message truncates at 256 characters")
	_eq(Account.decode(HTTPRequest.RESULT_TIMEOUT, 0, body).get("code", ""), "TIMEOUT", "timeout envelope")
	_eq(Account.decode(HTTPRequest.RESULT_CANT_CONNECT, 0, body).get("code", ""),
		"NETWORK_ERROR", "connection failure envelope")
	for invalid: String in ["not-json", "[]", "null"]:
		var decoded: Dictionary = Account.decode(HTTPRequest.RESULT_SUCCESS, 200, invalid.to_utf8_buffer())
		_eq(decoded.get("code", ""), "INVALID_RESPONSE", "200 must contain an object")
		_eq(decoded.get("ok", true), false, "invalid response fails")
	var success: Dictionary = Account.decode(HTTPRequest.RESULT_SUCCESS, 200, '{"a":1}'.to_utf8_buffer())
	_eq(success.get("ok", false), true, "200 object succeeds")
	_eq(success.get("data", {}), {"a": 1.0}, "success payload retained")
	_eq(success.get("status", 0), 200, "success status retained")
	var rejected: Dictionary = Account.decode(HTTPRequest.RESULT_SUCCESS, 401, JSON.stringify({
		"password": "secret-value", "token": "private-token", "detail": [{
			"type": "invalid", "msg": "bad", "loc": ["body", "name", 2, {"secret": "x"}],
			"secret": "hidden", "input": "credential",
		}],
	}).to_utf8_buffer())
	_eq(rejected.get("code", ""), "AUTH_REJECTED", "401 has safe default code")
	_eq(rejected.get("status", 0), 401, "401 status retained")
	_eq(rejected.get("data", {}), {"detail": [{"type": "invalid", "msg": "bad", "loc": ["body", "name", 2.0]}]},
		"401 strips credentials, input, secrets and non-scalar locations")
