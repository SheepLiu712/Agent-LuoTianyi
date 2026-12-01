extends Node
## 历史页 HTTP 客户端：一次只允许一个在途请求。
## 只负责「发请求 / 识别失败类别 / 解析响应」三件事，
## 分页、重试与边界判定都在会话层，避免这里再长出一套状态机。

const ServerAddress = preload("res://src/domain/server_address.gd")
const Schema = preload("res://src/storage/log_schema.gd")
const Events = preload("res://src/storage/log_events.gd")

## 每批 30 条：与分页口径一致，避免「首屏拉 50 条」的隐性放大。
const DEFAULT_COUNT := 30
const MAX_COUNT := 200
const MAX_BODY_BYTES := 8 * 1024 * 1024

signal _completed(response: Dictionary)

var _http: HTTPRequest
var _timeout: float
var _logger: RefCounted
var _started := 0
var _trace_id := ""
var _endpoint := "/history"


func _init(timeout: float = 15.0, logger: RefCounted = null) -> void:
	_timeout = timeout
	_logger = logger


func fetch_state(session: Dictionary) -> Dictionary:
	if not _valid_credentials(session):
		return _failure("INVALID_INPUT")
	var character := _text(session, "character_id")
	if character.is_empty():
		character = "luotianyi"
	return await _fetch(session, _server(session) + "/history/state?character_id=" + character.uri_encode(), "/history/state")


func fetch_page(session: Dictionary, after_index: int, through_index: int, count: int = DEFAULT_COUNT, direction: String = "desc") -> Dictionary:
	if not _valid_request(session, after_index, through_index, count, direction):
		return _failure("INVALID_INPUT")
	return await _fetch(session, _url(session, after_index, through_index, count, direction), "/history")


func _fetch(session: Dictionary, url: String, endpoint: String) -> Dictionary:
	var started := Time.get_ticks_usec()
	var trace_id := Schema.new_trace_id("req")
	if _http != null:
		return _log_and_return(_failure("BUSY"), 0, 0, started, trace_id)
	_started = started
	_trace_id = trace_id
	_endpoint = endpoint
	var http := _open()
	http.request_completed.connect(_on_completed.bind(http))
	var error := http.request(url, _headers(session), HTTPClient.METHOD_GET)
	if error != OK:
		_release(http)
		return _log_and_return(_failure("NETWORK_ERROR", 0, Events.request_error_detail(error)), 0, 0, started, trace_id)
	var response: Dictionary = await _completed
	_release(http)
	response.trace_id = trace_id
	response.duration_ms = int((Time.get_ticks_usec() - started) / 1000)
	return response


func cancel() -> void:
	if _http == null:
		return
	_http.cancel_request()
	var response := _failure("CANCELLED")
	Events.http(_logger, response, 0, 0, _started, _trace_id, _endpoint, "GET")
	_completed.emit(response)


func _exit_tree() -> void:
	cancel()


func _open() -> HTTPRequest:
	var http := HTTPRequest.new()
	http.timeout = _timeout
	http.max_redirects = 0
	http.body_size_limit = MAX_BODY_BYTES
	_http = http
	add_child(http)
	return http


func _release(http: HTTPRequest) -> void:
	if _http == http:
		_http = null
	if is_instance_valid(http):
		http.queue_free()


func _on_completed(result: int, status: int, _headers: PackedStringArray, body: PackedByteArray, http: HTTPRequest) -> void:
	# 旧请求的回调必须被身份识别掉，不能覆盖当前请求的结果。
	if _http != http:
		return
	var response := _response(result, status, body)
	response.bytes = body.size()
	Events.http(_logger, response, status, body.size(), _started, _trace_id, _endpoint, "GET")
	_completed.emit(response)


func _response(result: int, status: int, body: PackedByteArray) -> Dictionary:
	if result != HTTPRequest.RESULT_SUCCESS:
		return _transport_failure(result, status)
	if status != 200:
		return _http_failure(status, body)
	return _parse(status, body)


func _transport_failure(result: int, status: int) -> Dictionary:
	return _failure("TIMEOUT" if result == HTTPRequest.RESULT_TIMEOUT else "NETWORK_ERROR", status,
		Events.http_result_name(result))


func _http_failure(status: int, body: PackedByteArray) -> Dictionary:
	if status == 401 or status == 403:
		return _failure("AUTH_REJECTED", status, Events.http_failure_detail(body, status))
	if status == 409:
		return _failure("HISTORY_EPOCH_MISMATCH", status, Events.http_failure_detail(body, status))
	return _failure("HTTP_ERROR", status, Events.http_failure_detail(body, status))


func _parse(status: int, body: PackedByteArray) -> Dictionary:
	var parser := JSON.new()
	if parser.parse(body.get_string_from_utf8()) != OK:
		return _failure("INVALID_RESPONSE", status)
	if not parser.data is Dictionary:
		return _failure("INVALID_RESPONSE", status)
	return {"ok": true, "code": "OK", "status": status, "data": parser.data}


func _valid_request(session: Dictionary, after_index: int, through_index: int, count: int, direction: String) -> bool:
	if not _valid_count(count) or after_index < 0 or after_index > through_index or direction not in ["asc", "desc"] or _text(session, "history_epoch").is_empty():
		return false
	return _valid_credentials(session)


func _valid_count(count: int) -> bool:
	return count >= 1 and count <= MAX_COUNT


func _valid_credentials(session: Dictionary) -> bool:
	return not _text(session, "username").is_empty() \
		and not _text(session, "message_token").is_empty() \
		and not _server(session).is_empty() \
		and ServerAddress.allows_insecure(_server(session))


func _url(session: Dictionary, after_index: int, through_index: int, count: int, direction: String) -> String:
	return "%s/history?protocol_version=2&character_id=%s&history_epoch=%s&after_index=%d&through_index=%d&limit=%d&direction=%s" % [
		_server(session), _text(session, "character_id").uri_encode(), _text(session, "history_epoch").uri_encode(), after_index, through_index, count, direction,
	]


func _headers(session: Dictionary) -> PackedStringArray:
	return PackedStringArray(["Authorization: Bearer " + _text(session, "message_token")])


func _server(session: Dictionary) -> String:
	return ServerAddress.normalize(_text(session, "server"))


func _text(session: Dictionary, key: String) -> String:
	var value: Variant = session.get(key)
	return value if value is String else ""


static func _failure(code: String, status: int = 0, detail: String = "") -> Dictionary:
	return {"ok": false, "code": code, "status": status, "detail": detail, "data": {}}

func _log_and_return(response: Dictionary, status: int, bytes: int, started: int, trace_id: String) -> Dictionary:
	Events.http(_logger, response, status, bytes, started, trace_id, _endpoint, "GET")
	response.trace_id = trace_id
	response.duration_ms = int((Time.get_ticks_usec() - started) / 1000)
	return response


static func _valid_index(value: Variant) -> bool:
	return (value is float or value is int) and is_finite(float(value)) and value >= 0 and value == floor(value)
