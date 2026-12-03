extends "res://src/extensions/extension_capabilities.gd"
## 外观扩展的插件边界：当前是未实现的扩展点，只保留生命周期与能力声明。

const Result = preload("res://src/domain/result.gd")
const Capabilities = preload("res://src/extensions/extension_capabilities.gd")

signal request_completed(request_id: String, result: Dictionary)
signal state_changed(state: Dictionary)


func get_capabilities() -> Dictionary:
	return {
		Capabilities.AVAILABLE: false,
		Capabilities.CHANGE: false,
	}


func start(_context: Dictionary) -> Error:
	return ERR_UNAVAILABLE


func get_state() -> Dictionary:
	return {}


func request_change(
	_request_id: String,
	_character_id: String,
	_resource_id: String,
	_origin: String
) -> Dictionary:
	return Result.fail("NOT_IMPLEMENTED", "外观扩展尚未实现")


func cancel(_request_id: String) -> void:
	pass


func stop() -> void:
	pass
