extends Resource
class_name ExtensionCapability
## 扩展能力字典的共享键：三个扩展服务复用同一套 capability 契约。

const AVAILABLE := "available"
const CHANGE := "change"
const CONTROL := "control"
const STATE := "state"
const ACTION := "action"
const EVENTS := "events"


func start(_context: Dictionary) -> Error:
	return ERR_UNAVAILABLE


func stop() -> void:
	pass
