extends Node
## JSON HTTP 请求包装：委托 http_transport，统一 Content-Type、2xx 解析与错误体分类。

const Transport = preload("res://src/network/http_transport.gd")
const LogEvents = preload("res://src/logging/log_events.gd")
const HttpErrorBody = preload("res://src/network/http_error_body.gd")
const Result = preload("res://src/domain/result.gd")

const TLS_RETRY_DELAY_SECONDS := 0.3

var _transport: Transport
var _timeout := 0.0
var _limit := 0
var _logger: RefCounted


func _init(timeout: float, limit: int, logger: RefCounted) -> void:
	_timeout = timeout
	_limit = limit
	_logger = logger


func _ready() -> void:
	_ensure_transport()


func send_async(
	url: String,
	method: int,
	data: Dictionary = {},
	headers: PackedStringArray = PackedStringArray(),
	expect_json: bool = true
) -> Dictionary:
	_ensure_transport()
	var request_headers := headers.duplicate()
	request_headers.append("Content-Type: application/json")
	var body := "" if method == HTTPClient.METHOD_GET else JSON.stringify(data)
	return await _transport.send_async(
		url, method, request_headers, body, _decode.bind(expect_json)
	)


## 只用于幂等读取：首次 TLS 握手失败时延迟重试一次。
func send_idempotent_async(
	url: String,
	method: int,
	data: Dictionary = {},
	headers: PackedStringArray = PackedStringArray(),
	expect_json: bool = true
) -> Dictionary:
	var result: Dictionary = await send_async(
		url, method, data, headers, expect_json
	)
	if not Transport.is_tls_handshake_failure(result):
		return result
	var tree := get_tree()
	if tree != null:
		await tree.create_timer(TLS_RETRY_DELAY_SECONDS).timeout
	return await send_async(url, method, data, headers, expect_json)


func cancel() -> void:
	if _transport != null:
		_transport.cancel()


func _exit_tree() -> void:
	cancel()


func _ensure_transport() -> void:
	if _transport != null:
		return
	_transport = Transport.new(_timeout, _limit, _logger)
	add_child(_transport)


func _decode(
	result: int,
	status: int,
	_headers: PackedStringArray,
	body: PackedByteArray,
	expect_json: bool
) -> Dictionary:
	if result != HTTPRequest.RESULT_SUCCESS:
		var failed := _failure(
			"TIMEOUT" if result == HTTPRequest.RESULT_TIMEOUT else "NETWORK_ERROR",
			status,
			LogEvents.get_http_result_name(result),
		)
		failed["http_result"] = result
		return failed
	if status < 200 or status >= 300:
		var http_failed := _http_failure(status, body)
		http_failed["http_result"] = result
		return http_failed
	if not expect_json:
		var plain := _success(status)
		plain["http_result"] = result
		return plain
	var parser := JSON.new()
	var valid := (
		parser.parse(body.get_string_from_utf8()) == OK
		and parser.data is Dictionary
	)
	if not valid:
		var invalid := _failure("INVALID_RESPONSE", status)
		invalid["http_result"] = result
		return invalid
	var success := _success(status, parser.data)
	success["http_result"] = result
	return success


static func _http_failure(status: int, body: PackedByteArray) -> Dictionary:
	var classified := HttpErrorBody.classify(
		status,
		body,
		"AUTH_REJECTED" if status == 401 else "HTTP_ERROR",
		LogEvents.describe_http_failure(body, status),
	)
	return _failure(
		str(classified.get("code", "HTTP_ERROR")),
		status,
		str(classified.get("detail", "")),
	)


static func _success(status: int, data: Dictionary = {}) -> Dictionary:
	var result := Result.ok(data)
	result["status"] = status
	return result


static func _failure(
	code: String, status: int = 0, detail: String = ""
) -> Dictionary:
	var result := Result.fail(code, detail)
	result["status"] = status
	return result
