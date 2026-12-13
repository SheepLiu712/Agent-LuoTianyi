extends Node
## One in-flight JSON request with a body cap, TLS policy and cancel support.
## Responses never log headers, bodies or tokens; error details are short and
## already user-readable.

const Defaults = preload("res://src/network/network_defaults.gd")
const ServerAddress = preload("res://src/config/server_address.gd")

const JSON_HEADERS := ["Accept: application/json", "Content-Type: application/json"]
const MAX_DETAIL_LENGTH := 200


## HTTPRequest.cancel_request() does not emit request_completed, so the
## awaiting caller needs its own one-shot completion signal.
class RequestWaiter:
	extends RefCounted

	signal done(result: Dictionary)
	var finished := false

	func finish(result: Dictionary) -> void:
		if finished:
			return
		finished = true
		done.emit(result)


var _http: HTTPRequest
var _generation := 0
var _waiter: RequestWaiter


func is_busy() -> bool:
	return _http != null


func request_json(
	base_address: String,
	path: String,
	method: int,
	body: Variant = null,
	bearer_token: String = ""
) -> Dictionary:
	if _http != null:
		return _failure("BUSY", "已有请求正在进行")
	var url := ServerAddress.api_address(base_address, path)
	if url.is_empty():
		return _failure("INVALID_ADDRESS", "服务器地址无效")
	if not ServerAddress.allows_insecure(base_address):
		return _failure("INSECURE_SERVER", "服务器必须使用 HTTPS")
	var http := HTTPRequest.new()
	_http = http
	_generation += 1
	var generation := _generation
	http.timeout = Defaults.HTTP_TIMEOUT_SECONDS
	http.max_redirects = 0
	http.body_size_limit = Defaults.MAX_HTTP_BODY_BYTES
	http.set_tls_options(TLSOptions.client())
	add_child(http)
	var headers := PackedStringArray(JSON_HEADERS)
	if not bearer_token.is_empty():
		headers.append("Authorization: Bearer " + bearer_token)
	var payload := "" if body == null else JSON.stringify(body)
	var waiter := RequestWaiter.new()
	_waiter = waiter
	http.request_completed.connect(_on_request_completed.bind(http, waiter, generation))
	var error := http.request(url, headers, method, payload)
	if error != OK:
		if _waiter == waiter:
			_waiter = null
		_finish_request(http)
		return _failure("NETWORK_ERROR", _describe_transport_error(error))
	var result: Dictionary = await waiter.done
	if _waiter == waiter:
		_waiter = null
	_finish_request(http)
	return result


func cancel() -> void:
	if _http == null:
		return
	_generation += 1
	var http := _http
	var waiter := _waiter
	_waiter = null
	if waiter != null:
		waiter.finish(_failure("CANCELLED", "请求已取消"))
	http.cancel_request()
	_finish_request(http)


func _on_request_completed(
	_result: int,
	response_code: int,
	headers: PackedStringArray,
	body: PackedByteArray,
	http: HTTPRequest,
	waiter: RequestWaiter,
	generation: int
) -> void:
	if waiter.finished or http != _http or generation != _generation:
		return
	waiter.finish(_decode([_result, response_code, headers, body]))


func _finish_request(http: HTTPRequest) -> void:
	if _http == http:
		_http = null
	if is_instance_valid(http):
		http.queue_free()


func _decode(args: Array) -> Dictionary:
	var result := int(args[0]) if args.size() > 0 else int(HTTPRequest.RESULT_CANT_CONNECT)
	var status := int(args[1]) if args.size() > 1 else 0
	var bytes: PackedByteArray = args[3] if args.size() > 3 else PackedByteArray()
	if result == HTTPRequest.RESULT_TIMEOUT:
		return _failure("TIMEOUT", "请求超时", status)
	if result == HTTPRequest.RESULT_BODY_SIZE_LIMIT_EXCEEDED:
		return _failure("RESPONSE_TOO_LARGE", "响应超出大小限制", status)
	if result != HTTPRequest.RESULT_SUCCESS:
		return _failure("NETWORK_ERROR", "网络请求失败", status)
	var text := bytes.get_string_from_utf8()
	var parsed: Variant = null
	if not text.strip_edges().is_empty():
		parsed = JSON.parse_string(text)
	var data: Dictionary = parsed if parsed is Dictionary else {}
	var ok := status >= 200 and status < 300
	if ok and parsed != null and not parsed is Dictionary:
		return _failure("INVALID_RESPONSE", "服务器响应格式无效", status)
	return {
		"ok": ok,
		"code": "" if ok else _error_code(status, data),
		"status": status,
		"detail": "" if ok else _error_detail(data),
		"data": data,
	}


static func _error_code(status: int, data: Dictionary) -> String:
	var declared: Variant = data.get("code", data.get("error_code", ""))
	if declared is String and not str(declared).is_empty():
		return str(declared)
	if status == 401 or status == 403:
		return "AUTH_REJECTED"
	if status == 409:
		return "CONFLICT"
	if status == 422:
		return "INVALID_REQUEST"
	if status == 429:
		return "RATE_LIMITED"
	if status >= 500:
		return "SERVER_ERROR"
	return "HTTP_ERROR"


static func _error_detail(data: Dictionary) -> String:
	var detail: Variant = data.get("detail", data.get("message", ""))
	if detail is Dictionary:
		detail = detail.get("message", "")
	if not detail is String:
		return ""
	var text := str(detail).strip_edges().replace("\n", " ")
	if text.length() > MAX_DETAIL_LENGTH:
		text = text.left(MAX_DETAIL_LENGTH)
	return text


static func _failure(code: String, detail: String, status: int = 0) -> Dictionary:
	return {"ok": false, "code": code, "status": status, "detail": detail, "data": {}}


static func _describe_transport_error(error: int) -> String:
	return "网络请求失败（错误码 %d）" % error
