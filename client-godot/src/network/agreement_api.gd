extends Node
## 用户协议读取：策略与文档两条路由，文档结构校验委托 AgreementDocument。

const Defaults = preload("res://src/network/network_defaults.gd")
const JsonRequest = preload("res://src/network/json_request.gd")
const AgreementDocument = preload("res://src/domain/agreement_document.gd")
const ServerAddress = preload("res://src/domain/server_address.gd")
const Result = preload("res://src/domain/result.gd")

const POLICY_ROUTE := "/auth/agreement/policy"
const DOCUMENT_ROUTE := "/auth/agreement"

var _http: JsonRequest
var _log: RefCounted


func _init(timeout: float, logger: RefCounted) -> void:
	_log = logger.create_module_logger("account")
	_http = JsonRequest.new(timeout, Defaults.AGREEMENT_MAX_BODY_BYTES, logger)
	add_child(_http)


func _exit_tree() -> void:
	cancel()


func cancel() -> void:
	_http.cancel()


static func _invalid(
	code: String = "INVALID_RESPONSE",
	detail: String = "用户协议加载失败，请重试"
) -> Dictionary:
	return Result.fail(code, detail)


func fetch_policy_async(server: String) -> Dictionary:
	var response: Dictionary = await _fetch_async(server, POLICY_ROUTE)
	if not is_inside_tree():
		return _invalid("CANCELLED", "客户端已离开场景树")
	if bool(response.get("ok", false)):
		var data: Dictionary = response.get("data", {})
		if not data.get("require_acceptance") is bool:
			_warn_invalid("require_acceptance missing")
			return _invalid()
	return response


func fetch_document_async(server: String) -> Dictionary:
	var response: Dictionary = await _fetch_async(server, DOCUMENT_ROUTE)
	if not is_inside_tree():
		return _invalid("CANCELLED", "客户端已离开场景树")
	if bool(response.get("ok", false)):
		var payload: Variant = response.get("data")
		if not payload is Dictionary:
			_warn_invalid("agreement document missing")
			return _invalid()
		var payload_dict: Dictionary = payload
		var document := AgreementDocument.validate(payload_dict)
		if document.is_empty():
			_warn_invalid("agreement document invalid")
			return _invalid()
		response["data"] = document
	return response


func _fetch_async(server: String, path: String) -> Dictionary:
	var base := ServerAddress.normalize(server)
	if base.is_empty():
		_warn_invalid("server address invalid")
		return _invalid()
	if not ServerAddress.allows_insecure(base):
		_warn_invalid("insecure server blocked", "INSECURE_SERVER")
		return _invalid("INSECURE_SERVER", "服务器地址不受信任")
	return await _http.send_async(
		base + path,
		HTTPClient.METHOD_GET,
		{},
		PackedStringArray(["Cache-Control: no-cache"]),
	)


func _warn_invalid(detail: String, code: String = "INVALID_RESPONSE") -> void:
	_log.warn("account_state", {
		"code": code,
		"phase": "agreement",
		"detail": detail,
	})
