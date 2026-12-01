extends Node
## 头像同步 HTTP 客户端：只负责发请求、解析快照与分类失败。
## 重试、节流与本地待办都在 AvatarProfile，避免这里再长一套状态机。

const ServerAddress = preload("res://src/domain/server_address.gd")
const HttpErrorBody = preload("res://src/network/http_error_body.gd")
const Schema = preload("res://src/storage/log_schema.gd")
const Events = preload("res://src/storage/log_events.gd")

const SIDES := ["user", "agent"]
const MAX_BODY_BYTES := 8 * 1024 * 1024
const PNG_PREFIX := "data:image/png;base64,"

signal _completed(response: Dictionary)

var _http: HTTPRequest
var _timeout: float
var _logger: RefCounted
var _started := 0
var _trace_id := ""
var _route := "/avatars"
var _method := "GET"

func _init(timeout: float = 15.0, logger: RefCounted = null) -> void:
	_timeout = maxf(timeout, 0.05)
	_logger = logger

func fetch(session: Dictionary, revision: String = "", sync_token: String = "") -> Dictionary:
	var base := _base(session)
	if base.is_empty() or _text(session, "username").is_empty() or _text(session, "message_token").is_empty():
		return _failure("INVALID_RESPONSE", 0, "avatar session is incomplete")
	var url := "%s/avatars?username=%s" % [base, _text(session, "username").uri_encode()]
	var headers := PackedStringArray()
	if not revision.is_empty():
		headers.append("If-None-Match: \"%s\"" % revision.trim_prefix("W/").trim_prefix("\"").trim_suffix("\""))
	return await _authenticated(session, url, HTTPClient.METHOD_GET, "", headers, sync_token)

func put(session: Dictionary, side: String, image: Variant, sync_token: String = "") -> Dictionary:
	var base := _base(session)
	if base.is_empty() or _text(session, "username").is_empty() or _text(session, "message_token").is_empty():
		return _failure("INVALID_RESPONSE", 0, "avatar session is incomplete")
	if side not in SIDES:
		return _failure("INVALID_RESPONSE", 0, "avatar side is invalid")
	if image != null and not image is String:
		return _failure("INVALID_RESPONSE", 0, "avatar image must be base64 text or null")
	var url := "%s/avatars/%s?username=%s" % [base, side, _text(session, "username").uri_encode()]
	var payload := JSON.stringify({"image": image})
	return await _authenticated(session, url, HTTPClient.METHOD_PUT, payload, PackedStringArray(), sync_token)

## 首次请求优先用同步令牌；401/403 时退回消息令牌重试一次。
## 同步令牌失效必须让会话层清除本地凭据，避免每次启动都撞同一堵墙。
func _authenticated(session: Dictionary, url: String, method: int, body: String,
		headers: PackedStringArray, sync_token: String) -> Dictionary:
	var message_token := _text(session, "message_token")
	var token := sync_token if not sync_token.is_empty() else message_token
	var used_sync := not sync_token.is_empty() and token == sync_token
	var response := await _send(url, method, body, headers, token)
	if response.status in [401, 403] and used_sync and message_token != token:
		response = await _send(url, method, body, headers, message_token)
		response.clear_sync_token = true
	return response

func _send(url: String, method: int, body: String, extra_headers: PackedStringArray, token: String) -> Dictionary:
	if _http != null:
		return _failure("INVALID_RESPONSE", 0, "avatar request already in flight")
	var started := Time.get_ticks_usec()
	var trace_id := Schema.new_trace_id("req")
	var route := Schema.route_for(url)
	var target := Schema.origin_for(url)
	_started = started
	_trace_id = trace_id
	_route = route
	_method = Events.method_name(method)
	var http := HTTPRequest.new()
	_http = http
	http.timeout = _timeout
	# 头像接口不应跟随重定向：3xx 一律按异常响应处理。
	http.max_redirects = 0
	http.body_size_limit = MAX_BODY_BYTES
	add_child(http)
	http.request_completed.connect(func(result, status, headers, bytes):
		if _http != http:
			return
		var response := _decode(result, status, headers, bytes)
		Events.http(_logger, response, status, bytes.size(), started, trace_id, route, _method, target)
		response.trace_id = trace_id
		response.duration_ms = int((Time.get_ticks_usec() - started) / 1000)
		response.bytes = bytes.size()
		_completed.emit(response))
	var request_headers := extra_headers.duplicate()
	request_headers.append("Authorization: Bearer " + token)
	request_headers.append("Content-Type: application/json")
	var error := http.request(url, request_headers, method, body)
	var response: Dictionary
	if error != OK:
		response = _failure("NETWORK_ERROR", 0, Events.request_error_detail(error))
		Events.http(_logger, response, 0, 0, started, trace_id, route, _method, target)
	else:
		response = await _completed
	if _http == http:
		_http = null
	http.queue_free()
	return response

func _decode(result: int, status: int, headers: PackedStringArray, body: PackedByteArray) -> Dictionary:
	var etag := _header(headers, "etag")
	var avatar_token := _header(headers, "x-avatar-token")
	if status == 304:
		return {"ok": true, "code": "NOT_MODIFIED", "status": 304, "not_modified": true,
			"revision": _revision(etag), "etag": etag, "sync_token": avatar_token, "data": {}}
	# max_redirects=0 时 Godot 可能以 RESULT_REDIRECT_LIMIT_REACHED 返回 3xx；
	# 这里仍按「不跟随重定向」归类为异常响应。
	if status >= 300 and status < 400:
		return _failure("INVALID_RESPONSE", status, "avatar redirect is not allowed")
	if result == HTTPRequest.RESULT_REDIRECT_LIMIT_REACHED:
		return _failure("INVALID_RESPONSE", status, "avatar redirect is not allowed")
	if result != HTTPRequest.RESULT_SUCCESS:
		var detail := Events.http_result_name(result)
		return _failure("NETWORK_ERROR", status, detail)
	if status in [401, 403]:
		return _failure("AUTH_REJECTED", status, Events.http_failure_detail(body, status))
	if status != 200:
		var failure := HttpErrorBody.classify(status, body, _status_code(status),
			Events.http_failure_detail(body, status))
		return _failure(failure.code, status, failure.detail)
	var parsed := _snapshot(body)
	if not parsed.ok:
		return parsed
	parsed.status = status
	parsed.etag = etag
	parsed.avatar_token = avatar_token
	return parsed

func _snapshot(body: PackedByteArray) -> Dictionary:
	var parser := JSON.new()
	if parser.parse(body.get_string_from_utf8()) != OK or not parser.data is Dictionary:
		return _failure("INVALID_RESPONSE", 200, "avatar snapshot is not valid JSON")
	var data: Dictionary = parser.data
	if not data.has("revision") or not data.revision is String or data.revision.is_empty():
		return _failure("INVALID_RESPONSE", 200, "avatar revision is missing")
	if not data.has("user") or not data.has("agent"):
		return _failure("INVALID_RESPONSE", 200, "avatar snapshot is incomplete")
	for side in SIDES:
		var value: Variant = data.get(side)
		if value != null and not value is String:
			return _failure("INVALID_RESPONSE", 200, "avatar %s is not base64 text" % side)
		if value is String and not (_valid_base64(value)):
			return _failure("INVALID_RESPONSE", 200, "avatar %s is not valid base64" % side)
	var sync_token: Variant = data.get("sync_token", "")
	if sync_token != null and not sync_token is String:
		return _failure("INVALID_RESPONSE", 200, "avatar sync token is invalid")
	return {"ok": true, "code": "OK", "revision": data.revision,
		"user": data.get("user"), "agent": data.get("agent"),
		"sync_token": str(sync_token) if sync_token != null else "", "data": data}

static func encode_image(bytes: PackedByteArray) -> String:
	return PNG_PREFIX + Marshalls.raw_to_base64(bytes)

static func decode_image(value: String) -> PackedByteArray:
	var text := _base64_payload(value)
	if not _valid_base64_text(text):
		return PackedByteArray()
	return Marshalls.base64_to_raw(text)

static func _valid_base64(value: String) -> bool:
	return _valid_base64_text(_base64_payload(value))

static func _base64_payload(value: String) -> String:
	var text := value.strip_edges()
	var comma := text.find(",")
	if comma >= 0 and text.left(comma).begins_with("data:"):
		text = text.substr(comma + 1)
	return text

## 先自己校验字符集，避免把非法输入交给 Marshalls 触发引擎级 ERROR。
static func _valid_base64_text(text: String) -> bool:
	if text.is_empty() or text.length() % 4 != 0:
		return false
	var padding := 0
	for index in text.length():
		var code := text.unicode_at(index)
		if code == 61:
			padding += 1
			if padding > 2:
				return false
			continue
		if padding > 0:
			return false
		if not ((code >= 65 and code <= 90) or (code >= 97 and code <= 122)
				or (code >= 48 and code <= 57) or code == 43 or code == 47):
			return false
	return true

func cancel() -> void:
	if _http == null:
		return
	_http.cancel_request()
	_completed.emit(_failure("CANCELLED"))

func _exit_tree() -> void:
	cancel()

func _base(session: Dictionary) -> String:
	var server := ServerAddress.normalize(_text(session, "server"))
	return server if ServerAddress.allows_insecure(server) else ""

func _text(session: Dictionary, key: String) -> String:
	var value: Variant = session.get(key)
	return value if value is String else ""

static func _header(headers: PackedStringArray, wanted: String) -> String:
	for line in headers:
		var split := line.split(":", true, 1)
		if split.size() == 2 and split[0].strip_edges().to_lower() == wanted:
			return split[1].strip_edges()
	return ""

## 422 是服务端认定头像无效（server/src/web/http/user_interface.py put_avatar 的 ValueError），
## 重试同一张图不会成功，单独归类让会话层停止重试。
static func _status_code(status: int) -> String:
	return "INVALID_IMAGE" if status == 422 else "INVALID_RESPONSE"

static func _revision(etag: String) -> String:
	return etag.trim_prefix("W/").trim_prefix("\"").trim_suffix("\"")

static func _failure(code: String, status: int = 0, detail: String = "") -> Dictionary:
	return {"ok": false, "code": code, "status": status, "detail": detail, "data": {}}
