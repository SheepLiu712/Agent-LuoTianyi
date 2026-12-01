extends RefCounted
## 账号错误信封只保留公开业务字段；不把服务端回显的凭据或验证输入传给 UI / 日志。
const KEYS := ["code", "error_code", "agreement", "agreement_version", "detail", "message",
	"version", "title", "required", "require_acceptance", "retryable"]

static func decode(result: int, status: int, body: PackedByteArray) -> Dictionary:
	if result != HTTPRequest.RESULT_SUCCESS:
		return failure("TIMEOUT" if result == HTTPRequest.RESULT_TIMEOUT else "NETWORK_ERROR", status)
	var parser := JSON.new()
	var valid := parser.parse(body.get_string_from_utf8()) == OK and parser.data is Dictionary
	if status == 200:
		return {"ok":true, "code":"OK", "status":status, "data":parser.data} if valid else failure("INVALID_RESPONSE", status)
	return _business_error(controlled(parser.data) if valid else {}, status)

static func _business_error(data: Dictionary, status: int) -> Dictionary:
	var nested: Dictionary = data.get("detail", {}) if data.get("detail") is Dictionary else {}
	var code := _code(data, _code(nested, "AUTH_REJECTED" if status == 401 else "HTTP_ERROR"))
	var response := failure(code, status, _message(data))
	response.data = data
	for key in ["error_code", "agreement", "agreement_version"]:
		if data.has(key) or nested.has(key):
			response[key] = data.get(key, nested.get(key))
	return response

static func controlled(value: Dictionary, depth: int = 0) -> Dictionary:
	var clean := {}
	if depth > 3:
		return clean
	for key in KEYS:
		var item: Variant = value.get(key)
		if item is String or item is bool:
			clean[key] = item
		elif item is Dictionary:
			clean[key] = controlled(item, depth + 1)
		elif key == "detail" and item is Array:
			clean[key] = _validation_detail(item)
	return clean

static func _validation_detail(items: Array) -> Array:
	var clean: Array = []
	for item in items:
		if not item is Dictionary: continue
		var entry := {}
		for key in ["type", "msg"]:
			if item.get(key) is String: entry[key] = item[key]
		if item.get("loc") is Array:
			entry.loc = item.loc.filter(func(value): return value is String or value is float or value is int)
		clean.append(entry)
	return clean

static func _code(data: Dictionary, fallback: String) -> String:
	for key in ["code", "error_code"]:
		if data.get(key) is String and not data[key].is_empty():
			return data[key]
	return fallback

static func _message(data: Dictionary) -> String:
	var detail: Variant = data.get("detail", "")
	if detail is String and not detail.is_empty():
		return detail
	if detail is Dictionary and detail.get("message") is String:
		return detail.message
	return str(data.get("message", ""))

static func failure(code: String, status: int = 0, detail: String = "") -> Dictionary:
	return {"ok":false, "code":code, "status":status, "detail":detail, "data":{}}
