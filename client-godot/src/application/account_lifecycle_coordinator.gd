extends RefCounted
## 账号生命周期协调器：按账号身份启停聊天、模型、动态、头像与可选扩展能力。

const Character = preload("res://src/domain/character.gd")
const Scope = preload("res://src/domain/account_scope.gd")
const ClientLog = preload("res://src/logging/client_log.gd")
const ExtensionCapability = preload("res://src/extensions/extension_capabilities.gd")
const ChatSession = preload("res://src/session/chat_session.gd")
const ModelSettingsController = preload("res://src/session/model_settings_controller.gd")
const DynamicsController = preload("res://src/session/dynamics_controller.gd")
const AvatarSync = preload("res://src/session/avatar_sync.gd")

const EVENT_ACCOUNT_LIFECYCLE := "account_lifecycle"
const PHASE_START := "start"
const PHASE_STOP := "stop"
const OUTCOME_SUCCESS := "success"
const OUTCOME_FAILURE := "failure"
const CODE_OK := "OK"
const CODE_ACCOUNT_START_FAILED := "ACCOUNT_START_FAILED"
const REASON_ACCOUNT := "account"

var _chat: ChatSession
var _models: ModelSettingsController
var _dynamics: DynamicsController
var _appearance: ExtensionCapability
var _world: ExtensionCapability
var _devices: ExtensionCapability
var _avatar: AvatarSync
var _generation := 0
var _is_active := false
var _identity := ""
var _context: Dictionary[String, Variant] = {}
var _logger: ClientLog


static func create(
	chat: ChatSession, models: ModelSettingsController, dynamics: DynamicsController, logger: ClientLog
) -> RefCounted:
	return new(chat, models, dynamics, logger)


func _init(chat: ChatSession, models: ModelSettingsController, dynamics: DynamicsController, logger: ClientLog) -> void:
	_chat = chat
	_models = models
	_dynamics = dynamics
	_logger = logger


func set_optional_services(
	appearance: ExtensionCapability, world: ExtensionCapability, devices: ExtensionCapability, avatar: AvatarSync
) -> void:
	_appearance = appearance
	_world = world
	_devices = devices
	_avatar = avatar


func start(session: Dictionary) -> Error:
	var server := str(session.get("server", ""))
	var username := str(session.get("username", ""))
	var scope := Scope.compute_key(server, username)
	var message_token := str(session.get("message_token", ""))
	var identity_seed := JSON.stringify([scope, message_token])
	var identity := identity_seed.sha256_text()
	if _is_active and _identity == identity:
		return OK

	stop()
	_identity = identity
	_generation += 1
	_context = {"scope_id": scope, "generation": _generation, "character_id": Character.DEFAULT_ID}
	# 聊天握着 transport 边界：必须先就绪，其他控制器才能观察新账号。
	var result: Error = _chat.start(session)
	if result != OK:
		_log(PHASE_START, OUTCOME_FAILURE, result)
		_stop_resources(false)
		return result

	_models.start_async(session)
	_dynamics.start_async(session)
	if _avatar != null:
		_avatar.start(session)
	_start_capabilities()
	_is_active = true
	_log(PHASE_START, OUTCOME_SUCCESS, OK)
	return OK


func get_context() -> Dictionary:
	return _context.duplicate(true)


func stop() -> void:
	if not _is_bound():
		return
	_stop_resources(true)


func _start_capabilities() -> void:
	for capability: ExtensionCapability in _capabilities():
		if capability == null:
			continue
		var declared: Dictionary = {}
		if capability.has_method("get_capabilities"):
			var raw: Variant = capability.call("get_capabilities")
			declared = raw if raw is Dictionary else {}
		if declared.get(ExtensionCapability.AVAILABLE, true) == false:
			# 未实现的扩展点是设计内状态，不按失败刷 WARN。
			_log(PHASE_START, OUTCOME_SUCCESS, OK, "INFO", "capability_unavailable", _capability_id(capability))
			continue
		var result: Error = capability.start(get_context())
		if result != OK:
			_log(PHASE_START, OUTCOME_FAILURE, result, "WARN", "capability_start", _capability_id(capability))


func _stop_resources(log_stop: bool) -> void:
	_is_active = false
	_identity = ""
	_context.clear()
	for capability: ExtensionCapability in _capabilities():
		if capability != null:
			capability.stop()
	if _avatar != null:
		_avatar.stop()
	for controller: Node in [_models, _dynamics, _chat]:
		if is_instance_valid(controller):
			controller.stop()
	if log_stop:
		_log(PHASE_STOP, OUTCOME_SUCCESS, OK)


func _capabilities() -> Array[ExtensionCapability]:
	return [_appearance, _world, _devices]


func _capability_id(capability: ExtensionCapability) -> String:
	var script := capability.get_script() as Script
	if script != null and not script.resource_path.is_empty():
		return script.resource_path.get_file().get_basename()
	return capability.get_class()


func _is_bound() -> bool:
	return _is_active or not _context.is_empty() or not _identity.is_empty()


func _log(
	phase: String,
	outcome: String,
	result: Error,
	level_override: String = "",
	reason: String = REASON_ACCOUNT,
	capability: String = ""
) -> void:
	if _logger == null:
		return
	var code := CODE_OK if result == OK else CODE_ACCOUNT_START_FAILED
	var level := level_override if not level_override.is_empty() else "INFO" if result == OK else "ERROR"
	var fields := {
		"phase": phase,
		"reason": reason,
		"outcome": outcome,
		"code": code,
		"level": level,
	}
	if not capability.is_empty():
		fields["capability"] = capability
	_logger.record_as("business", EVENT_ACCOUNT_LIFECYCLE, fields)
