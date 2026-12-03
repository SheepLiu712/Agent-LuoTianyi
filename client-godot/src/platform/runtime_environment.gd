extends Resource
## 运行环境端口；空实现不提供截图、日志注册或发布信息。


## 仅返回命令行 -- 之后的用户参数。
func get_user_arguments() -> PackedStringArray:
	return PackedStringArray()


func is_headless() -> bool:
	return true


func register_logger(_logger: Logger) -> void:
	pass


func unregister_logger(_logger: Logger) -> void:
	pass


## 空实现返回 ERR_UNAVAILABLE；未渲染的视口返回 ERR_UNCONFIGURED。
func capture(_viewport: Viewport, _path: String) -> Error:
	return ERR_UNAVAILABLE


func get_process_id() -> int:
	return 0


## 无法探测时保守视为进程存活，避免将日志会话误判为异常退出。
func is_process_running(_process_id: int) -> bool:
	return true


func get_os_name() -> String:
	return "unavailable"


func supports_blur() -> bool:
	return false


func get_release_info() -> Dictionary:
	return {}


func get_release_title() -> String:
	return ""
