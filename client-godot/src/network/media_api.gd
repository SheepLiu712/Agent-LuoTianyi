extends Node
## 历史媒体 HTTP 客户端：只负责 status 查询与按需下载。
## 与图片接口完全分离：不读取 /get_image，也不复用它的响应格式。

const ServerAddress = preload("res://src/domain/server_address.gd")
const HttpErrorBody = preload("res://src/network/http_error_body.gd")

const MAX_JSON_BYTES := 1024 * 1024
const MAX_MEDIA_BYTES := 16 * 1024 * 1024
## 与服务端 history_routes.MediaIdentity.purpose 一致。
const PURPOSES: Array[String] = ["user_audio", "assistant_tts", "image"]

signal _completed(response: Dictionary)

var _timeout: float
var _http: HTTPRequest


func _init(timeout: float = 20.0) -> void:
	_timeout = maxf(timeout, 0.05)


func is_busy() -> bool:
	return _http != null


func cancel() -> void:
	if _http == null:
		return
	_http.cancel_request()
	_completed.emit(_failure("CANCELLED"))


func _exit_tree() -> void:
	cancel()


## POST /media/status。items 只允许 message_uuid / purpose 两个字段。
func status(session: Dictionary, items: Array) -> Dictionary:
	var prepared := _prepare(session)
	if not prepared.ok:
		return prepared
	var request_items: Array = []
	for raw in items:
		if not raw is Dictionary:
			return _failure("INVALID_INPUT")
		var uuid := str(raw.get("message_uuid", ""))
		var purpose := str(raw.get("purpose", "user_audio"))
		if uuid.is_empty() or purpose not in PURPOSES:
			return _failure("INVALID_INPUT")
		request_items.append({"message_uuid": uuid, "purpose": purpose})
	if request_items.is_empty():
		return _failure("INVALID_INPUT")
	var body := JSON.stringify({
		"character_id": _character(session),
		"history_epoch": _text(session, "history_epoch"),
		"items": request_items,
	})
	var response: Dictionary = await _perform(
		prepared.data.base + "/media/status",
		prepared.data.token,
		HTTPClient.METHOD_POST,
		body.to_utf8_buffer(),
		true)
	if not response.ok:
		return response
	var data: Dictionary = response.data
	var epoch := str(data.get("history_epoch", ""))
	if epoch != _text(session, "history_epoch"):
		return _failure("HISTORY_EPOCH_MISMATCH", response.status, "media status belongs to another history epoch")
	if not data.get("items") is Array:
		return _failure("INVALID_RESPONSE", response.status, "media status items missing")
	var parsed_items: Array = []
	for raw in data.items:
		var item := _status_item(raw)
		if item.is_empty():
			return _failure("INVALID_RESPONSE", response.status, "media status item malformed")
		parsed_items.append(item)
	return {"ok": true, "code": "OK", "status": response.status, "data": {
		"history_epoch": epoch,
		"items": parsed_items,
	}}


## GET /media/messages/{uuid}/{purpose}。成功时 data.bytes 为原始二进制。
func download(session: Dictionary, message_uuid: String, purpose: String = "user_audio") -> Dictionary:
	var prepared := _prepare(session)
	if not prepared.ok:
		return prepared
	if message_uuid.is_empty() or purpose not in PURPOSES:
		return _failure("INVALID_INPUT")
	var epoch := _text(session, "history_epoch")
	var url := "%s/media/messages/%s/%s?character_id=%s&history_epoch=%s" % [
		prepared.data.base, message_uuid.uri_encode(), purpose.uri_encode(),
		_character(session).uri_encode(), epoch.uri_encode(),
	]
	var response: Dictionary = await _perform(url, prepared.data.token, HTTPClient.METHOD_GET, PackedByteArray(), false)
	if not response.ok:
		return response
	var bytes: PackedByteArray = response.get("bytes_raw", PackedByteArray())
	if bytes.is_empty():
		return _failure("INVALID_RESPONSE", response.status, "media download returned no bytes")
	return {"ok": true, "code": "OK", "status": response.status, "data": {
		"bytes": bytes,
		"mime_type": str(response.get("mime_type", "")),
		"byte_length": bytes.size(),
	}}


func _perform(url: String, token: String, method: int, body: PackedByteArray, expect_json: bool) -> Dictionary:
	if _http != null:
		return _failure("BUSY")
	if not is_inside_tree():
		return _failure("CANCELLED")
	var http := HTTPRequest.new()
	_http = http
	http.timeout = _timeout
	http.max_redirects = 0
	http.body_size_limit = MAX_JSON_BYTES if expect_json else MAX_MEDIA_BYTES
	add_child(http)
	http.request_completed.connect(_on_completed.bind(http, expect_json))
	var headers := PackedStringArray([
		"Authorization: Bearer " + token,
		"Accept: " + ("application/json" if expect_json else "audio/mp4, audio/wav, application/octet-stream"),
	])
	if expect_json:
		headers.append("Content-Type: application/json")
	var error := http.request(url, headers, method, "" if method == HTTPClient.METHOD_GET else body.get_string_from_utf8())
	if error != OK:
		_release(http)
		return _failure("NETWORK_ERROR", 0, error_string(error))
	var response: Dictionary = await _completed
	_release(http)
	return response


func _on_completed(result: int, status: int, headers: PackedStringArray, body: PackedByteArray,
		http: HTTPRequest, expect_json: bool) -> void:
	if _http != http:
		return
	_completed.emit(_response(result, status, headers, body, expect_json))


func _response(result: int, status: int, headers: PackedStringArray, body: PackedByteArray,
		expect_json: bool) -> Dictionary:
	if status >= 300 and status < 400:
		return _failure("REDIRECT_BLOCKED", status, "media endpoint must not redirect")
	if result != HTTPRequest.RESULT_SUCCESS:
		return _failure("TIMEOUT" if result == HTTPRequest.RESULT_TIMEOUT else "NETWORK_ERROR", status,
			error_string(result))
	if status < 200 or status >= 300:
		return _http_failure(status, body)
	if not expect_json:
		var response := {"ok": true, "code": "OK", "status": status, "data": {}, "bytes_raw": body,
			"bytes": body.size(), "mime_type": _content_type(headers)}
		return response
	var parser := JSON.new()
	if parser.parse(body.get_string_from_utf8()) != OK or not parser.data is Dictionary:
		return _failure("INVALID_RESPONSE", status, "media response is not JSON")
	return {"ok": true, "code": "OK", "status": status, "data": parser.data}


func _http_failure(status: int, body: PackedByteArray) -> Dictionary:
	var code := "HTTP_ERROR"
	if status == 401 or status == 403:
		code = "AUTH_REJECTED"
	elif status == 404:
		code = "NOT_FOUND"
	elif status == 409:
		code = "HISTORY_EPOCH_MISMATCH"
	var detail := body.slice(0, 512).get_string_from_utf8().strip_edges()
	var failure := HttpErrorBody.classify(status, body, code, detail)
	return _failure(failure.code, status, failure.detail)


func _release(http: HTTPRequest) -> void:
	if _http == http:
		_http = null
	if is_instance_valid(http):
		http.queue_free()


func _prepare(session: Dictionary) -> Dictionary:
	var base := ServerAddress.normalize(_text(session, "server"))
	var token := _text(session, "message_token")
	var epoch := _text(session, "history_epoch")
	if base.is_empty() or token.is_empty():
		return _failure("NOT_LOGGED_IN")
	if not ServerAddress.allows_insecure(base):
		return _failure("INSECURE_SERVER")
	if epoch.is_empty():
		return _failure("INVALID_INPUT")
	return {"ok": true, "code": "OK", "data": {"base": base, "token": token}}


func _status_item(raw: Variant) -> Dictionary:
	if not raw is Dictionary:
		return {}
	var uuid := str(raw.get("message_uuid", ""))
	var purpose := str(raw.get("purpose", ""))
	var available: Variant = raw.get("available")
	if uuid.is_empty() or purpose.is_empty() or not available is bool:
		return {}
	return {
		"message_uuid": uuid,
		"purpose": purpose,
		"available": available,
		"duration_ms": _integer(raw.get("duration_ms", 0)),
		"mime_type": str(raw.get("mime_type", "")),
		"byte_length": _integer(raw.get("byte_length", 0)),
	}


static func _integer(value: Variant) -> int:
	if (value is int or value is float) and is_finite(float(value)):
		return maxi(0, int(value))
	return 0


static func _content_type(headers: PackedStringArray) -> String:
	for header in headers:
		var colon := header.find(":")
		if colon > 0 and header.left(colon).strip_edges().to_lower() == "content-type":
			return header.substr(colon + 1).strip_edges().to_lower()
	return ""


func _character(session: Dictionary) -> String:
	var value := _text(session, "character_id")
	return value if not value.is_empty() else "luotianyi"


func _text(session: Dictionary, key: String) -> String:
	var value: Variant = session.get(key)
	return value if value is String else ""


static func _failure(code: String, status: int = 0, detail: String = "") -> Dictionary:
	return {"ok": false, "code": code, "status": status, "detail": detail, "data": {}}
