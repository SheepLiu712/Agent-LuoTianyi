extends RefCounted
## 服务端 HTTP 错误响应体的共用解析。FastAPI 把 HTTPException 的 detail 包在 {"detail": ...} 里；
## 503 时 detail 是对象（server/src/web/http/runtime_access.py:runtime_not_ready_detail），
## 形如 {"code": "SYSTEM_RUNTIME_NOT_READY", "message": "...", ...}，错误码在对象内层。

const MAX_MESSAGE_LENGTH := 256


## 返回 {code, detail}。503 且 detail 是带字符串 code 的对象时，取内层错误码和服务端说明；
## 其余情况原样返回调用方的 fallback_code 与 fallback_detail。
static func classify(status: int, body: PackedByteArray, fallback_code: String, fallback_detail: String) -> Dictionary:
	var result := {"code": fallback_code, "detail": fallback_detail}
	if status != 503:
		return result
	var detail := _object_detail(body)
	var code: Variant = detail.get("code")
	if not code is String or code.is_empty():
		return result
	result.code = code
	var message: Variant = detail.get("message")
	if message is String and not message.is_empty():
		result.detail = message.left(MAX_MESSAGE_LENGTH)
	return result


## 用 JSON 实例解析：非 JSON 的响应体（例如代理返回的 HTML）不会触发引擎报错。
static func _object_detail(body: PackedByteArray) -> Dictionary:
	var parser := JSON.new()
	if parser.parse(body.get_string_from_utf8()) != OK or not parser.data is Dictionary:
		return {}
	var detail: Variant = parser.data.get("detail")
	return detail if detail is Dictionary else {}
