extends Node
class_name LegacyImageApi
## 旧版 `/get_image` 图片下载协议：仅供历史图片缓存迁移使用。

const Transport = preload("res://src/network/http_transport.gd")
const Defaults = preload("res://src/network/network_defaults.gd")
const ServerAddress = preload("res://src/domain/server_address.gd")
const Result = preload("res://src/domain/result.gd")

var _transport: Transport


func _init(
	logger: RefCounted, timeout: float = Defaults.IMAGE_TIMEOUT_SECONDS
) -> void:
	_transport = Transport.new(timeout, Defaults.DEFAULT_MAX_BODY_BYTES, logger)
	add_child(_transport)


func _exit_tree() -> void:
	cancel()


func cancel() -> void:
	_transport.cancel()


func download_image_async(session: Dictionary, id: String) -> Dictionary:
	var base := ServerAddress.normalize(str(session.get("server", "")))
	if base.is_empty() or not ServerAddress.allows_insecure(base):
		return _failure("INSECURE_SERVER", 0, "服务器地址无效")
	var payload := JSON.stringify({
		"username": str(session.get("username", "")),
		"token": str(session.get("token", "")),
		"uuid": id,
	})
	var response: Dictionary = await _transport.send_async(
		base + "/get_image",
		HTTPClient.METHOD_POST,
		PackedStringArray(["Content-Type: application/json"]),
		payload,
		_decode,
	)
	if bool(response.get("ok", false)):
		response["data"] = {
			"bytes": response.get("bytes_raw", PackedByteArray()),
		}
	return response


func _decode(
	result: int, status: int, headers: PackedStringArray, body: PackedByteArray
) -> Dictionary:
	if status >= 300 and status < 400:
		return _failure("REDIRECT_BLOCKED", status, "image endpoint must not redirect")
	if result != HTTPRequest.RESULT_SUCCESS:
		return _failure(
			"TIMEOUT" if result == HTTPRequest.RESULT_TIMEOUT else "NETWORK_ERROR",
			status,
			error_string(result),
		)
	if status < 200 or status >= 300:
		return _failure("HTTP_ERROR", status, "legacy image request failed")
	return {
		"ok": true,
		"code": "OK",
		"status": status,
		"data": {},
		"bytes_raw": body,
		"bytes": body.size(),
		"mime_type": _content_type(headers),
	}


static func _content_type(headers: PackedStringArray) -> String:
	for header in headers:
		var colon := header.find(":")
		if colon > 0 and header.left(colon).strip_edges().to_lower() == "content-type":
			return header.substr(colon + 1).strip_edges().to_lower()
	return ""


static func _failure(
	code: String, status: int = 0, detail: String = ""
) -> Dictionary:
	var result := Result.fail(code, detail)
	result["status"] = status
	return result
