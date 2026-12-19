extends Resource
## 窗口与显示能力端口；空实现不访问 DisplayServer。


func is_headless() -> bool:
	return true


func is_minimized(_window: Window) -> bool:
	return false


func is_windowed(_window: Window) -> bool:
	return false


func get_geometry(_window: Window) -> Rect2i:
	return Rect2i()


func focus(_window: Window) -> void:
	pass


func is_focused(_window: Window) -> bool:
	return false


func reparent_window(_window: Window, _source: Window) -> void:
	pass


func is_dark_mode() -> bool:
	return false


func set_always_on_top(_window: Window, _enabled: bool) -> void:
	pass


func set_ui_scale(_window: Window, _scale: float) -> void:
	pass
