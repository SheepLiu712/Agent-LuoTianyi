extends Node
## 管理服务端相处偏好、编辑草稿与保存状态；退出时使在途响应失效。

signal state_changed(state: Dictionary)

enum Phase { IDLE, LOADING, SAVING, READY, ERROR }

const ServerAddress = preload("res://src/domain/server_address.gd")
const JsonRequest = preload("res://src/network/json_request.gd")
const ClientLog = preload("res://src/logging/client_log.gd")
const ModuleLogger = preload("res://src/logging/module_logger.gd")
const DEFAULT_RELATIONSHIP := "朋友"
const DEFAULT_SPEAKING_STYLE := "活泼可爱"
const CODE_OK := "OK"
const CODE_INVALID_RESPONSE := "INVALID_RESPONSE"
const PHASE_NAMES: Dictionary[int, String] = {
	Phase.IDLE: "idle",
	Phase.LOADING: "loading",
	Phase.SAVING: "saving",
	Phase.READY: "ready",
	Phase.ERROR: "error",
}
const FIELDS: Array[String] = ["relationship", "speaking_style", "personality_text", "custom_context"]
var _http: JsonRequest
var _logger: ClientLog
var _session: Dictionary = {}
var _generation := 0
var _is_exiting := false
var _baseline: Dictionary = {}
var _state := {"phase": Phase.IDLE, "fields": {}, "dirty": false, "can_save": false, "code": ""}


func _init(http: JsonRequest, logger: ClientLog) -> void:
	_http = http
	_logger = logger
	if http.get_parent() == null:
		add_child(http)


func _exit_tree() -> void:
	_is_exiting = true
	stop()


func start_async(session: Dictionary) -> void:
	stop()
	_session = session.duplicate(true)
	_session["server"] = ServerAddress.normalize(str(session.get("server", "")))
	await reload_async()


func reload_async() -> void:
	if _state.get("dirty") or _state.get("phase") in [Phase.LOADING, Phase.SAVING] or _session.is_empty():
		return
	var generation := _generation
	_state["phase"] = Phase.LOADING
	_notify()
	var response: Dictionary = await _fetch_preferences_async()
	if generation != _generation:
		return
	if not response.get("ok"):
		_state["phase"] = Phase.ERROR
		_state["code"] = response.get("code", "")
	else:
		_baseline = _fields(response.get("data", {}).get("preferences", {}))
		_state["fields"] = _baseline.duplicate(true)
		_state["phase"] = Phase.READY
		_state["code"] = CODE_OK
	_notify()


func edit(fields: Dictionary) -> void:
	if _state.get("phase") != Phase.READY:
		return
	for key in FIELDS:
		if fields.get(key) is String:
			_state.get("fields")[key] = fields.get(key, "")
	_state["dirty"] = _state.get("fields", {}) != _baseline
	_notify()


func discard() -> void:
	if _state.get("phase") != Phase.READY:
		return
	_state["fields"] = _baseline.duplicate(true)
	_state["dirty"] = false
	_notify()


func save_async() -> void:
	if not _state.get("can_save"):
		return
	var generation := _generation
	var draft: Dictionary = _state.get("fields", {}).duplicate(true)
	_state["phase"] = Phase.SAVING
	_notify()
	var response: Dictionary = await _fetch_preferences_async()
	if generation != _generation:
		return
	if response.get("ok"):
		var merged := _merge_preferences(response.get("data", {}).get("preferences", {}), draft)
		var body := _auth()
		body["preferences"] = merged
		response = await _http.send_async(
			_session.get("server") + "/preference/overwrite", HTTPClient.METHOD_POST, body
		)
		if generation != _generation:
			return
		if response.get("ok") and response.get("data", {}).get("status") == "success":
			_baseline = _fields(merged)
			_state["fields"] = _baseline.duplicate(true)
			_state["dirty"] = false
		elif response.get("ok"):
			response = {"ok": false, "code": CODE_INVALID_RESPONSE}
	_state["phase"] = Phase.READY
	_state["code"] = response.get("code", "")
	_notify()


func get_state() -> Dictionary:
	return _state.duplicate(true)


func stop() -> void:
	_generation += 1
	_http.cancel()
	_session = {}
	_baseline = {}
	_state = {"phase": Phase.IDLE, "fields": {}, "dirty": false, "can_save": false, "code": ""}
	_notify()


func _fetch_preferences_async() -> Dictionary:
	var result: Dictionary = await _http.send_idempotent_async(
		_session.get("server") + "/preference/get", HTTPClient.METHOD_POST, _auth()
	)
	if result.get("ok") and not result.get("data", {}).get("preferences") is Dictionary:
		return {"ok": false, "code": CODE_INVALID_RESPONSE}
	return result


func _auth() -> Dictionary:
	return {"username": _session.get("username", ""), "token": _session.get("message_token", "")}


func _fields(preferences: Dictionary) -> Dictionary:
	var result := {
		"relationship": DEFAULT_RELATIONSHIP,
		"speaking_style": DEFAULT_SPEAKING_STYLE,
		"personality_text": "",
		"custom_context": ""
	}
	for key in ["relationship", "speaking_style", "custom_context"]:
		if preferences.get(key) is String and not preferences.get(key, "").is_empty():
			result[key] = preferences.get(key, "")
	if preferences.get("personality_traits") is Array:
		var traits: Array[String] = []
		for item: Variant in preferences.get("personality_traits", []):
			if item is String:
				traits.append(item)
		result["personality_text"] = "，".join(traits)
	elif preferences.get("#sym:personality_text") is String:
		result["personality_text"] = preferences.get("#sym:personality_text", "")
	return result


func _notify() -> void:
	if _is_exiting:
		return
	_state["can_save"] = _state.get("phase") == Phase.READY and _state.get("dirty", false)
	if _logger != null:
		var has_error: bool = _state.get("code", "") not in ["", CODE_OK]
		var fields := {
			"phase": PHASE_NAMES.get(_state.get("phase", Phase.IDLE), "idle"),
			"code": _state.get("code", ""),
			"level": ModuleLogger.LEVEL_WARN if has_error else ModuleLogger.LEVEL_INFO,
		}
		_logger.record_as("business", "settings_preference", fields)
	state_changed.emit(get_state())


func _merge_preferences(preferences: Dictionary, draft: Dictionary) -> Dictionary:
	var merged: Dictionary = preferences.duplicate(true)
	for key in FIELDS:
		if draft.get(key) == _baseline.get(key):
			continue
		var value: String = str(draft.get(key, "")).strip_edges()
		if key == "personality_text":
			_merge_traits(merged, value)
		else:
			var is_default_relationship: bool = key == "relationship" and value == DEFAULT_RELATIONSHIP
			var is_default_style: bool = key == "speaking_style" and value == DEFAULT_SPEAKING_STYLE
			merged[key] = "" if is_default_relationship or is_default_style else value
	return merged


func _merge_traits(merged: Dictionary, value: String) -> void:
	var traits: Array[String] = []
	for part in value.replace("，", ",").replace("、", ",").replace("\n", ",").replace("\r", ",").split(","):
		if not part.strip_edges().is_empty():
			traits.append(part.strip_edges())
	merged["personality_traits"] = traits
	merged["#sym:personality_text"] = "，".join(traits)
