extends "res://src/extensions/extension_capabilities.gd"
## 设备控制扩展的插件边界：当前是未实现的扩展点，只保留生命周期与能力声明。

const Result = preload("res://src/domain/result.gd")
const Capabilities = preload("res://src/extensions/extension_capabilities.gd")

signal state_changed(state: Dictionary)
signal event_received(event: Dictionary)
signal request_completed(request_id: String, result: Dictionary)


func get_capabilities() -> Dictionary:
	return {
		Capabilities.AVAILABLE: false,
		Capabilities.CONTROL: false,
		Capabilities.EVENTS: false,
	}


func start(_context: Dictionary) -> Error:
	return ERR_UNAVAILABLE


func request_control(
	_request_id: String, _device_id: String, _intent: Dictionary
) -> Dictionary:
	return Result.fail("NOT_IMPLEMENTED", "设备扩展尚未实现")


func cancel(_request_id: String) -> void:
	pass


func stop() -> void:
	pass
