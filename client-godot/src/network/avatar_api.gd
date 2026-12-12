extends Node
## 头像同步 HTTP 客户端：只负责发请求、解析快照与分类失败。
## 重试、节流与本地待办都在 AvatarSync，避免这里再长一套状态机。

const Transport = preload("res://src/network/http_transport.gd")
const Defaults = preload("res://src/network/network_defaults.gd")
const ServerAddress = preload("res://src/domain/server_address.gd")
const HttpErrorBody = preload("res://src/network/http_error_body.gd")
const LogEvents = preload("res://src/logging/log_events.gd")
const Result = preload("res://src/domain/result.gd")

const SIDES: Array[String] = ["user", "agent"]
const MAX_BODY_BYTES := Defaults.DEFAULT_MAX_BODY_BYTES
const PNG_PREFIX := "data:image/png;base64,"
const KEY_CLEAR_SYNC_TOKEN := "clear_sync_token"
const AUTH_REJECTED_STATUSES: Array[int] = [401, 403]
const HTTP_NOT_MODIFIED := 304
const HTTP_REDIRECT_MIN := 300
const HTTP_REDIRECT_MAX := 400

const ASCII_PADDING := 61
const ASCII_UPPER_MIN := 65
const ASCII_UPPER_MAX := 90
const ASCII_LOWER_MIN := 97
const ASCII_LOWER_MAX := 122
const ASCII_DIGIT_MIN := 48
const ASCII_DIGIT_MAX := 57
const ASCII_PLUS := 43
const ASCII_SLASH := 47

var _transport: Transport
var _generation := 0


func _init(timeout: float, logger: RefCounted) -> void:
	_transport = Transport.new(timeout, MAX_BODY_BYTES, logger)
	add_child(_transport)


func _exit_tree() -> void:
	cancel()


func cancel() -> void:
	_generation += 1
	_transport.cancel()


static func encode_image(bytes: PackedByteArray) -> String:
	return PNG_PREFIX + Marshalls.raw_to_base64(bytes)


static func decode_image(value: String) -> PackedByteArray:
	var text := _base64_payload(value)
	if not _valid_base64_text(text):
		return PackedByteArray()
	return Marshalls.base64_to_raw(text)


func fetch_async(
	session: Dictionary,
	revision: String = "",
	sync_token: String = ""
) -> Dictionary:
	var base := _base(session)
	var username := _text(session, "username")
	if (
		base.is_empty()
		or username.is_empty()
		or _text(session, "message_token").is_empty()
	):
		return _failure("INVALID_RESPONSE", 0, "avatar session is incomplete")
	var url := "%s/avatars?username=%s" % [base, username.uri_encode()]
	var headers := PackedStringArray()
	if not revision.is_empty():
		headers.append(
			"If-None-Match: \"%s\""
			% _revision(revision)
		)
	return await _authenticated_async(
		session, url, HTTPClient.METHOD_GET, "", headers, sync_token
	)


func put_image_async(
	session: Dictionary,
	side: String,
	base64_image: String,
	sync_token: String = ""
) -> Dictionary:
	return await _put_async(session, side, base64_image, sync_token)


func clear_image_async(
	session: Dictionary, side: String, sync_token: String = ""
) -> Dictionary:
	return await _put_async(session, side, null, sync_token)


func _put_async(
	session: Dictionary,
	side: String,
	image: Variant,
	sync_token: String
) -> Dictionary:
	var base := _base(session)
	var username := _text(session, "username")
	if (
		base.is_empty()
		or username.is_empty()
		or _text(session, "message_token").is_empty()
	):
		return _failure("INVALID_RESPONSE", 0, "avatar session is incomplete")
	if side != "user":
		return _failure("INVALID_INPUT", 0, "only the user avatar is editable")
	if image != null and not image is String:
		return _failure(
			"INVALID_RESPONSE", 0, "avatar image must be base64 text or null"
		)
	var url := "%s/avatars/%s?username=%s" % [
		base, side, username.uri_encode(),
	]
	var payload := JSON.stringify({"image": image})
	return await _authenticated_async(
		session,
		url,
		HTTPClient.METHOD_PUT,
		payload,
		PackedStringArray(),
		sync_token,
	)


# 首次请求优先用同步令牌；401/403 时退回消息令牌重试一次。
# 同步令牌失效必须让会话层清除本地凭据，避免每次启动都撞同一堵墙。
func _authenticated_async(
	session: Dictionary,
	url: String,
	method: int,
	body: String,
	headers: PackedStringArray,
	sync_token: String
) -> Dictionary:
	var message_token := _text(session, "message_token")
	var token := sync_token if not sync_token.is_empty() else message_token
	var has_sync_token := not sync_token.is_empty()
	var generation := _generation
	var response: Dictionary = await _send_async(
		url, method, body, headers, token
	)
	if generation != _generation or not is_inside_tree():
		return _failure("CANCELLED")
	if (
		int(response.get("status", 0)) in AUTH_REJECTED_STATUSES
		and has_sync_token
		and message_token != token
	):
		response = await _send_async(
			url, method, body, headers, message_token
		)
		if generation != _generation or not is_inside_tree():
			return _failure("CANCELLED")
		response[KEY_CLEAR_SYNC_TOKEN] = true
	return response


func _send_async(
	url: String,
	method: int,
	body: String,
	extra_headers: PackedStringArray,
	token: String
) -> Dictionary:
	var headers := extra_headers.duplicate()
	headers.append("Authorization: Bearer " + token)
	headers.append("Content-Type: application/json")
	return await _transport.send_async(
		url, method, headers, body, _decode
	)


func _decode(
	result: int,
	status: int,
	headers: PackedStringArray,
	body: PackedByteArray
) -> Dictionary:
	var etag := _header(headers, "etag")
	var avatar_token := _header(headers, "x-avatar-token")
	if status == HTTP_NOT_MODIFIED:
		return {
			"ok": true,
			"code": "NOT_MODIFIED",
			"status": HTTP_NOT_MODIFIED,
			"not_modified": true,
			"revision": _revision(etag),
			"etag": etag,
			"sync_token": avatar_token,
			"data": {},
		}
	# max_redirects=0 时 Godot 可能以 RESULT_REDIRECT_LIMIT_REACHED 返回 3xx。
	if status >= HTTP_REDIRECT_MIN and status < HTTP_REDIRECT_MAX:
		return _failure(
			"INVALID_RESPONSE", status, "avatar redirect is not allowed"
		)
	if result == HTTPRequest.RESULT_REDIRECT_LIMIT_REACHED:
		return _failure(
			"INVALID_RESPONSE", status, "avatar redirect is not allowed"
		)
	if result != HTTPRequest.RESULT_SUCCESS:
		return _failure(
			"NETWORK_ERROR", status, LogEvents.get_http_result_name(result)
		)
	if status in AUTH_REJECTED_STATUSES:
		return _failure(
			"AUTH_REJECTED",
			status,
			LogEvents.describe_http_failure(body, status),
		)
	if status != 200:
		var failure := HttpErrorBody.classify(
			status,
			body,
			_classify_status_code(status),
			LogEvents.describe_http_failure(body, status),
		)
		return _failure(
			str(failure.get("code", "INVALID_RESPONSE")),
			status,
			str(failure.get("detail", "")),
		)
	var parsed := _snapshot(body)
	if not bool(parsed.get("ok", false)):
		return parsed
	parsed["status"] = status
	parsed["etag"] = etag
	parsed["avatar_token"] = avatar_token
	return parsed


func _snapshot(body: PackedByteArray) -> Dictionary:
	var parser := JSON.new()
	if parser.parse(body.get_string_from_utf8()) != OK or not parser.data is Dictionary:
		return _failure(
			"INVALID_RESPONSE", 200, "avatar snapshot is not valid JSON"
		)
	var data: Dictionary = parser.data
	var revision: Variant = data.get("revision")
	if not revision is String or str(revision).is_empty():
		return _failure(
			"INVALID_RESPONSE", 200, "avatar revision is missing"
		)
	if not data.has("user") or not data.has("agent"):
		return _failure(
			"INVALID_RESPONSE", 200, "avatar snapshot is incomplete"
		)
	for side in SIDES:
		var value: Variant = data.get(side)
		if value != null and not value is String:
			return _failure(
				"INVALID_RESPONSE",
				200,
				"avatar %s is not base64 text" % side,
			)
		if value is String and not _valid_base64(value):
			return _failure(
				"INVALID_RESPONSE",
				200,
				"avatar %s is not valid base64" % side,
			)
	var sync_token: Variant = data.get("sync_token", "")
	if sync_token != null and not sync_token is String:
		return _failure(
			"INVALID_RESPONSE", 200, "avatar sync token is invalid"
		)
	return {
		"ok": true,
		"code": "OK",
		"revision": str(revision),
		"user": data.get("user"),
		"agent": data.get("agent"),
		"sync_token": str(sync_token) if sync_token != null else "",
		"data": data,
	}


static func _valid_base64(value: String) -> bool:
	return _valid_base64_text(_base64_payload(value))


static func _base64_payload(value: String) -> String:
	var text := value.strip_edges()
	var comma := text.find(",")
	if comma >= 0 and text.left(comma).begins_with("data:"):
		text = text.substr(comma + 1)
	return text


# 先自己校验字符集，避免把非法输入交给 Marshalls 触发引擎级 ERROR。
static func _valid_base64_text(text: String) -> bool:
	if text.is_empty() or text.length() % 4 != 0:
		return false
	var padding := 0
	for index in text.length():
		var code := text.unicode_at(index)
		if code == ASCII_PADDING:
			padding += 1
			if padding > 2:
				return false
			continue
		if padding > 0:
			return false
		if not (
			(code >= ASCII_UPPER_MIN and code <= ASCII_UPPER_MAX)
			or (code >= ASCII_LOWER_MIN and code <= ASCII_LOWER_MAX)
			or (code >= ASCII_DIGIT_MIN and code <= ASCII_DIGIT_MAX)
			or code == ASCII_PLUS
			or code == ASCII_SLASH
		):
			return false
	return true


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


# 422 是服务端认定头像无效，重试同一张图不会成功，单独归类让会话层停止重试。
static func _classify_status_code(status: int) -> String:
	return "INVALID_IMAGE" if status == 422 else "INVALID_RESPONSE"


static func _revision(etag: String) -> String:
	return etag.trim_prefix("W/").trim_prefix("\"").trim_suffix("\"")


static func _failure(
	code: String, status: int = 0, detail: String = ""
) -> Dictionary:
	var result := Result.fail(code, detail)
	result["status"] = status
	return result
