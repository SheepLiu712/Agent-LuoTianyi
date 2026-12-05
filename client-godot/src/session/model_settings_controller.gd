extends Node
## 拉取模型用途、恢复并校验本地配置，向设置页发布模型配置状态。

signal changed(state: Dictionary)

enum Phase { IDLE, LOADING, READY, ERROR }

const ServerAddress = preload("res://src/domain/server_address.gd")
const JsonRequest = preload("res://src/network/json_request.gd")
const ModelConfigStore = preload("res://src/storage/model_config_store.gd")
const ClientLog = preload("res://src/logging/client_log.gd")
const ModuleLogger = preload("res://src/logging/module_logger.gd")
const MODEL_KINDS: Array[String] = ["llm", "vlm", "audio"]
const DEFAULT_PROVIDER := "OpenAI 兼容"
const CODE_OK := "OK"
const CODE_INVALID_RESPONSE := "INVALID_RESPONSE"
const CODE_INVALID_CONFIG := "INVALID_CONFIG"
const CODE_UNKNOWN_MODEL_TYPE := "UNKNOWN_MODEL_TYPE"
const CODE_MODEL_KIND_MISMATCH := "MODEL_KIND_MISMATCH"
const CODE_STREAMING_NOT_SUPPORTED := "STREAMING_NOT_SUPPORTED"
const CODE_MODEL_FIELDS_REQUIRED := "MODEL_FIELDS_REQUIRED"
const CODE_MODEL_CAPABILITY_MISMATCH := "MODEL_CAPABILITY_MISMATCH"
const PHASE_NAMES: Dictionary[int, String] = {
	Phase.IDLE: "idle",
	Phase.LOADING: "loading",
	Phase.READY: "ready",
	Phase.ERROR: "error",
}

var _http: JsonRequest
var _store: ModelConfigStore
var _logger: ClientLog
var _types: Dictionary[String, Dictionary] = {}
var _configs: Dictionary[String, Dictionary] = {}
var _state := {"phase": Phase.IDLE, "code": "", "count": 0}
var _generation := 0
var _scope: Dictionary = {}
var _is_exiting := false


func _init(http: JsonRequest, store: ModelConfigStore, logger: ClientLog) -> void:
	_http = http
	_store = store
	_logger = logger
	if http.get_parent() == null:
		add_child(http)


func _exit_tree() -> void:
	_is_exiting = true
	stop()


func start_async(session: Dictionary) -> void:
	stop()
	_scope = session.duplicate(true)
	var generation := _generation
	var base := ServerAddress.normalize(str(session.get("server", "")))
	_store.set_scope(base, str(session.get("username", "")))
	_state["phase"] = Phase.LOADING
	_notify()
	var result: Dictionary = await _http.send_idempotent_async(
		base + "/llm/client-model-types", HTTPClient.METHOD_GET
	)
	if generation != _generation:
		return
	var data: Dictionary = result.get("data", {})
	var items: Variant = data.get("types")
	if not result.get("ok", false) or not items is Array:
		_state = {
			"phase": Phase.ERROR,
			"count": 0,
			"code": result.get("code", CODE_INVALID_RESPONSE) if not result.get("ok", false) else CODE_INVALID_RESPONSE,
		}
		_notify()
		return
	var types := _parse_types(items)
	if types.size() != items.size():
		_state = {"phase": Phase.ERROR, "code": CODE_INVALID_RESPONSE, "count": 0}
		_notify()
		return
	_types = types
	var code := _restore_configs()
	_state = {"phase": Phase.READY, "code": code, "count": _types.size()}
	_notify()


func reload_async() -> void:
	if not _scope.is_empty():
		await start_async(_scope.duplicate(true))


func get_types() -> Array[Dictionary]:
	var result: Array[Dictionary] = []
	for type in _types.values():
		result.append(type.duplicate(true))
	return result


func get_config(type_id: String) -> Dictionary:
	return _configs.get(type_id, {}).duplicate(true)


func get_state() -> Dictionary:
	return _state.duplicate()


func validate(type_id: String, config: Dictionary) -> Dictionary:
	if not _types.has(type_id):
		return {"ok": false, "code": CODE_UNKNOWN_MODEL_TYPE}
	if not _is_valid_config_fields(config):
		return {"ok": false, "code": CODE_INVALID_CONFIG}
	if config.get("model_kind") != _types[type_id].get("model_kind"):
		return {"ok": false, "code": CODE_MODEL_KIND_MISMATCH}
	var params: Dictionary = config.get("params", {})
	# 仅允许省略 stream 或显式 false；非法类型不能被默认为非流式。
	if (
		(params.has("stream") and (not params.get("stream") is bool or params.get("stream") != false))
		or params.has("stream_options")
	):
		return {"ok": false, "code": CODE_STREAMING_NOT_SUPPORTED}
	if config.get("enabled", false):
		return _validate_enabled(type_id, config)
	return {"ok": true, "code": CODE_OK}


func save(type_id: String, config: Dictionary, allow_plain: bool = false) -> Dictionary:
	var valid := validate(type_id, config)
	if not valid.get("ok", false):
		return valid
	var result: Dictionary = _store.save(type_id, config, allow_plain)
	if result.get("ok", false):
		_configs[type_id] = config.duplicate(true)
	_state["code"] = result.get("code", "")
	_notify()
	return result


func get_enabled_types() -> Array[String]:
	var result: Array[String] = []
	for id in _types:
		var config: Dictionary = _configs.get(id, {})
		if config.get("enabled", false) and validate(id, config).get("ok", false):
			result.append(id)
	return result


func copy_config(source: Dictionary, target_id: String) -> Dictionary:
	if not _types.has(target_id):
		return {}
	var result := source.duplicate(true)
	result["model_kind"] = _types[target_id].get("model_kind", "")
	return result


func stop() -> void:
	_scope.clear()
	_generation += 1
	_http.cancel()
	_store.set_scope("", "")
	_types.clear()
	_configs.clear()
	_state = {"phase": Phase.IDLE, "code": "", "count": 0}
	_notify()


func _default(type: Dictionary) -> Dictionary:
	return {
		"enabled": false,
		"provider": DEFAULT_PROVIDER,
		"base_url": "",
		"api_key": "",
		"model": "",
		"model_kind": type.get("model_kind", ""),
		"model_capabilities": {"can_use_json": false, "can_enable_thinking": false},
		"params": {},
	}


func _notify() -> void:
	if _is_exiting:
		return
	if _logger != null:
		var has_error: bool = _state.get("code", "") not in ["", CODE_OK]
		var fields := {
			"phase": PHASE_NAMES.get(_state.get("phase", Phase.IDLE), "idle"),
			"code": _state.get("code", ""),
			"level": ModuleLogger.LEVEL_WARN if has_error else ModuleLogger.LEVEL_INFO,
		}
		fields["count"] = _state.get("count", 0)
		_logger.record_as("business", "settings_models", fields)
	changed.emit(get_state())


func _is_valid_config_fields(config: Dictionary) -> bool:
	if not config.get("enabled") is bool or not config.get("params") is Dictionary:
		return false
	var capabilities: Variant = config.get("model_capabilities")
	if not capabilities is Dictionary:
		return false
	for field in ["provider", "base_url", "api_key", "model", "model_kind"]:
		if not config.get(field) is String:
			return false
	for flag in ["can_use_json", "can_enable_thinking"]:
		if not capabilities.get(flag) is bool:
			return false
	return true


func _validate_enabled(type_id: String, config: Dictionary) -> Dictionary:
	var base_url: String = config.get("base_url", "")
	if (
		str(config.get("provider", "")).strip_edges().is_empty()
		or ServerAddress.normalize(base_url).is_empty()
		or not ServerAddress.allows_insecure(base_url)
		or str(config.get("api_key", "")).strip_edges().is_empty()
		or str(config.get("model", "")).strip_edges().is_empty()
	):
		return {"ok": false, "code": CODE_MODEL_FIELDS_REQUIRED}
	var type: Dictionary = _types[type_id]
	var capabilities: Dictionary = config.get("model_capabilities", {})
	if (
		(type.get("requires_json", false) and not capabilities.get("can_use_json", false))
		or (type.get("requires_thinking", false) and not capabilities.get("can_enable_thinking", false))
	):
		return {"ok": false, "code": CODE_MODEL_CAPABILITY_MISMATCH}
	return {"ok": true, "code": CODE_OK}


func _parse_types(items: Array) -> Dictionary[String, Dictionary]:
	var types: Dictionary[String, Dictionary] = {}
	for item: Variant in items:
		if not _is_valid_model_type(item):
			return {}
		var type: Dictionary = item
		var id: String = type.get("id", "")
		if types.has(id) or not type.get("description") is String:
			return {}
		types[id] = type.duplicate(true)
	return types


func _is_valid_model_type(item: Variant) -> bool:
	if not item is Dictionary:
		return false
	var id: Variant = item.get("id")
	var name: Variant = item.get("name")
	if not id is String or id.is_empty() or not name is String or name.is_empty():
		return false
	return (
		item.get("model_kind") in MODEL_KINDS
		and item.get("requires_json") is bool
		and item.get("requires_thinking") is bool
	)


func _restore_configs() -> String:
	var code := CODE_OK
	for id in _types:
		var config := _default(_types[id])
		var stored: Dictionary = _store.read(id)
		var stored_config: Dictionary = stored.get("config", {})
		config.merge(stored_config, true)
		if not validate(id, config).get("ok", false):
			config["enabled"] = false
			config["model_kind"] = _types[id].get("model_kind", "")
			if not validate(id, config).get("ok", false):
				config = _default(_types[id])
			code = CODE_INVALID_CONFIG
		_configs[id] = config
		if not stored.get("ok", false) and stored.get("code") != ModelConfigStore.CODE_NOT_FOUND:
			code = str(stored.get("code", CODE_INVALID_CONFIG))
	return code
