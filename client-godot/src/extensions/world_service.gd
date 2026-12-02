extends Resource
## 预留扩展边界（尚未实现，当前主要由契约测试覆盖；start/stop 有生产调用需保留）。
signal interaction_received(event: Dictionary)
signal completed(request_id: String, result: Dictionary)
func get_capabilities() -> Dictionary:
	return {"available":false,"state":false,"action":false,"events":false}
func start(_context: Dictionary) -> Error:
	return ERR_UNAVAILABLE
func apply_state(_state: Dictionary) -> Dictionary:
	return {"ok":false,"code":"NOT_IMPLEMENTED"}
func request_action(_request_id: String, _action: Dictionary) -> Dictionary:
	return {"ok":false,"code":"NOT_IMPLEMENTED"}
func cancel(_request_id: String) -> void:
	pass
func stop() -> void:
	pass
