extends "res://src/platform/window_host.gd"
## 桌面窗口呈现与布局保存；可用区的尺寸约束集中于 _enforce_window_size。

const HEADLESS_DISPLAY_SERVER := "headless"
const SAVE_DEBOUNCE_SECONDS := 0.4

var _window: Window
var _store: WindowGeometryStore
var _key: String = ""
var _is_login_mode: bool = false
var _restored_rect: Rect2i = Rect2i()
var _is_maximized: bool = false
var _last_rect: Rect2i = Rect2i()
var _last_maximized: bool = false
var _save_debounce_remaining: float = 0.0
var _has_saved_before_presentation: bool = false


func attach(window: Window, is_login_mode: bool) -> void:
	if is_instance_valid(_window) and _window != window:
		detach()
	_window = window
	_is_login_mode = is_login_mode
	_apply_presentation()
	_window.gui_embed_subwindows = true
	if not _window.close_requested.is_connected(_on_close_requested):
		_window.close_requested.connect(_on_close_requested)
	_restored_rect = Rect2i(_window.position, _window.size)


func set_login_mode(is_login_mode: bool) -> void:
	if _is_login_mode != is_login_mode:
		_save_and_report()
		_has_saved_before_presentation = true
	_is_login_mode = is_login_mode
	_apply_presentation()


func configure(store: WindowGeometryStore, key: String) -> void:
	if not is_instance_valid(_window) or key.is_empty():
		push_error("WindowHost.configure requires an attached window and a non-empty layout key.")
		return
	_store = store
	_key = key
	_restore(_window.size, _window.min_size)


func select_layout(key: String, default_size: Vector2i, minimum: Vector2i) -> void:
	if not is_instance_valid(_window) or key.is_empty():
		push_error("WindowHost.select_layout requires an attached window and a non-empty layout key.")
		return
	# 调用方先 set_login_mode 再 select_layout；形态变化前已保存，避免覆盖旧布局。
	if not _has_saved_before_presentation:
		_save_and_report()
	_has_saved_before_presentation = false
	_key = key
	_restore(default_size, minimum)


func reset_layout(default_size: Vector2i, minimum: Vector2i) -> void:
	# 重置时直接使用默认尺寸，不恢复之前的最大化状态。
	_has_saved_before_presentation = false
	_save_debounce_remaining = 0.0
	_restore(default_size.max(minimum), minimum, true)
	_save_and_report()


func reset_layout_preserving_position(default_size: Vector2i, minimum: Vector2i) -> void:
	if not is_instance_valid(_window):
		return
	_has_saved_before_presentation = false
	_save_debounce_remaining = 0.0
	var screens := _screen_rects()
	var fallback := Rect2i(_window.position, default_size.max(minimum))
	var state: Dictionary = {"rect": fallback, "maximized": false}
	if _store != null and not _key.is_empty():
		state = _store.read_layout(_key, fallback, minimum, screens)
	var rect: Rect2i = state.get("rect", fallback)
	rect.size = default_size.max(minimum)
	_window.mode = Window.MODE_WINDOWED
	_enforce_window_size(rect.size, minimum)
	_window.position = rect.position
	_restored_rect = Rect2i(_window.position, _window.size)
	_is_maximized = false
	_remember_layout()
	_save_and_report()
	_clamp_visible_frame.call_deferred()


func open_window() -> void:
	if not is_instance_valid(_window):
		return
	if _window.mode == Window.MODE_MINIMIZED:
		# 只改 mode 会让 HWND 保持隐藏，必须重建原生可见表面。
		if _window != _window.get_tree().root:
			_window.hide()
		_window.mode = Window.MODE_MAXIMIZED if _is_maximized else Window.MODE_WINDOWED
	_window.show()
	_window.grab_focus()
	_clamp_visible_frame.call_deferred()


func tick(delta: float) -> void:
	if not is_instance_valid(_window):
		return
	if not _window.visible or _window.mode == Window.MODE_MINIMIZED:
		return
	_is_maximized = _is_expanded_mode()
	if not _is_maximized:
		_restored_rect = Rect2i(_window.position, _window.size)
	if _restored_rect != _last_rect or _is_maximized != _last_maximized:
		_remember_layout()
		_save_debounce_remaining = SAVE_DEBOUNCE_SECONDS
	elif _save_debounce_remaining > 0.0:
		_save_debounce_remaining -= delta
		if _save_debounce_remaining <= 0.0:
			_save_and_report()


func save() -> Error:
	if _store == null or _key.is_empty():
		return ERR_UNCONFIGURED
	if is_instance_valid(_window) and _window.mode != Window.MODE_MINIMIZED:
		_is_maximized = _is_expanded_mode()
	if is_instance_valid(_window) and _window.mode == Window.MODE_WINDOWED and _window.visible:
		_restored_rect = Rect2i(_window.position, _window.size)
	if is_instance_valid(_window) and _window.mode != Window.MODE_MINIMIZED:
		_restored_rect.size = _restored_rect.size.max(_window.min_size)
	return _store.write_layout(_key, _restored_rect, _is_maximized)


func detach() -> void:
	# 退出销毁时报告保存错误，但不阻塞销毁链路。
	_save_and_report()
	if is_instance_valid(_window) and _window.close_requested.is_connected(_on_close_requested):
		_window.close_requested.disconnect(_on_close_requested)
	_window = null


func _apply_presentation() -> void:
	if not is_instance_valid(_window):
		return
	# 系统窗框负责拖动、最小化、最大化与关闭；登录态额外锁定尺寸。
	_window.borderless = false
	_window.unresizable = _is_login_mode
	_window.transparent_bg = false
	if DisplayServer.get_name() != HEADLESS_DISPLAY_SERVER:
		_window.transparent = false


func _is_expanded_mode() -> bool:
	return _window.mode in [Window.MODE_MAXIMIZED, Window.MODE_FULLSCREEN, Window.MODE_EXCLUSIVE_FULLSCREEN]


func _restore(default_size: Vector2i, minimum: Vector2i, reset: bool = false) -> void:
	if not is_instance_valid(_window):
		return
	var screens := _screen_rects()
	var fallback := Rect2i(_window.position + (_window.size - default_size) / 2, default_size)
	# 主窗口只恢复尺寸和最大化状态，位置由当前显示器决定。
	var center_on_screen := reset or _window == _window.get_tree().root
	if center_on_screen and not screens.is_empty():
		screens = [screens[clampi(_window.current_screen, 0, screens.size() - 1)]]
	var state: Dictionary = {"rect": fallback, "maximized": false}
	if not reset and _store != null and not _key.is_empty():
		state = _store.read_layout(_key, fallback, minimum, screens)
	var rect: Rect2i = state.get("rect", fallback)
	var is_maximized: bool = bool(state.get("maximized", false))
	if _is_login_mode:
		rect.size = default_size
		is_maximized = false
		minimum = default_size
	_window.mode = Window.MODE_WINDOWED
	# OS 缩放后可用区可能小于最小尺寸；尺寸夹取只在此处的辅助方法执行。
	_enforce_window_size(rect.size, minimum)
	if center_on_screen:
		_clamp_visible_frame(true)
	else:
		_window.position = rect.position
	_restored_rect = Rect2i(_window.position, _window.size)
	_is_maximized = is_maximized
	if _is_maximized:
		_window.mode = Window.MODE_MAXIMIZED
	_remember_layout()
	if not _is_maximized:
		_enforce_window_size.call_deferred(rect.size, minimum)
	_clamp_visible_frame.call_deferred(center_on_screen)


func _screen_rects() -> Array[Rect2i]:
	var screens: Array[Rect2i] = []
	if DisplayServer.get_name() != HEADLESS_DISPLAY_SERVER:
		for index in DisplayServer.get_screen_count():
			screens.append(DisplayServer.screen_get_usable_rect(index))
	return screens


func _enforce_window_size(target_size: Vector2i, target_min: Vector2i) -> void:
	if not is_instance_valid(_window) or _window.mode != Window.MODE_WINDOWED:
		return
	var expected_min := target_min
	var expected_size := target_size.max(target_min)
	if DisplayServer.get_name() != HEADLESS_DISPLAY_SERVER and DisplayServer.get_screen_count() > 0:
		var screen_index := clampi(_window.current_screen, 0, DisplayServer.get_screen_count() - 1)
		var usable := DisplayServer.screen_get_usable_rect(screen_index)
		if _window == _window.get_tree().root:
			usable.size -= (_window.get_size_with_decorations() - _window.size).max(Vector2i.ZERO)
		if usable.size.x > 0 and usable.size.y > 0:
			expected_min = target_min.min(usable.size.max(Vector2i.ONE))
			expected_size = expected_size.clamp(expected_min, usable.size)
	if _window.min_size != expected_min:
		_window.min_size = expected_min
	if _window.size != expected_size:
		_window.size = expected_size
		_restored_rect = Rect2i(_window.position, _window.size)
		_remember_layout()


func _clamp_visible_frame(center: bool = false) -> void:
	if DisplayServer.get_name() == HEADLESS_DISPLAY_SERVER or not is_instance_valid(_window):
		return
	if _window.is_embedded() or not _window.visible or _window.mode != Window.MODE_WINDOWED:
		return
	var outer_position := _window.get_position_with_decorations()
	var outer_size := _window.get_size_with_decorations()
	var work := DisplayServer.screen_get_usable_rect(_window.current_screen)
	var target := frame_position(work, Rect2i(outer_position, outer_size), center)
	_window.position += target - outer_position
	_restored_rect = Rect2i(_window.position, _window.size)


## 按包含标题栏和边框的外框居中，辅助窗口只在越界时移回可用区。
static func frame_position(work: Rect2i, frame: Rect2i, center: bool) -> Vector2i:
	var target := work.get_center() - frame.size / 2 if center else frame.position
	return target.clamp(work.position, (work.end - frame.size).max(work.position))


func _remember_layout() -> void:
	_last_rect = _restored_rect
	_last_maximized = _is_maximized


func _save_and_report() -> void:
	# 配置前没有可保存的布局；显式 save() 仍返回 ERR_UNCONFIGURED。
	if _store == null or _key.is_empty():
		return
	var error := save()
	if error != OK:
		save_failed.emit(error)


func _on_close_requested() -> void:
	_save_and_report()
