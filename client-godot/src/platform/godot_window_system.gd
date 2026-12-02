extends "res://src/platform/window_system.gd"
func minimized(window: Window) -> bool:
	if DisplayServer.get_name() == "headless":
		return false
	return window.mode == Window.MODE_MINIMIZED
func windowed(window: Window) -> bool:
	return window.mode == Window.MODE_WINDOWED
func geometry(window: Window) -> Rect2i:
	return Rect2i(window.position,window.size)
func focus(window: Window) -> void:
	window.grab_focus()
func focused(window: Window) -> bool:
	return window.has_focus() and not minimized(window)
func reparent_image(window: Window, source: Window) -> void:
	window.hide()
	window.transient = false
	window.reparent(source)


func is_dark_mode() -> bool:
	return not is_headless() and DisplayServer.is_dark_mode()

func set_always_on_top(window: Window, enabled: bool) -> void:
	if not is_headless() and is_instance_valid(window):
		window.always_on_top = enabled

func set_ui_scale(window: Window, scale: float) -> void:
	if not is_headless() and is_instance_valid(window):
		window.content_scale_factor = scale if scale > 0.0 else 1.0
