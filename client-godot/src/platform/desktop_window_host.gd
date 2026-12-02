extends "res://src/platform/window_host.gd"
var login_mode := false
var _window: Window
var _store: RefCounted
var _key := ""
var _normal := Rect2i()
var _maximized := false
var _last := {}
var _quiet := 0.0
var _saved_before_presentation := false

func attach(window: Window, login: bool) -> void:
	_window = window
	login_mode = login
	_apply_presentation()
	_window.gui_embed_subwindows = true
	_window.close_requested.connect(_on_close_requested)
	_normal = Rect2i(_window.position,_window.size)

func set_login_mode(enabled: bool) -> void:
	if login_mode != enabled:
		# 切换形态前的布局预保存失败不阻塞界面切换，底层写入失败会在关闭/落盘时记录。
		var _ignored_error := save()
		_saved_before_presentation = true
	login_mode = enabled
	_apply_presentation()

func _apply_presentation() -> void:
	if _window == null: return
	# 两个形态都交给系统窗框：拖动、最小化、最大化、关闭都由平台处理，
	# 登录态只额外锁定尺寸，不再自绘圆角或标题栏按钮。
	_window.borderless = false
	_window.unresizable = login_mode
	_window.transparent_bg = false
	if DisplayServer.get_name() != "headless": _window.transparent = false
func _expanded_mode() -> bool:
	return _window.mode in [Window.MODE_MAXIMIZED,Window.MODE_FULLSCREEN,Window.MODE_EXCLUSIVE_FULLSCREEN]

func configure(store: RefCounted, key: String) -> void:
	_store = store
	_key = key
	_restore(_window.size,_window.min_size)

func select_layout(key: String, default_size: Vector2i, minimum: Vector2i) -> void:
	if not _saved_before_presentation:
		var _ignored_error := save()
	_saved_before_presentation = false
	_key = key
	_restore(default_size,minimum)

func reset_layout(default_size: Vector2i, minimum: Vector2i) -> void:
	# Do not save the old geometry back before restoring the reset store.
	_saved_before_presentation = false
	_quiet = 0.0
	var clamped_size := default_size.max(minimum)
	_restore(clamped_size, minimum, true)

func _restore(default_size: Vector2i, minimum: Vector2i, center_on_screen: bool = false) -> void:
	var screens: Array[Rect2i] = []
	if DisplayServer.get_name() != "headless":
		for index in DisplayServer.get_screen_count():
			screens.append(DisplayServer.screen_get_usable_rect(index))
	var fallback := Rect2i(_window.position + (_window.size - default_size) / 2, default_size)
	if center_on_screen and not screens.is_empty():
		var usable := screens[clampi(_window.current_screen, 0, screens.size() - 1)]
		fallback = Rect2i(usable.position + (usable.size - default_size) / 2, default_size)
	var state: Dictionary = _store.read_layout(_key,fallback,minimum,screens) if _store != null else {"rect":fallback,"maximized":false}
	# OS 缩放后可用区可能小于页面最小尺寸；min_size 若原样下传，会把底栏顶到屏幕外。
	if not screens.is_empty():
		var usable := screens[clampi(_window.current_screen,0,screens.size()-1)]
		minimum = Vector2i(mini(minimum.x,maxi(1,usable.size.x)),mini(minimum.y,maxi(1,usable.size.y)))
	if login_mode:
		var extent := default_size
		if not screens.is_empty():
			var screen := screens[clampi(_window.current_screen,0,screens.size()-1)]
			extent = Vector2i(mini(extent.x,screen.size.x),mini(extent.y,screen.size.y))
		state.rect.size = extent
		state.maximized = false
		minimum = extent
	_window.mode = Window.MODE_WINDOWED
	_window.min_size = minimum
	_window.size = state.rect.size
	_window.position = state.rect.position
	_normal = state.rect
	_maximized = state.maximized
	if _maximized: _window.mode = Window.MODE_MAXIMIZED
	_last = {"rect":_normal,"maximized":_maximized}
	if not _maximized:
		_enforce_window_size.call_deferred(state.rect.size, minimum)
	_clamp_visible_frame.call_deferred()


func _enforce_window_size(target_size: Vector2i, target_min: Vector2i) -> void:
	if not is_instance_valid(_window) or _window.mode != Window.MODE_WINDOWED:
		return
	var expected_min := target_min
	var expected_size := target_size.max(target_min)
	if DisplayServer.get_name() != "headless" and DisplayServer.get_screen_count() > 0:
		var usable := DisplayServer.screen_get_usable_rect(clampi(_window.current_screen, 0, DisplayServer.get_screen_count() - 1))
		if usable.size.x > 0 and usable.size.y > 0:
			expected_min = Vector2i(mini(target_min.x, maxi(1, usable.size.x)), mini(target_min.y, maxi(1, usable.size.y)))
			expected_size = Vector2i(clampi(expected_size.x, expected_min.x, usable.size.x), clampi(expected_size.y, expected_min.y, usable.size.y))
	if _window.min_size != expected_min:
		_window.min_size = expected_min
	if _window.size != expected_size:
		_window.size = expected_size
		_normal = Rect2i(_window.position, _window.size)
		_last = {"rect": _normal, "maximized": _maximized}

func open_window() -> void:
	if _window.mode == Window.MODE_MINIMIZED:
		# 只改 mode 会让无边框 HWND 保持隐藏，必须重建原生可见表面。
		if _window != _window.get_tree().root: _window.hide()
		_window.mode = Window.MODE_MAXIMIZED if _maximized else Window.MODE_WINDOWED
	_window.show()
	_window.grab_focus()
	_clamp_visible_frame.call_deferred()

func _clamp_visible_frame() -> void:
	if DisplayServer.get_name() == "headless" or not is_instance_valid(_window) or _window.is_embedded() or not _window.visible or _window.mode != Window.MODE_WINDOWED: return
	var outer_position := _window.get_position_with_decorations()
	var outer_size := _window.get_size_with_decorations()
	var work := DisplayServer.screen_get_usable_rect(_window.current_screen)
	var visible_position := Vector2i(clampi(outer_position.x, work.position.x, maxi(work.position.x, work.end.x - outer_size.x)), clampi(outer_position.y, work.position.y, maxi(work.position.y, work.end.y - outer_size.y)))
	_window.position += visible_position - outer_position
	_normal = Rect2i(_window.position, _window.size)

func tick(delta: float) -> void:
	if _window == null: return
	if not _window.visible or _window.mode == Window.MODE_MINIMIZED: return
	_maximized = _expanded_mode()
	if not _maximized: _normal = Rect2i(_window.position,_window.size)
	var current := {"rect":_normal,"maximized":_maximized}
	if current != _last:
		_last = current
		_quiet = .4
	elif _quiet > 0:
		_quiet -= delta
		if _quiet <= 0:
			var error := save()
			if error != OK:
				save_failed.emit(error)

signal save_failed(error: Error)

func save() -> Error:
	if _store == null or _key.is_empty():
		return OK
	if _window != null and _window.mode != Window.MODE_MINIMIZED: _maximized = _expanded_mode()
	if _window != null and _window.mode == Window.MODE_WINDOWED and _window.visible:
		_normal = Rect2i(_window.position,_window.size)
	return _store.write_layout(_key,_normal,_maximized)

func _on_close_requested() -> void:
	var error := save()
	if error != OK:
		save_failed.emit(error)

func detach() -> void:
	# 节点退出销毁时的清理保存：不阻塞销毁链路。
	var _ignored_error := save()
	if is_instance_valid(_window) and _window.close_requested.is_connected(_on_close_requested):
		_window.close_requested.disconnect(_on_close_requested)
	_window = null
