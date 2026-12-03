extends "res://src/extensions/extension_capabilities.gd"
## 世界交互扩展的插件边界：当前是未实现的扩展点，只保留生命周期与能力声明。

const Result = preload("res://src/domain/result.gd")
const Capabilities = preload("res://src/extensions/extension_capabilities.gd")

signal interaction_received(event: Dictionary)
signal request_completed(request_id: String, result: Dictionary)


func get_capabilities() -> Dictionary:
	return {
		Capabilities.AVAILABLE: false,
		Capabilities.STATE: false,
		Capabilities.ACTION: false,
		Capabilities.EVENTS: false,
	}


func start(_context: Dictionary) -> Error:
	return ERR_UNAVAILABLE


func apply_state(_state: Dictionary) -> Dictionary:
	return Result.fail("NOT_IMPLEMENTED", "世界状态扩展尚未实现")


func request_action(_request_id: String, _action: Dictionary) -> Dictionary:
	return Result.fail("NOT_IMPLEMENTED", "世界动作扩展尚未实现")


func cancel(_request_id: String) -> void:
	pass


func stop() -> void:
	pass
