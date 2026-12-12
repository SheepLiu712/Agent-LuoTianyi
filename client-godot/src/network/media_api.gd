extends Node
## 历史媒体 HTTP 客户端：媒体状态查询与按需下载。
## 旧版 `/get_image` 协议已拆到 `legacy_image_api.gd`，本文件不再处理图片接口。

const Character = preload("res://src/domain/character.gd")
const Transport = preload("res://src/network/http_transport.gd")
const Defaults = preload("res://src/network/network_defaults.gd")
const ServerAddress = preload("res://src/domain/server_address.gd")
const HttpErrorBody = preload("res://src/network/http_error_body.gd")
const Result = preload("res://src/domain/result.gd")

const MAX_JSON_BYTES := Defaults.MEDIA_JSON_MAX_BODY_BYTES
const MAX_MEDIA_BYTES := Defaults.MEDIA_MAX_BODY_BYTES
const MAX_ERROR_BODY_PREVIEW := 512
const DEFAULT_PURPOSE := "user_audio"
## 与服务端 history_routes.MediaIdentity.purpose 一致。
const PURPOSES: Array[String] = ["user_audio", "assistant_tts", "image"]
const ACCEPT_BY_PURPOSE: Dictionary = {
	"user_audio": "audio/mp4, audio/wav, application/octet-stream",
	"assistant_tts": "audio/mp4, audio/wav, application/octet-stream",
	"image": "image/png, image/jpeg, image/webp, application/octet-stream",
}
const KEY_BASE := "base"
const KEY_TOKEN := "token"

var _transport: Transport


func _init(
	logger: RefCounted, timeout: float = Defaults.MEDIA_TIMEOUT_SECONDS
) -> void:
	_transport = Transport.new(timeout, MAX_MEDIA_BYTES, logger)
	add_child(_transport)


func _exit_tree() -> void:
	cancel()


func cancel() -> void:
	_transport.cancel()


func is_busy() -> bool:
	return _transport.is_busy()


## POST /media/status。items 只允许 message_uuid / purpose 两个字段。
func fetch_status_async(
	session: Dictionary, items: Array
) -> Dictionary:
	var prepared := _prepare(session)
	if not bool(prepared.get("ok", false)):
		return prepared
	var request_items: Array[Dictionary] = []
	for raw in items:
		if not raw is Dictionary:
			return _failure("INVALID_INPUT")
		var uuid := str(raw.get("message_uuid", ""))
		var purpose := str(raw.get("purpose", DEFAULT_PURPOSE))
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
	var prepared_data: Dictionary = prepared.get("data", {})
	var response: Dictionary = await _perform_async(
		str(prepared_data.get(KEY_BASE, "")) + "/media/status",
		str(prepared_data.get(KEY_TOKEN, "")),
		HTTPClient.METHOD_POST,
		body.to_utf8_buffer(),
		true,
		DEFAULT_PURPOSE,
	)
	if not bool(response.get("ok", false)):
		return response
	var data: Dictionary = response.get("data", {})
	var epoch := str(data.get("history_epoch", ""))
	if epoch != _text(session, "history_epoch"):
		return _failure(
			"HISTORY_EPOCH_MISMATCH",
			int(response.get("status", 0)),
			"media status belongs to another history epoch",
		)
	var raw_items: Variant = data.get("items")
	if not raw_items is Array:
		return _failure(
			"INVALID_RESPONSE",
			int(response.get("status", 0)),
			"media status items missing",
		)
	var parsed_items: Array[Dictionary] = []
	for raw in raw_items:
		var item := _status_item(raw)
		if item.is_empty():
			return _failure(
				"INVALID_RESPONSE",
				int(response.get("status", 0)),
				"media status item malformed",
			)
		parsed_items.append(item)
	return {
		"ok": true,
		"code": "OK",
		"status": int(response.get("status", 0)),
		"data": {
			"history_epoch": epoch,
			"items": parsed_items,
		},
	}


## GET /media/messages/{uuid}/{purpose}。成功时 data.bytes 为原始二进制。
func download_async(
	session: Dictionary,
	message_uuid: String,
	purpose: String = DEFAULT_PURPOSE
) -> Dictionary:
	var prepared := _prepare(session)
	if not bool(prepared.get("ok", false)):
		return prepared
	if message_uuid.is_empty() or purpose not in PURPOSES:
		return _failure("INVALID_INPUT")
	var epoch := _text(session, "history_epoch")
	var prepared_data: Dictionary = prepared.get("data", {})
	var url := "%s/media/messages/%s/%s?character_id=%s&history_epoch=%s" % [
		str(prepared_data.get(KEY_BASE, "")),
		message_uuid.uri_encode(),
		purpose.uri_encode(),
		_character(session).uri_encode(),
		epoch.uri_encode(),
	]
	var response: Dictionary = await _perform_async(
		url,
		str(prepared_data.get(KEY_TOKEN, "")),
		HTTPClient.METHOD_GET,
		PackedByteArray(),
		false,
		purpose,
	)
	if not bool(response.get("ok", false)):
		return response
	var bytes: PackedByteArray = response.get(
		"bytes_raw", PackedByteArray()
	)
	if bytes.is_empty():
		return _failure(
			"INVALID_RESPONSE",
			int(response.get("status", 0)),
			"media download returned no bytes",
		)
	return {
		"ok": true,
		"code": "OK",
		"status": int(response.get("status", 0)),
		"data": {
			"bytes": bytes,
			"mime_type": str(response.get("mime_type", "")),
			"byte_length": bytes.size(),
		},
	}


func _perform_async(
	url: String,
	token: String,
	method: int,
	body: PackedByteArray,
	expect_json: bool,
	purpose: String
) -> Dictionary:
	var accept := (
		"application/json"
		if expect_json
		else str(ACCEPT_BY_PURPOSE.get(purpose, "application/octet-stream"))
	)
	var headers := PackedStringArray([
		"Authorization: Bearer " + token,
		"Accept: " + accept,
	])
	if expect_json:
		headers.append("Content-Type: application/json")
	return await _transport.send_async(
		url,
		method,
		headers,
		"" if method == HTTPClient.METHOD_GET else body.get_string_from_utf8(),
		_response.bind(expect_json),
		MAX_JSON_BYTES if expect_json else MAX_MEDIA_BYTES,
	)


func _response(
	result: int,
	status: int,
	headers: PackedStringArray,
	body: PackedByteArray,
	expect_json: bool
) -> Dictionary:
	if status >= 300 and status < 400:
		return _failure(
			"REDIRECT_BLOCKED", status, "media endpoint must not redirect"
		)
	if result != HTTPRequest.RESULT_SUCCESS:
		return _failure(
			"TIMEOUT" if result == HTTPRequest.RESULT_TIMEOUT else "NETWORK_ERROR",
			status,
			error_string(result),
		)
	if status < 200 or status >= 300:
		return _http_failure(status, body)
	if not expect_json:
		return {
			"ok": true,
			"code": "OK",
			"status": status,
			"data": {},
			"bytes_raw": body,
			"bytes": body.size(),
			"mime_type": _content_type(headers),
		}
	var parser := JSON.new()
	if parser.parse(body.get_string_from_utf8()) != OK or not parser.data is Dictionary:
		return _failure("INVALID_RESPONSE", status, "media response is not JSON")
	return {
		"ok": true,
		"code": "OK",
		"status": status,
		"data": parser.data,
	}


func _http_failure(status: int, body: PackedByteArray) -> Dictionary:
	var code := "HTTP_ERROR"
	if status == 401 or status == 403:
		code = "AUTH_REJECTED"
	elif status == 404:
		code = "NOT_FOUND"
	elif status == 409:
		code = "HISTORY_EPOCH_MISMATCH"
	var detail := body.slice(0, MAX_ERROR_BODY_PREVIEW).get_string_from_utf8().strip_edges()
	var failure := HttpErrorBody.classify(status, body, code, detail)
	return _failure(
		str(failure.get("code", code)),
		status,
		str(failure.get("detail", "")),
	)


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
	var result := Result.ok({KEY_BASE: base, KEY_TOKEN: token})
	return result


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
	return value if not value.is_empty() else Character.DEFAULT_ID


func _text(session: Dictionary, key: String) -> String:
	var value: Variant = session.get(key)
	return value if value is String else ""


static func _failure(
	code: String, status: int = 0, detail: String = ""
) -> Dictionary:
	var result := Result.fail(code, detail)
	result["status"] = status
	return result
