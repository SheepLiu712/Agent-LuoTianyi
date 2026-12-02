extends Resource
static func is_headless() -> bool:
	return DisplayServer.get_name() == "headless"

func minimized(_window: Window) -> bool:
	return false
func windowed(_window: Window) -> bool:
	return false
func geometry(_window: Window) -> Rect2i:
	return Rect2i()
func focus(_window: Window) -> void:
	pass
func focused(_window: Window) -> bool:
	return false
func reparent_image(_window: Window, _source: Window) -> void:
	pass

func is_dark_mode() -> bool:
	return false

func set_always_on_top(_window: Window, _enabled: bool) -> void:
	pass

func set_ui_scale(_window: Window, _scale: float) -> void:
	pass
