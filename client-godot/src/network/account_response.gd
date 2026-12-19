extends RefCounted
## 账号错误信封只保留公开业务字段；不把服务端回显的凭据或验证输入传给 UI / 日志。

const Result = preload("res://src/domain/result.gd")

const KEYS: Array[String] = [
	"code", "error_code", "agreement", "agreement_version", "detail", "message",
	"version", "title", "required", "require_acceptance", "retryable",
]


static func decode(result: int, status: int, body: PackedByteArray) -> Dictionary:
	if result != HTTPRequest.RESULT_SUCCESS:
		return create_failure(
			"TIMEOUT" if result == HTTPRequest.RESULT_TIMEOUT else "NETWORK_ERROR",
			status,
		)
	var parser := JSON.new()
	var valid := (
		parser.parse(body.get_string_from_utf8()) == OK
		and parser.data is Dictionary
	)
	if status == 200:
		if not valid:
			return create_failure("INVALID_RESPONSE", status)
		var success := Result.ok(parser.data)
		success["status"] = status
		return success
	return _business_error(_controlled(parser.data) if valid else {}, status)


static func _business_error(data: Dictionary, status: int) -> Dictionary:
	var detail_value: Variant = data.get("detail")
	var nested: Dictionary = detail_value if detail_value is Dictionary else {}
	var code := _code(
		data,
		_code(nested, "AUTH_REJECTED" if status == 401 else "HTTP_ERROR"),
	)
	var response := create_failure(code, status, _message(data))
	response["data"] = data
	for key in ["error_code", "agreement", "agreement_version"]:
		if data.has(key) or nested.has(key):
			response[key] = data.get(key, nested.get(key))
	return response


static func _controlled(value: Dictionary, depth: int = 0) -> Dictionary:
	var clean: Dictionary = {}
	if depth > 3:
		return clean
	for key in KEYS:
		var item: Variant = value.get(key)
		if item is String or item is bool:
			clean[key] = item
		elif item is Dictionary:
			clean[key] = _controlled(item, depth + 1)
		elif key == "detail" and item is Array:
			clean[key] = _validation_detail(item)
	return clean


static func _validation_detail(items: Array) -> Array[Dictionary]:
	var clean: Array[Dictionary] = []
	for item in items:
		if not item is Dictionary:
			continue
		var entry: Dictionary = {}
		for key in ["type", "msg"]:
			if item.get(key) is String:
				entry[key] = item[key]
		var loc: Variant = item.get("loc")
		if loc is Array:
			entry["loc"] = loc.filter(
				func(value: Variant) -> bool:
					return value is String or value is float or value is int
			)
		clean.append(entry)
	return clean


static func _code(data: Dictionary, fallback: String) -> String:
	for key in ["code", "error_code"]:
		var value: Variant = data.get(key)
		if value is String and not value.is_empty():
			return str(value)
	return fallback


static func _message(data: Dictionary) -> String:
	var detail: Variant = data.get("detail", "")
	if detail is String and not detail.is_empty():
		return detail
	if detail is Dictionary and detail.get("message") is String:
		return str(detail.get("message", ""))
	return str(data.get("message", ""))


static func create_failure(
	code: String, status: int = 0, detail: String = ""
) -> Dictionary:
	var result := Result.fail(code, detail)
	result["status"] = status
	return result
