extends "res://src/platform/window_system.gd"
## Godot 桌面窗口能力适配器。

const HEADLESS_DISPLAY_SERVER := "headless"
const DEFAULT_UI_SCALE := 1.0


func is_headless() -> bool:
	return DisplayServer.get_name() == HEADLESS_DISPLAY_SERVER


func is_minimized(window: Window) -> bool:
	if is_headless() or not is_instance_valid(window):
		return false
	return window.mode == Window.MODE_MINIMIZED


func is_windowed(window: Window) -> bool:
	return not is_headless() and is_instance_valid(window) and window.mode == Window.MODE_WINDOWED


func get_geometry(window: Window) -> Rect2i:
	return Rect2i(window.position, window.size)


func focus(window: Window) -> void:
	if not is_headless() and is_instance_valid(window):
		window.grab_focus()


func is_focused(window: Window) -> bool:
	return not is_headless() and is_instance_valid(window) and window.has_focus() and not is_minimized(window)


func reparent_window(window: Window, source: Window) -> void:
	if is_headless() or not is_instance_valid(window) or not is_instance_valid(source):
		return
	if window == source or window.is_ancestor_of(source):
		return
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
		window.content_scale_factor = scale if scale > 0.0 else DEFAULT_UI_SCALE
