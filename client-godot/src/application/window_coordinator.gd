extends RefCounted
## 协调主窗口、登录后的工作区标签页及退出前的保存流程。

signal exit_requested
signal logout_requested

const DecisionDialog = preload("res://src/ui/decision_dialog.gd")
const DynamicsWindow = preload("res://src/ui/dynamics_window.gd")
const ImagePresenter = preload("res://src/ui/image_presenter.gd")
const SettingsWindow = preload("res://src/ui/settings_window.gd")
const WindowHostAdapter = preload("res://src/ui/window_host_adapter.gd")
const ChatWorkspace = preload("res://src/ui/chat_workspace.gd")
const WorkspacePage = preload("res://src/ui/workspace_page.gd")
const ClientLog = preload("res://src/logging/client_log.gd")
const ClientPreferences = preload("res://src/application/client_preferences.gd")
const WindowSystem = preload("res://src/platform/window_system.gd")
const SystemTrayService = preload("res://src/platform/system_tray_service.gd")
const LogEvents = preload("res://src/logging/log_events.gd")

const LOGIN_LAYOUT := {"size": Vector2i(480, 690), "minimum": Vector2i(360, 480)}
const EXPANDED_LAYOUT := {"size": Vector2i(1400, 900), "minimum": Vector2i(960, 640)}
const WORKSPACE_KEY := "workspace"
const LOGS_LAYOUT := {"size": Vector2i(960, 620), "minimum": Vector2i(760, 480)}
const KIND_SETTINGS := "settings"
const KIND_DYNAMICS := "dynamics"
const KIND_LOGS := "logs"
const MANAGED_KINDS: Array[String] = [KIND_SETTINGS, KIND_DYNAMICS]
const ACTION_EXIT := "exit"
const ACTION_LOGOUT := "logout"
const FACTORY_PAGE := "page"
const FACTORY_START := "start"
const EVENT_WINDOW_STATE_CHANGED := "window_state_changed"
const LOG_KIND_ACCESS := "access"
const LOG_KIND_RUNTIME := "runtime"

var _host: Control
var _dialog: DecisionDialog
var _images: ImagePresenter
var _workspace: ChatWorkspace
var _factories: Dictionary[String, Callable] = {}
var _chat_dirty: Callable
var _chat_flush: Callable
var _chat_losses: Callable
var _logger: ClientLog
var _pages: Dictionary[String, WorkspacePage] = {}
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
	factories: Dictionary[String, Callable],
	logger: ClientLog
) -> RefCounted:
	var coordinator = new()
	coordinator._initialize(host, dialog, images, factories, logger)
	return coordinator


func _initialize(
	host: Control,
	dialog: DecisionDialog,
	images: ImagePresenter,
	factories: Dictionary[String, Callable],
	logger: ClientLog
) -> void:
	_host = host
	_dialog = dialog
	_images = images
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
	var dynamics := _pages.get(KIND_DYNAMICS) as DynamicsWindow
	if is_instance_valid(dynamics):
		dynamics.reset_layout_visuals()


func bind_workspace(workspace: ChatWorkspace) -> void:
	_workspace = workspace
	workspace.chat_requested.connect(show_chat)
	workspace.settings_requested.connect(open_tab.bind(KIND_SETTINGS))
	workspace.dynamics_requested.connect(open_tab.bind(KIND_DYNAMICS))
	workspace.avatar_edit_requested.connect(open_avatar)


func open_avatar(side: String) -> void:
	open_tab(KIND_SETTINGS)
	var settings := _pages.get(KIND_SETTINGS) as SettingsWindow
	if is_instance_valid(settings) and settings.visible:
		settings.edit_avatar(side)


func show_chat() -> void:
	_select_tab("chat", null)
	_log(LOG_KIND_ACCESS, "chat", "open", "success", 0)


func open_tab(kind: String) -> void:
	if _disposed or not MANAGED_KINDS.has(kind):
		return
	_select_tab(kind, _ensure_page(kind))
	_log(LOG_KIND_ACCESS, kind, "open", "success", 0)


func _select_tab(kind: String, target: WorkspacePage) -> void:
	for page: WorkspacePage in _pages.values():
		if page != target and page.visible:
			page.leave_tab()
	_workspace.select_tab(kind)
	if target != null and not target.visible:
		target.open()


func prewarm_settings() -> void:
	_ensure_page(KIND_SETTINGS)


func _ensure_page(kind: String) -> WorkspacePage:
	var existing := _pages.get(kind) as WorkspacePage
	if is_instance_valid(existing):
		return existing
	var built: Dictionary = _factories[kind].call()
	var page: WorkspacePage = built[FACTORY_PAGE]
	var start: Callable = built[FACTORY_START]
	_pages[kind] = page
	page.back_requested.connect(show_chat)
	if kind == KIND_SETTINGS:
		var settings := page as SettingsWindow
		settings.logout_requested.connect(func(): request_close(ACTION_LOGOUT))
	_workspace.mount_page(page)
	if start.is_valid():
		start.call()
	return page


## 切换至动态页并选中角色卡片对应的动态。
func open_post_async(post: Dictionary) -> bool:
	if _disposed or post.is_empty() or str(post.get("id", "")).is_empty():
		return false
	open_tab(KIND_DYNAMICS)
	if _disposed:
		return false
	var window: DynamicsWindow = _pages.get(KIND_DYNAMICS) as DynamicsWindow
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
	var settings := _pages.get(KIND_SETTINGS) as SettingsWindow
	if is_instance_valid(settings) and (settings.is_dirty() or settings.is_saving()):
		_action = action
		_wait_for_settings_flush(settings)
		return
	_finish_request_close(action)


func _finish_request_close(action: String) -> void:
	_flush_drafts()
	var drafts := _collect_losses()
	_action = action
	if drafts.is_empty() and action != ACTION_LOGOUT:
		_on_close_dialog_confirmed()
		return
	_show_close_dialog(action, drafts)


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
		open_tab(KIND_SETTINGS)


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
	for page: WorkspacePage in _pages.values():
		page.hide()
		page.queue_free()
	_pages.clear()
	_workspace = null


func _return_dialog() -> void:
	if not is_instance_valid(_dialog):
		return
	_dialog.hide()
	if is_instance_valid(_host) and _dialog.get_parent() != _host:
		_dialog.reparent(_host)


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
	_workspace = null
	_tray_attached = false
	_factories.clear()
	_chat_dirty = Callable()
	_chat_flush = Callable()
	_chat_losses = Callable()
	_pages.clear()


func _flush_drafts() -> void:
	if _chat_flush.is_valid():
		_chat_flush.call()
	var dynamics := _pages.get(KIND_DYNAMICS) as DynamicsWindow
	if is_instance_valid(dynamics):
		dynamics.flush_drafts()


func _collect_losses() -> Array[String]:
	var drafts: Array[String] = []
	_append_chat_losses(drafts)
	var dynamics := _pages.get(KIND_DYNAMICS) as DynamicsWindow
	if is_instance_valid(dynamics):
		drafts.append_array(dynamics.loss_warnings())
	var settings := _pages.get(KIND_SETTINGS) as SettingsWindow
	if is_instance_valid(settings) and settings.is_dirty():
		drafts.append("设置中的未保存修改")
	return drafts


func _append_chat_losses(drafts: Array[String]) -> void:
	if _chat_losses.is_valid():
		var losses: Variant = _chat_losses.call()
		if losses is Array:
			for item: Variant in losses:
				drafts.append(str(item))
	elif _chat_dirty.is_valid() and bool(_chat_dirty.call()):
		drafts.append("聊天输入中的未发送文字或图片")


func _show_close_dialog(action: String, drafts: Array[String]) -> void:
	if not is_instance_valid(_dialog):
		return
	_log(LOG_KIND_RUNTIME, "main", "close_dialog", "success", 0, action)
	_dialog.hide()
	_dialog.should_show_save = false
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
