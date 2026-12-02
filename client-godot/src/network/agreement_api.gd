extends Node
const Defaults = preload("res://src/network/network_defaults.gd")
const JsonRequest = preload("res://src/network/json_request.gd")
const Document = preload("res://src/domain/agreement_document.gd")
const ServerAddress = preload("res://src/domain/server_address.gd")
var _http: Node
var _log: RefCounted

func _init(timeout: float, logger: RefCounted) -> void:
	_log = logger.for_module("account")
	_http = JsonRequest.new(timeout, Defaults.AGREEMENT_MAX_BODY_BYTES, logger)
	add_child(_http)

func fetch_policy(server: String) -> Dictionary:
	var response := await _fetch(server, "/auth/agreement/policy")
	if response.ok and not response.data.get("require_acceptance") is bool:
		_log.warn("account_state", {"code": "INVALID_RESPONSE", "phase": "agreement", "detail": "require_acceptance missing"})
		return _invalid()
	return response

func fetch_document(server: String) -> Dictionary:
	var response := await _fetch(server, "/auth/agreement")
	if response.ok:
		var document := Document.validate(response.data)
		if document.is_empty():
			_log.warn("account_state", {"code": "INVALID_RESPONSE", "phase": "agreement", "detail": "agreement document invalid"})
			return _invalid()
		response.data = document
	return response

func _fetch(server: String, path: String) -> Dictionary:
	var base := ServerAddress.normalize(server)
	if base.is_empty():
		_log.warn("account_state", {"code": "INVALID_RESPONSE", "phase": "agreement", "detail": "server address invalid"})
		return _invalid()
	if not ServerAddress.allows_insecure(base):
		_log.warn("account_state", {"code": "INSECURE_SERVER", "phase": "agreement", "detail": "insecure server blocked"})
		return {"ok":false, "code":"INSECURE_SERVER", "status":0, "data":{}, "detail":"服务器地址不受信任"}
	return await _http.send(base + path, HTTPClient.METHOD_GET, {}, ["Cache-Control: no-cache"])

func cancel() -> void:
	_http.cancel()

static func _invalid() -> Dictionary:
	return {"ok":false, "code":"INVALID_RESPONSE", "status":0, "data":{}, "detail":"用户协议加载失败，请重试"}
