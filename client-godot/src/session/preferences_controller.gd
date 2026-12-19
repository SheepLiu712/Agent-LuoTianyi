extends Node
## 管理服务端相处偏好、编辑草稿与保存状态；退出时使在途响应失效。

signal state_changed(state: Dictionary)

enum Phase { IDLE, LOADING, SAVING, READY, ERROR }

const ServerAddress = preload("res://src/domain/server_address.gd")
const JsonRequest = preload("res://src/network/json_request.gd")
const ClientLog = preload("res://src/logging/client_log.gd")
const ModuleLogger = preload("res://src/logging/module_logger.gd")
const CODE_OK := "OK"
const CODE_INVALID_RESPONSE := "INVALID_RESPONSE"
const PHASE_NAMES: Dictionary[int, String] = {
	Phase.IDLE: "idle",
	Phase.LOADING: "loading",
	Phase.SAVING: "saving",
	Phase.READY: "ready",
	Phase.ERROR: "error",
}
const FIELDS := ["address", "expression", "wish", "proposal"]
var _discard_after_save := false
var _rejected: Dictionary = {}
var _revision := ""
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
	if _session.is_empty() or _state.phase in [Phase.LOADING, Phase.SAVING]:
		return
	var generation := _generation
	_state.phase = Phase.LOADING
	_state.feedback = {}
	_notify()
	var reply := await _post("get", {})
	if generation != _generation:
		return
	if reply.get("effective") is Dictionary:
		_accept(reply, "")
	else:
		_state.phase = Phase.ERROR
		_state.feedback = {"message": "读取失败，请重新读取。"}
	_notify()


func edit(fields: Dictionary) -> void:
	if _state.phase != Phase.READY:
		return
	_state.fields.merge(fields, true)
	_state.feedback = {}
	_notify()


func discard() -> void:
	if _state.phase == Phase.SAVING:
		_discard_after_save = true
		return
	_state.fields = _baseline.duplicate()
	_state.feedback = {}
	_rejected.clear()
	_notify()


func _changes() -> Dictionary:
	var result := {}
	for key: String in FIELDS:
		var value := str(_state.fields.get(key, ""))
		if value.strip_edges().is_empty() or value == _baseline.get(key) or value == _rejected.get(key):
			continue
		if key != "proposal" or value != _state.get("effective", {}).get("agreement"):
			result[key] = value
	return result


func save_async(clear_key := "", retry_key := "") -> void:
	if _state.phase != Phase.READY:
		return
	var generation := _generation
	var changes := _changes()
	if not retry_key.is_empty():
		changes = {}
		changes[retry_key] = _state.fields[retry_key]
	if changes.is_empty() and clear_key.is_empty():
		return
	var rid := Crypto.new().generate_random_bytes(16).hex_encode()
	var body := {"base_revision": _revision, "request_id": rid}
	var action := "submit"
	if clear_key.is_empty():
		body.changes = changes
	else:
		action = "clear"
		body.target = "agreement" if clear_key == "proposal" else clear_key
	_state.phase = Phase.SAVING
	_state.feedback = {}
	_notify()
	var reply := await _post(action, body)
	if generation != _generation:
		return
	reply = await _recover(reply, rid, generation)
	if generation != _generation:
		return
	if reply.get("effective") is Dictionary:
		_accept(reply, clear_key)
	else:
		_state.feedback = reply if not reply.is_empty() else {"message": "无法确认结果，请重新读取并核对草稿。"}
		_state.phase = Phase.ERROR if reply.get("code", "") in ["", "CONFLICT", "UNAVAILABLE", "PROCESSING"] else Phase.READY
	if _discard_after_save:
		_discard_after_save = false
		discard()
		return
	_notify()


func _accept(reply: Dictionary, clear_key: String) -> void:
	var effective: Dictionary = reply.effective
	_revision = str(reply.revision)
	for key: String in FIELDS:
		var choice: String = reply.get("decisions", {}).get(key, "")
		var value: String = effective.get(key) if effective.get(key) is String else ""
		if choice == "rejected":
			_rejected[key] = _state.fields[key]
		elif choice == "accepted" or (key == clear_key and key != "proposal"):
			_rejected.erase(key)
			_state.fields[key] = value
		elif _state.fields.get(key) == _baseline.get(key):
			_state.fields[key] = value
		_baseline[key] = value
	_state.effective = effective
	_state.feedback = reply
	_state.phase = Phase.READY


func _post(action: String, payload: Dictionary) -> Dictionary:
	payload.merge({"username": _session.username, "token": _session.message_token, "character_id": "luotianyi"})
	var result := await _http.send_async(_session.server + "/preference/v2/" + action, HTTPClient.METHOD_POST, payload)
	if result.get("ok") and result.get("data") is Dictionary:
		return result.data
	return {}


func get_state() -> Dictionary:
	return _state.duplicate(true)


func stop() -> void:
	_generation += 1
	_discard_after_save = false
	_http.cancel()
	_session = {}
	_baseline = {}
	_rejected.clear()
	_revision = ""
	_state = {"phase": Phase.IDLE, "fields": {}, "dirty": false, "can_save": false, "code": ""}
	_notify()


func _notify() -> void:
	if _is_exiting:
		return
	_state.dirty = _state.phase == Phase.SAVING or not _changes().is_empty()
	_state.rejected = _rejected.duplicate()
	_state.code = _state.get("feedback", {}).get("code", "")
	_state["can_save"] = _state.get("phase") == Phase.READY and not _changes().is_empty()
	if _logger != null:
		var has_error: bool = _state.get("code", "") not in ["", CODE_OK]
		var fields := {
			"phase": PHASE_NAMES.get(_state.get("phase", Phase.IDLE), "idle"),
			"code": _state.get("code", ""),
			"level": ModuleLogger.LEVEL_WARN if has_error else ModuleLogger.LEVEL_INFO,
		}
		_logger.record_as("business", "settings_preference", fields)
	state_changed.emit(get_state())


func _recover(reply: Dictionary, rid: String, generation: int) -> Dictionary:
	for attempt in range(32):
		if not reply.is_empty() and reply.get("code") != "PROCESSING":
			break
		if attempt > 0:
			await get_tree().create_timer(1.0).timeout
			if generation != _generation:
				return {}
		reply = await _post("result", {"request_id": rid})
		if generation != _generation:
			return {}
		if reply.is_empty():
			break
	return reply
