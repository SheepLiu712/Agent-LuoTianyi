extends Node
## 单请求 HTTP 生命周期：TLS、重定向、body 上限、超时与统一日志。
## 业务响应解码由调用方传入的 Callable 负责。

const LogSchema = preload("res://src/logging/log_schema.gd")
const LogEvents = preload("res://src/logging/log_events.gd")
const Defaults = preload("res://src/network/network_defaults.gd")
const ServerAddress = preload("res://src/domain/server_address.gd")
const Result = preload("res://src/domain/result.gd")

const USE_DEFAULT_BODY_LIMIT := -1
const TLS_HANDSHAKE_RESULT := "RESULT_TLS_HANDSHAKE_ERROR"

signal request_completed(response: Dictionary)

var _http: HTTPRequest
var _timeout_seconds: float
var _max_body_bytes: int
var _logger: RefCounted


func _init(
	timeout_seconds: float, max_body_bytes: int, logger: RefCounted
) -> void:
	_timeout_seconds = maxf(timeout_seconds, 0.05)
	_max_body_bytes = max_body_bytes
	_logger = logger


func is_busy() -> bool:
	return _http != null


func send_async(
	url: String,
	method: int,
	headers: PackedStringArray,
	body: String,
	decoder: Callable,
	max_body_bytes: int = USE_DEFAULT_BODY_LIMIT
) -> Dictionary:
	var started := Time.get_ticks_usec()
	var trace_id := LogSchema.new_trace_id("req")
	var rejection := _rejection(url)
	if not rejection.is_empty():
		return _finish(_failure(rejection), url, method, started, trace_id)
	var http := HTTPRequest.new()
	_http = http
	http.timeout = Defaults.effective_timeout_seconds(_timeout_seconds)
	http.max_redirects = 0
	http.body_size_limit = (
		_max_body_bytes
		if max_body_bytes == USE_DEFAULT_BODY_LIMIT
		else max_body_bytes
	)
	http.set_tls_options(TLSOptions.client())
	add_child(http)
	http.request_completed.connect(
		func(
			result: int,
			status: int,
			response_headers: PackedStringArray,
			bytes: PackedByteArray
		) -> void:
			if _http != http:
				return
			var response: Dictionary = decoder.call(
				result, status, response_headers, bytes
			)
			response["bytes"] = bytes.size()
			request_completed.emit(response)
	)
	var error := http.request(url, headers, method, body)
	var response: Dictionary
	if error != OK:
		response = _failure(
			"NETWORK_ERROR", LogEvents.describe_request_error(error)
		)
	else:
		response = await request_completed
	if _http == http:
		_http = null
	if is_instance_valid(http):
		http.queue_free()
	response["request_sent"] = error == OK
	return _finish(response, url, method, started, trace_id)


func _rejection(url: String) -> String:
	if not _allowed_url(url):
		return "INSECURE_SERVER"
	if _http != null:
		return "BUSY"
	return "" if is_inside_tree() else "CANCELLED"


static func _allowed_url(url: String) -> bool:
	var origin := url
	var query := origin.find("?")
	if query >= 0:
		origin = origin.left(query)
	var fragment := origin.find("#")
	if fragment >= 0:
		origin = origin.left(fragment)
	return ServerAddress.allows_insecure(origin)


## 幂等请求的偶发 TLS 握手失败：由调用方决定是否延迟重试一次。
static func is_tls_handshake_failure(response: Dictionary) -> bool:
	return (
		str(response.get("code", "")) == "NETWORK_ERROR"
		and str(response.get("detail", "")) == TLS_HANDSHAKE_RESULT
	)


func _finish(
	response: Dictionary, url: String, method: int, started: int, trace_id: String
) -> Dictionary:
	response["trace_id"] = trace_id
	response["duration_ms"] = int(
		(Time.get_ticks_usec() - started) / 1000.0
	)
	if _logger != null:
		LogEvents.record_http_request(
			_logger,
			response,
			int(response.get("status", 0)),
			int(response.get("bytes", 0)),
			started,
			trace_id,
			LogSchema.get_route_for(url),
			LogEvents.get_http_method_name(method),
			LogSchema.get_origin_for(url),
		)
	return response


func cancel() -> void:
	if _http == null:
		return
	var http := _http
	# 先断开 HTTPRequest 信号；恢复后的 sender 负责清理。
	for connection in http.request_completed.get_connections():
		http.request_completed.disconnect(connection.callable)
	http.cancel_request()
	request_completed.emit(_failure("CANCELLED"))


func _exit_tree() -> void:
	cancel()


static func _failure(code: String, detail: String = "") -> Dictionary:
	var result := Result.fail(code, detail)
	result["status"] = 0
	result["request_sent"] = false
	return result
