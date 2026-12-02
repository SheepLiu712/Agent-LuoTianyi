extends RefCounted
const Character = preload("res://src/domain/character.gd")
const Scope = preload("res://src/domain/account_scope.gd")
var _chat: Node
var _models: Node
var _dynamics: Node
var _appearance: Resource
var _world: Resource
var _devices: Resource
var _avatar: Node
var _generation := 0
var _active := false
var _has_resources := false
var _identity := ""
var _context: Dictionary = {}
var _logger: RefCounted

func _init(chat: Node, models: Node, dynamics: Node, logger: RefCounted, appearance: Resource = null, world: Resource = null, devices: Resource = null, avatar: Node = null) -> void:
	_chat = chat
	_models = models
	_dynamics = dynamics
	_logger = logger
	_appearance = appearance
	_world = world
	_devices = devices
	_avatar = avatar

func start(session: Dictionary) -> Error:
	var scope := Scope.compute_key(session.server,session.username)
	var identity := JSON.stringify([scope,session.get("message_token","")]).sha256_text()
	if _active and _identity == identity: return OK
	stop()
	_identity = identity
	_generation += 1
	_context = {"scope_id":scope,"generation":_generation,"character_id":Character.DEFAULT_ID}
	_has_resources = true
	# 聊天握着 transport 边界：必须先就绪，动态/历史/模型控制器才能观察新账号。
	var result: Error = _chat.start(session)
	if result != OK:
		_log("start", "failure", result)
		stop()
		return result
	_models.start(session)
	_dynamics.start(session)
	# 头像只跟着账号走：换账号时先清空再读新账号的那一张。
	if _avatar != null: _avatar.start(session)
	_start_capabilities()
	_active = true
	_log("start", "success", OK)
	return OK

## 预留扩展能力不纳入报错体系，仅随账号生命周期启动/停止。
func _start_capabilities() -> void:
	for capability in [_appearance, _world, _devices]:
		if capability != null:
			capability.start(get_context())

func get_context() -> Dictionary:
	return _context.duplicate(true)

func stop() -> void:
	if not _has_resources and not _active and _context.is_empty() and _identity.is_empty():
		return
	_active = false
	_identity = ""
	_context.clear()
	for capability in [_appearance,_world,_devices]:
		if capability != null: capability.stop()
	if _avatar != null: _avatar.stop()
	for controller in [_models,_dynamics,_chat]:
		if is_instance_valid(controller): controller.stop()
	_has_resources = false
	_log("stop", "success", OK)

func _log(action: String, outcome: String, result: Error) -> void:
	_logger.record_as("business", "account_lifecycle", {"phase":action, "reason":"account", "outcome":outcome,
		"code":"OK" if result == OK else "ACCOUNT_START_FAILED",
		"level":"ERROR" if result != OK else "INFO"})
