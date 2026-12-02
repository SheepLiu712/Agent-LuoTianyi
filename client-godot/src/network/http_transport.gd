extends Node
## Shared HTTP lifecycle; callers supply business response decoders.
signal _done(response: Dictionary)
const Schema = preload("res://src/logging/log_schema.gd")
const Events = preload("res://src/logging/log_events.gd")
const Defaults = preload("res://src/network/network_defaults.gd")
const ServerAddress = preload("res://src/domain/server_address.gd")
var _http: HTTPRequest
var _timeout_seconds: float
var _max_body_bytes: int
var _logger: RefCounted

func _init(timeout_seconds: float, max_body_bytes: int, logger: RefCounted) -> void:
	_timeout_seconds = maxf(timeout_seconds, 0.05)
	_max_body_bytes = max_body_bytes
	_logger = logger

func is_busy() -> bool:
	return _http != null

func send(url: String, method: int, headers: PackedStringArray, body: String,
		decoder: Callable, max_body_bytes: int = -1) -> Dictionary:
	var started := Time.get_ticks_usec()
	var trace_id := Schema.new_trace_id("req")
	var rejection := _rejection(url)
	if not rejection.is_empty():
		return _finish(_failure(rejection), url, method, started, trace_id)
	var http := HTTPRequest.new()
	_http = http
	http.timeout = Defaults.effective_timeout_seconds(_timeout_seconds)
	http.max_redirects = 0
	http.body_size_limit = _max_body_bytes if max_body_bytes < 0 else max_body_bytes
	http.set_tls_options(TLSOptions.client())
	add_child(http)
	http.request_completed.connect(func(result: int, status: int, response_headers: PackedStringArray, bytes: PackedByteArray):
		if _http != http:
			return
		var response: Dictionary = decoder.call(result, status, response_headers, bytes)
		response.bytes = bytes.size()
		_done.emit(response))
	var error := http.request(url, headers, method, body)
	var response: Dictionary
	if error != OK:
		response = _failure("NETWORK_ERROR", Events.request_error_detail(error))
	else:
		response = await _done
	if _http == http:
		_http = null
	if is_instance_valid(http):
		http.queue_free()
	response.request_sent = error == OK
	return _finish(response, url, method, started, trace_id)

func _rejection(url: String) -> String:
	if not _allowed_url(url):
		return "INSECURE_SERVER"
	if _http != null:
		return "BUSY"
	return "" if is_inside_tree() else "CANCELLED"

static func _allowed_url(url: String) -> bool:
	var scheme_end := url.find("://")
	if scheme_end < 0:
		return false
	var scheme := url.left(scheme_end).to_lower()
	if scheme == "https":
		return true
	if scheme != "http":
		return false
	var path_start := url.find("/", scheme_end + 3)
	return ServerAddress.is_loopback(url.left(path_start if path_start >= 0 else url.length()))

func _finish(response: Dictionary, url: String, method: int, started: int, trace_id: String) -> Dictionary:
	response.trace_id = trace_id
	response.duration_ms = int((Time.get_ticks_usec() - started) / 1000)
	if _logger != null:
		Events.http(_logger, response, int(response.get("status", 0)), int(response.get("bytes", 0)),
			started, trace_id, Schema.get_route_for(url), Events.method_name(method), Schema.get_origin_for(url))
	return response

func cancel() -> void:
	if _http == null:
		return
	var http := _http
	# Disconnect before cancellation; the resumed sender owns cleanup.
	for connection in http.request_completed.get_connections():
		http.request_completed.disconnect(connection.callable)
	http.cancel_request()
	_done.emit(_failure("CANCELLED"))

func _exit_tree() -> void:
	cancel()

static func _failure(code: String, detail: String = "") -> Dictionary:
	return {"ok": false, "code": code, "status": 0, "detail": detail, "data": {}, "request_sent": false}
