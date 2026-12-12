extends RefCounted
## Window factory and lifecycle coordinator; managed windows must expose a unique-name %Chrome adapter.

signal exit_requested
signal logout_requested

const DecisionDialog = preload("res://src/ui/decision_dialog.gd")
const DynamicsWindow = preload("res://src/ui/dynamics_window.gd")
const ImagePresenter = preload("res://src/ui/image_presenter.gd")
const SettingsWindow = preload("res://src/ui/settings_window.gd")
const WindowHostAdapter = preload("res://src/ui/window_host_adapter.gd")
const WindowGeometryStore = preload("res://src/storage/window_geometry_store.gd")
const ClientLog = preload("res://src/logging/client_log.gd")
const ClientPreferences = preload("res://src/application/client_preferences.gd")
const WindowSystem = preload("res://src/platform/window_system.gd")
const SystemTrayService = preload("res://src/platform/system_tray_service.gd")
const LogEvents = preload("res://src/logging/log_events.gd")

const LOGIN_LAYOUT := {"size": Vector2i(480, 690), "minimum": Vector2i(360, 480)}
const EXPANDED_LAYOUT := {"size": Vector2i(1280, 800), "minimum": Vector2i(960, 640)}
const PREVIEW_LAYOUT := {"size": Vector2i(1200, 800), "minimum": Vector2i(960, 640)}
const SETTINGS_LAYOUT := {"size": Vector2i(960, 780), "minimum": Vector2i(720, 620)}
const DYNAMICS_LAYOUT := {"size": Vector2i(1000, 780), "minimum": Vector2i(900, 640)}
const LOGS_LAYOUT := {"size": Vector2i(960, 620), "minimum": Vector2i(760, 480)}
const KIND_SETTINGS := "settings"
const KIND_DYNAMICS := "dynamics"
const KIND_LOGS := "logs"
const MANAGED_KINDS: Array[String] = [KIND_SETTINGS, KIND_DYNAMICS]
const ACTION_EXIT := "exit"
const ACTION_LOGOUT := "logout"
const FACTORY_WINDOW := "window"
const FACTORY_START := "start"
const SETTINGS_SETTLE_TIMEOUT_MS := 20_000
const EVENT_WINDOW_STATE_CHANGED := "window_state_changed"
const LOG_KIND_ACCESS := "access"
const LOG_KIND_RUNTIME := "runtime"

var _host: Control
var _dialog: DecisionDialog
var _images: ImagePresenter
var _geometry: WindowGeometryStore
var _factories: Dictionary[String, Callable] = {}
var _chat_dirty: Callable
var _chat_flush: Callable
var _chat_losses: Callable
var _logger: ClientLog
var _windows: Dictionary[String, Window] = {}
var _starters: Dictionary[String, Callable] = {}
var _started_windows: Dictionary[String, bool] = {}
var _window_defaults: Dictionary[String, Dictionary] = {}
var _action := ""
var _waiting_save := false
var _waiting_settings: SettingsWindow
var _waiting_save_callable := Callable()
var _waiting_exit_callable := Callable()
var _disposed := false
var _preferences: ClientPreferences
var _window_system: WindowSystem
var _system_tray: SystemTrayService
var _tray_attached := false
var _tray_icon: Texture2D


static func create(
	host: Control,
	dialog: DecisionDialog,
	images: ImagePresenter,
	geometry: WindowGeometryStore,
	factories: Dictionary[String, Callable],
	logger: ClientLog
) -> RefCounted:
	var coordinator = new()
	coordinator._initialize(host, dialog, images, geometry, factories, logger)
	return coordinator


func _initialize(
	host: Control,
	dialog: DecisionDialog,
	images: ImagePresenter,
	geometry: WindowGeometryStore,
	factories: Dictionary[String, Callable],
	logger: ClientLog
) -> void:
	_host = host
	_dialog = dialog
	_images = images
	_geometry = geometry
	_factories = factories.duplicate()
	_logger = logger
	if is_instance_valid(_dialog):
		_dialog.confirmed.connect(_on_close_dialog_confirmed)
		_dialog.canceled.connect(_on_close_dialog_canceled)


func set_chat_draft_probes(chat_dirty: Callable, chat_flush: Callable, chat_losses: Callable) -> void:
	_chat_dirty = chat_dirty
	_chat_flush = chat_flush
	_chat_losses = chat_losses


func set_personalization(
	preferences: ClientPreferences,
	window_system: WindowSystem,
	system_tray: SystemTrayService,
	icon: Texture2D
) -> void:
	if _disposed:
		return
	if _system_tray != null:
		if _system_tray.restore_requested.is_connected(restore_main_window):
			_system_tray.restore_requested.disconnect(restore_main_window)
		if _system_tray.quit_requested.is_connected(_on_system_tray_quit_requested):
			_system_tray.quit_requested.disconnect(_on_system_tray_quit_requested)
	_preferences = preferences
	_window_system = window_system
	_system_tray = system_tray
	_tray_icon = icon
	if _system_tray != null:
		if not _system_tray.restore_requested.is_connected(restore_main_window):
			_system_tray.restore_requested.connect(restore_main_window)
		if not _system_tray.quit_requested.is_connected(_on_system_tray_quit_requested):
			_system_tray.quit_requested.connect(_on_system_tray_quit_requested)
	update_tray()


func update_tray() -> void:
	if _disposed or _system_tray == null or _preferences == null:
		return
	var enabled := str(_preferences.get_value("close_action")) == "tray"
	if enabled and not _tray_attached and is_instance_valid(_host):
		_tray_attached = _system_tray.attach(_host, _tray_icon, "AgentLuo")
	_system_tray.set_active(enabled and _tray_attached)
	if not enabled and is_instance_valid(_host):
		var main_window := _host.get_window()
		if not main_window.visible or main_window.mode == Window.MODE_MINIMIZED:
			restore_main_window()


func try_hide_to_tray() -> bool:
	if _disposed or _system_tray == null or not _tray_attached or _preferences == null:
		return false
	if str(_preferences.get_value("close_action")) != "tray" or not _system_tray.is_supported():
		return false
	if not is_instance_valid(_host):
		return false
	_host.get_window().mode = Window.MODE_MINIMIZED
	return true


func restore_main_window() -> void:
	if _disposed or not is_instance_valid(_host):
		return
	var chrome := _host.get_node_or_null("%Chrome") as WindowHostAdapter
	if chrome != null:
		chrome.open_window()
	if _window_system != null:
		_window_system.focus(_host.get_window())


func _on_system_tray_quit_requested() -> void:
	restore_main_window()
	request_close(ACTION_EXIT)


func reset_window_layouts() -> void:
	if _disposed:
		return
	for kind: String in MANAGED_KINDS:
		var defaults: Dictionary = _window_defaults.get(kind, {})
		if defaults.is_empty():
			defaults = SETTINGS_LAYOUT.duplicate(true) if kind == KIND_SETTINGS else DYNAMICS_LAYOUT.duplicate(true)
		if _geometry != null:
			_geometry.resize_layout(
				kind, defaults.get("size", Vector2i.ZERO), defaults.get("minimum", Vector2i.ZERO)
			)
		var window: Window = _windows.get(kind)
		if not is_instance_valid(window):
			continue
		var chrome := window.get_node_or_null("%Chrome") as WindowHostAdapter
		if chrome != null:
			chrome.reset_layout_preserving_position(
				defaults.get("size", Vector2i.ZERO), defaults.get("minimum", Vector2i.ZERO)
			)
		if kind == KIND_DYNAMICS:
			var dynamics := window as DynamicsWindow
			if dynamics != null:
				dynamics.reset_layout_visuals()


func open_avatar_async(side: String) -> void:
	await open_async(KIND_SETTINGS)
	var settings := _windows.get(KIND_SETTINGS) as SettingsWindow
	if not _disposed and is_instance_valid(settings) and settings.visible:
		settings.edit_avatar(side)


func open_async(kind: String) -> void:
	if _disposed or not MANAGED_KINDS.has(kind):
		return
	var existing: Window = _windows.get(kind)
	if is_instance_valid(existing) and existing.visible:
		existing.open()
		return
	var window := _ensure_window(kind)
	if _disposed or not is_instance_valid(window):
		return
	_start_window(kind)
	if kind == KIND_SETTINGS:
		if not await _settings_ready_async(window as SettingsWindow):
			return
	if _disposed or not is_instance_valid(window) or not window.is_inside_tree():
		return
	window.open()
	_log(LOG_KIND_ACCESS, kind, "open", "success", 0)
	_log(LOG_KIND_RUNTIME, kind, "open", "success", 0)


func _settings_ready_async(settings: SettingsWindow) -> bool:
	if settings == null or settings.is_data_settled():
		return true
	if not await _wait_for_settings_async(settings):
		return false
	return not _disposed and is_instance_valid(settings) and settings.is_inside_tree()


## 登录成功后预先构建设置窗并启动偏好加载；用户打开时只负责显示。
func prewarm(kind: String) -> void:
	if _disposed or kind != KIND_SETTINGS:
		return
	if is_instance_valid(_windows.get(kind)):
		return
	var window := _ensure_window(kind)
	if is_instance_valid(window):
		_start_window(kind)


func manages_window(window: Window) -> bool:
	return not _disposed and window in _windows.values()


func _ensure_window(kind: String) -> Window:
	var existing: Window = _windows.get(kind)
	if is_instance_valid(existing):
		return existing
	if _disposed or not is_instance_valid(_host) or not _host.is_inside_tree():
		return null
	var built := _build_window(kind)
	if built.is_empty():
		return null
	return _install_window(kind, built)


func _build_window(kind: String) -> Dictionary:
	var factory: Callable = _factories.get(kind, Callable())
	if not factory.is_valid():
		return {}
	var built: Variant = factory.call()
	if not built is Dictionary:
		return {}
	var window := built.get(FACTORY_WINDOW) as Window
	var start: Variant = built.get(FACTORY_START, Callable())
	if not is_instance_valid(window) or (not start is Callable):
		return {}
	var chrome := window.get_node_or_null("%Chrome") as WindowHostAdapter
	if chrome == null:
		push_warning("Managed window is missing its WindowHostAdapter: %s" % kind)
		return {}
	return {"window": window, "start": start, "chrome": chrome}


func _install_window(kind: String, built: Dictionary) -> Window:
	var window: Window = built["window"]
	var start: Callable = built["start"]
	var chrome: WindowHostAdapter = built["chrome"]
	if not is_instance_valid(window):
		return null
	_window_defaults[kind] = SETTINGS_LAYOUT.duplicate(true) if kind == KIND_SETTINGS else DYNAMICS_LAYOUT.duplicate(true)
	_windows[kind] = window
	_starters[kind] = start
	if kind == KIND_SETTINGS:
		var settings := window as SettingsWindow
		if settings != null:
			settings.logout_requested.connect(func(): request_close(ACTION_LOGOUT))
	_host.add_child(window)
	if _disposed or not is_instance_valid(window):
		return null
	if _window_system != null and _preferences != null:
		_window_system.set_ui_scale(window, float(_preferences.get_value("ui_scale")))
	chrome.configure(_geometry, kind)
	window.tree_exited.connect(_on_managed_window_tree_exited.bind(kind, window))
	return window


func _on_managed_window_tree_exited(kind: String, window: Window) -> void:
	if _disposed:
		return
	if _windows.get(kind) != window:
		return
	_windows.erase(kind)
	_started_windows.erase(kind)
	_starters.erase(kind)
	_window_defaults.erase(kind)


func _start_window(kind: String) -> void:
	if _disposed or bool(_started_windows.get(kind, false)):
		return
	_started_windows[kind] = true
	var start: Callable = _starters.get(kind, Callable())
	if start.is_valid():
		start.call() # Fire-and-forget; settings pages report their own load failures.


func _wait_for_settings_async(window: SettingsWindow) -> bool:
	var deadline := Time.get_ticks_msec() + SETTINGS_SETTLE_TIMEOUT_MS
	while not _disposed and is_instance_valid(window) and window.is_inside_tree() and not window.is_data_settled():
		if Time.get_ticks_msec() >= deadline:
			push_warning("Settings data did not settle before the window open timeout.")
			return false
		if not is_instance_valid(_host) or not _host.is_inside_tree():
			return false
		var tree := _host.get_tree()
		if tree == null:
			return false
		await tree.process_frame
		if _disposed or not is_instance_valid(window) or not window.is_inside_tree():
			return false
	return not _disposed and is_instance_valid(window) and window.is_inside_tree() and window.is_data_settled()


## 打开动态窗口并选中角色卡片对应的动态。
func open_post_async(post: Dictionary) -> bool:
	if _disposed or post.is_empty() or str(post.get("id", "")).is_empty():
		return false
	await open_async(KIND_DYNAMICS)
	if _disposed:
		return false
	var window: DynamicsWindow = _windows.get(KIND_DYNAMICS) as DynamicsWindow
	if not is_instance_valid(window) or not window.is_inside_tree():
		return false
	var opened := await window.open_post_async(post)
	if _disposed or not is_instance_valid(window) or not window.is_inside_tree():
		return false
	return opened


func request_close(action: String) -> void:
	if _disposed or action not in [ACTION_EXIT, ACTION_LOGOUT]:
		return
	_log(LOG_KIND_RUNTIME, "main", "close", "success", 0, action)
	var settings := _windows.get(KIND_SETTINGS) as SettingsWindow
	if is_instance_valid(settings) and (settings.is_dirty() or settings.is_saving()):
		_action = action
		_wait_for_settings_flush(settings)
		return
	_finish_request_close(action, settings)


func _finish_request_close(action: String, settings: SettingsWindow) -> void:
	_flush_drafts()
	var drafts := _collect_losses()
	_action = action
	if drafts.is_empty() and action != ACTION_LOGOUT:
		_on_close_dialog_confirmed()
		return
	_show_close_dialog(action, settings, drafts)


func _on_close_dialog_confirmed() -> void:
	var action := _action
	if _disposed or action not in [ACTION_EXIT, ACTION_LOGOUT]:
		return
	close_all()
	_action = ""
	if action == ACTION_EXIT:
		exit_requested.emit()
	else:
		logout_requested.emit()


func _wait_for_settings_flush(settings: SettingsWindow) -> void:
	if _waiting_save:
		return
	_waiting_save = true
	_waiting_settings = settings
	_waiting_save_callable = _on_waiting_settings_flush_finished
	_waiting_exit_callable = _on_waiting_settings_tree_exited
	if not settings.flush_finished.is_connected(_waiting_save_callable):
		settings.flush_finished.connect(_waiting_save_callable, CONNECT_ONE_SHOT)
	if not settings.tree_exited.is_connected(_waiting_exit_callable):
		settings.tree_exited.connect(_waiting_exit_callable, CONNECT_ONE_SHOT)
	settings.flush_pending_changes_async()


func _on_waiting_settings_flush_finished(is_successful: bool) -> void:
	_disconnect_waiting_settings()
	_waiting_save = false
	if _disposed:
		return
	if is_successful:
		request_close(_action)
	else:
		_action = ""


func _on_waiting_settings_tree_exited() -> void:
	_disconnect_waiting_settings()
	_waiting_save = false
	if not _disposed:
		_action = ""


func _disconnect_waiting_settings() -> void:
	if is_instance_valid(_waiting_settings):
		if _waiting_save_callable.is_valid() and _waiting_settings.flush_finished.is_connected(_waiting_save_callable):
			_waiting_settings.flush_finished.disconnect(_waiting_save_callable)
		if _waiting_exit_callable.is_valid() and _waiting_settings.tree_exited.is_connected(_waiting_exit_callable):
			_waiting_settings.tree_exited.disconnect(_waiting_exit_callable)
	_waiting_settings = null
	_waiting_save_callable = Callable()
	_waiting_exit_callable = Callable()


func _on_close_dialog_canceled() -> void:
	_action = ""
	_return_dialog()


func close_all() -> void:
	if _disposed:
		return
	_disconnect_waiting_settings()
	_waiting_save = false
	_flush_drafts()
	_return_dialog()
	if is_instance_valid(_images):
		_images.close_image_window()
	_log(LOG_KIND_RUNTIME, "all", "close", "success", 0, "close_all")
	for kind: String in _windows:
		var window: Window = _windows.get(kind)
		if is_instance_valid(window):
			_disconnect_managed_window_tree_exited(kind, window)
			window.hide()
			window.queue_free()
	_windows.clear()
	_starters.clear()
	_started_windows.clear()
	_window_defaults.clear()


func _return_dialog() -> void:
	if not is_instance_valid(_dialog):
		return
	_dialog.hide()
	if is_instance_valid(_host) and _dialog.get_parent() != _host:
		_dialog.reparent(_host)


func _disconnect_managed_window_tree_exited(kind: String, window: Window) -> void:
	var callback := _on_managed_window_tree_exited.bind(kind, window)
	if window.tree_exited.is_connected(callback):
		window.tree_exited.disconnect(callback)


func dispose() -> void:
	if _disposed:
		return
	_disposed = true
	_action = ""
	_disconnect_waiting_settings()
	_waiting_save = false
	if is_instance_valid(_dialog):
		if _dialog.confirmed.is_connected(_on_close_dialog_confirmed):
			_dialog.confirmed.disconnect(_on_close_dialog_confirmed)
		if _dialog.canceled.is_connected(_on_close_dialog_canceled):
			_dialog.canceled.disconnect(_on_close_dialog_canceled)
	if _system_tray != null:
		if _system_tray.restore_requested.is_connected(restore_main_window):
			_system_tray.restore_requested.disconnect(restore_main_window)
		if _system_tray.quit_requested.is_connected(_on_system_tray_quit_requested):
			_system_tray.quit_requested.disconnect(_on_system_tray_quit_requested)
		_system_tray.set_active(false)
		_system_tray.detach()
	for kind: String in _windows:
		var window: Window = _windows.get(kind)
		if is_instance_valid(window):
			_disconnect_managed_window_tree_exited(kind, window)
	_tray_attached = false
	_factories.clear()
	_chat_dirty = Callable()
	_chat_flush = Callable()
	_chat_losses = Callable()
	_windows.clear()
	_starters.clear()
	_started_windows.clear()
	_window_defaults.clear()


func _flush_drafts() -> void:
	if _chat_flush.is_valid():
		_chat_flush.call()
	for window: Window in _windows.values():
		if is_instance_valid(window) and window.has_method("flush_drafts"):
			window.call("flush_drafts")


func _collect_losses() -> Array[String]:
	var drafts: Array[String] = []
	_append_chat_losses(drafts)
	for kind: String in _windows:
		var window: Window = _windows.get(kind)
		if is_instance_valid(window):
			_append_window_losses(drafts, kind, window)
	return drafts


func _append_chat_losses(drafts: Array[String]) -> void:
	if _chat_losses.is_valid():
		var losses: Variant = _chat_losses.call()
		if losses is Array:
			for item: Variant in losses:
				drafts.append(str(item))
	elif _chat_dirty.is_valid() and bool(_chat_dirty.call()):
		drafts.append("聊天输入中的未发送文字或图片")


func _append_window_losses(drafts: Array[String], kind: String, window: Window) -> void:
	if window.has_method("loss_warnings"):
		var warnings: Variant = window.call("loss_warnings")
		if warnings is Array:
			for item: Variant in warnings:
				drafts.append(str(item))
	elif window.has_method("is_dirty") and bool(window.call("is_dirty")):
		drafts.append("设置中的未保存修改" if kind == KIND_SETTINGS else "动态发布或评论草稿")


func _show_close_dialog(action: String, settings: SettingsWindow, drafts: Array[String]) -> void:
	if not is_instance_valid(_dialog):
		return
	_log(LOG_KIND_RUNTIME, "main", "close_dialog", "success", 0, action)
	_dialog.hide()
	_dialog.should_show_save = false
	var owner: Node = settings if action == ACTION_LOGOUT and is_instance_valid(settings) else _host
	if is_instance_valid(owner) and _dialog.get_parent() != owner:
		_dialog.reparent(owner)
	if action == ACTION_LOGOUT:
		_dialog.title = "退出登录"
		_dialog.ok_button_text = "是"
		_dialog.cancel_button_text = "否"
		_dialog.dialog_text = "是否退出登录？" if drafts.is_empty() else "是否退出登录？\n\n以下内容尚未提交，退出后将丢失：\n• " + "\n• ".join(drafts)
	else:
		_dialog.title = "退出应用前请确认"
		_dialog.ok_button_text = "放弃并继续"
		_dialog.cancel_button_text = "返回继续编辑"
		_dialog.dialog_text = "以下内容尚未提交，退出后将丢失：\n• " + "\n• ".join(drafts)
	_dialog.popup_centered()
	_dialog.get_cancel_button().grab_focus()


func _log(kind: String, route: String, action: String, outcome: String, duration_ms: int, reason: String = "") -> void:
	if _logger == null:
		return
	if kind == LOG_KIND_ACCESS:
		LogEvents.record_ui_access(_logger, route, action, duration_ms, outcome, action.to_upper())
		return
	_logger.record_as("business", EVENT_WINDOW_STATE_CHANGED, {
		"phase": action,
		"reason": reason if not reason.is_empty() else "window",
		"outcome": outcome,
		"action": action,
		"route": route,
	})
