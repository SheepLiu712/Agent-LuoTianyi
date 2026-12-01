extends Node
signal _done(response: Dictionary)
const Schema = preload("res://src/storage/log_schema.gd")
const Events = preload("res://src/storage/log_events.gd")
const ServerAddress = preload("res://src/domain/server_address.gd")
const HttpErrorBody = preload("res://src/network/http_error_body.gd")
var _http: HTTPRequest
var _timeout: float
var _limit: int
var _logger: RefCounted
func _init(timeout: float = 15.0, limit: int = 8*1024*1024, logger: RefCounted = null) -> void:
	_timeout = timeout
	_limit = limit
	_logger = logger
func send(url: String, method: int, data: Dictionary = {}, headers: PackedStringArray = [],
		expect_json: bool = true) -> Dictionary:
	var started := Time.get_ticks_usec()
	var trace_id := Schema.new_trace_id("req")
	var route := Schema.route_for(url)
	var target := Schema.origin_for(url)
	var method_name := Events.method_name(method)
	if not _allowed_url(url):
		Events.http(_logger, _failure("INSECURE_SERVER"), 0, 0, started, trace_id, route, method_name, target)
		return _failure("INSECURE_SERVER")
	if _http != null:
		Events.http(_logger, _failure("BUSY"), 0, 0, started, trace_id, route, method_name, target)
		return _failure("BUSY")
	if not is_inside_tree():
		Events.http(_logger, _failure("CANCELLED"), 0, 0, started, trace_id, route, method_name, target)
		return _failure("CANCELLED")
	var http := HTTPRequest.new()
	_http = http
	http.timeout = _timeout
	http.max_redirects = 0
	http.body_size_limit = _limit
	add_child(http)
	http.request_completed.connect(func(result,status,_headers,body):
		if _http != http:
			return
		var response: Dictionary
		if result != HTTPRequest.RESULT_SUCCESS:
			response = _failure("TIMEOUT" if result == HTTPRequest.RESULT_TIMEOUT else "NETWORK_ERROR",status,
				Events.http_result_name(result))
		elif status < 200 or status >= 300:
			response = _http_failure(status, body)
		elif not expect_json:
			response = {"ok":true,"code":"OK","status":status,"data":{}}
		else:
			var parser := JSON.new()
			var valid := parser.parse(body.get_string_from_utf8()) == OK and parser.data is Dictionary
			response = {"ok":true,"code":"OK","status":status,"data":parser.data} if valid else _failure("INVALID_RESPONSE",status)
		Events.http(_logger, response, status, body.size(), started, trace_id, route, method_name, target)
		response.trace_id = trace_id
		response.duration_ms = int((Time.get_ticks_usec() - started) / 1000)
		response.bytes = body.size()
		_done.emit(response))
	var request_headers := headers.duplicate()
	request_headers.append("Content-Type: application/json")
	var error := http.request(url,request_headers,method,"" if method == HTTPClient.METHOD_GET else JSON.stringify(data))
	var result: Dictionary
	if error != OK:
		result = _failure("NETWORK_ERROR", 0, Events.request_error_detail(error))
		Events.http(_logger, result, 0, 0, started, trace_id, route, method_name, target)
	else:
		result = await _done
	if _http == http:
		_http = null
	http.queue_free()
	return result
func _allowed_url(url: String) -> bool:
	var scheme_end := url.find("://")
	if scheme_end < 0:
		return false
	var scheme := url.left(scheme_end).to_lower()
	if scheme == "https":
		return true
	if scheme != "http":
		return false
	return ServerAddress.is_loopback(url.left(url.find("/", scheme_end + 3) if url.find("/", scheme_end + 3) >= 0 else url.length()))
func cancel() -> void:
	if _http != null:
		_http.cancel_request()
		_done.emit(_failure("CANCELLED"))
func _exit_tree() -> void:
	cancel()
static func _http_failure(status: int, body: PackedByteArray) -> Dictionary:
	var failure := HttpErrorBody.classify(status, body, "AUTH_REJECTED" if status == 401 else "HTTP_ERROR",
		Events.http_failure_detail(body, status))
	return _failure(failure.code, status, failure.detail)
static func _failure(code: String,status: int = 0,detail: String = "") -> Dictionary:
	return {"ok":false,"code":code,"status":status,"detail":detail,"data":{}}
