extends Node
const Transport = preload("res://src/network/http_transport.gd")
const Events = preload("res://src/logging/log_events.gd")
const HttpErrorBody = preload("res://src/network/http_error_body.gd")
var _transport: Node
func _init(timeout: float, limit: int, logger: RefCounted) -> void:
	_transport = Transport.new(timeout, limit, logger)
	add_child(_transport)
func send(url: String, method: int, data: Dictionary = {}, headers: PackedStringArray = [],
		expect_json: bool = true) -> Dictionary:
	var request_headers := headers.duplicate()
	request_headers.append("Content-Type: application/json")
	return await _transport.send(url, method, request_headers,
		"" if method == HTTPClient.METHOD_GET else JSON.stringify(data), _decode.bind(expect_json))
func _decode(result: int, status: int, _headers: PackedStringArray, body: PackedByteArray,
		expect_json: bool) -> Dictionary:
	if result != HTTPRequest.RESULT_SUCCESS:
		return _failure("TIMEOUT" if result == HTTPRequest.RESULT_TIMEOUT else "NETWORK_ERROR", status,
			Events.http_result_name(result))
	if status < 200 or status >= 300:
		return _http_failure(status, body)
	if not expect_json:
		return {"ok": true, "code": "OK", "status": status, "data": {}}
	var parser := JSON.new()
	var valid := parser.parse(body.get_string_from_utf8()) == OK and parser.data is Dictionary
	return {"ok": true, "code": "OK", "status": status, "data": parser.data} if valid else _failure("INVALID_RESPONSE", status)
func cancel() -> void:
	_transport.cancel()
func _exit_tree() -> void:
	cancel()
static func _http_failure(status: int, body: PackedByteArray) -> Dictionary:
	var failure := HttpErrorBody.classify(status, body, "AUTH_REJECTED" if status == 401 else "HTTP_ERROR",
		Events.http_failure_detail(body, status))
	return _failure(failure.code, status, failure.detail)
static func _failure(code: String,status: int = 0,detail: String = "") -> Dictionary:
	return {"ok":false,"code":code,"status":status,"detail":detail,"data":{}}
