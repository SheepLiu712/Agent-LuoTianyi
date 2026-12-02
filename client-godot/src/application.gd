extends Control
## 常驻应用壳：持有服务装配、日志、窗口几何、协调器与全局提示，按账号会话在 PageSlot 中切换页面场景。

@export var appearance: Resource = preload("res://src/extensions/appearance_service.gd").new()
@export var world: Resource = preload("res://src/extensions/world_service.gd").new()
@export var devices: Resource = preload("res://src/extensions/device_service.gd").new()
@export var decoder_factory: Resource = preload("res://src/media/decoder_factory.gd").new()
@export var secret_protection: Resource = preload("res://src/platform/secret_protection.gd").new()
@export var password_encryption: Resource = preload("res://src/platform/password_encryption.gd").new()
@export var window_system: Resource = preload("res://src/platform/window_system.gd").new()
@export var runtime: Resource = preload("res://src/platform/runtime_environment.gd").new()
@export var ca_bundle_reader: Resource = preload("res://src/platform/godot_ca_bundle_reader.gd").new()

const WindowCoordinator = preload("res://src/application/window_coordinator.gd")
const Services = preload("res://src/composition/application_services.gd")
const LogSchema = preload("res://src/logging/log_schema.gd")
const LogEvents = preload("res://src/logging/log_events.gd")
const LogProblemTracker = preload("res://src/logging/log_problem_tracker.gd")
const EngineLogSink = preload("res://src/logging/engine_log_sink.gd")
const TlsTrust = preload("res://src/network/tls_trust.gd")
const TlsDiagnostics = preload("res://src/network/tls_diagnostics.gd")
const StorageService = preload("res://src/storage/godot_storage_service.gd")
const ErrorDialog = preload("res://src/ui/error_dialog.gd")
const LOGIN_PAGE_SCENE = preload("res://scenes/ui/pages/account_view.tscn")
const WORKSPACE_SCENE = preload("res://scenes/ui/pages/chat_workspace.tscn")
const ACCOUNT_INFO_CODES := [
	"", "OK", "PENDING", "CHECKING_SERVER", "SERVER_CHANGED",
	"ACCOUNT_SELECTED", "OPTIONS_CHANGED", "ACCOUNT_REMOVED", "LOGGED_OUT",
]

var _services: RefCounted
var _lifecycle: RefCounted
var _coordinator: RefCounted
var _session: Node
var _chat: Node
var _login_page: Control
var _workspace: Control

@onready var _chrome = %Chrome
@onready var _page_slot: Control = %PageSlot

var _closing := false
var _geometry: Resource
var _layout_path := "user://window_layout.cfg"
var _expanded := false
var _expanded_size: Vector2i = WindowCoordinator.EXPANDED_LAYOUT.size

var _log: RefCounted
var _log_problem_tracker: RefCounted
var _log_window: Window
var _engine_log: Logger
var _started_usec := Time.get_ticks_usec()
var _started_msec := Time.get_ticks_msec()
var _diagnostics: Node

@onready var _exit_dialog: Window = %ExitDialog

var _models: Node
var _images_presenter: Node
var _dynamics: Node
var _external_links: RefCounted
var _window_layout_defaults: Dictionary = {}


## 注入外部依赖：账户会话、布局保存路径、外部链接服务。
## 由上层在实例化后调用。
func setup(account_session: Node = null, layout_path: String = "user://window_layout.cfg", external_links: RefCounted = null) -> void:
	_session = account_session
	_layout_path = layout_path
	_external_links = external_links


func get_login_page() -> Control:
	return _login_page


func get_workspace() -> Control:
	return _workspace


## 应用壳初始化入口：装配服务与页面宿主。
func _ready() -> void:
	var release_title: String = runtime.release_title()
	if not release_title.is_empty():
		get_window().title = release_title
	var diagnose := TlsDiagnostics.parse_arguments(runtime.arguments())
	if bool(diagnose.get("requested", false)):
		var exit_code: int = await _run_tls_diagnostics(diagnose)
		get_tree().quit(exit_code)
		return
	_geometry = Services.create_geometry(_layout_path)
	_chrome.configure(_geometry, "login")

	if "--preview" in runtime.arguments():
		_enter_preview_mode()
		return

	_resize_window(WindowCoordinator.LOGIN_LAYOUT.size, WindowCoordinator.LOGIN_LAYOUT.minimum)
	_init_services_and_logging()
	_init_window_coordinator()
	_mount_login_page()

	if not password_encryption.is_available():
		_handle_security_unavailable()
		return

	_mount_account_session()

	await get_tree().process_frame
	_record_startup_phase("first_frame")
	_start_performance_sampling()
	await _capture_or_resume()


## 无登录诊断只读探测：不装配账号、不弹登录框、不写档案。
func _run_tls_diagnostics(request: Dictionary) -> int:
	var resolved: Dictionary = TlsDiagnostics.resolve_base_url(
		str(request.get("base_url", "")), _saved_login_server())
	var report: Dictionary
	if bool(resolved.get("ok", false)):
		report = await TlsDiagnostics.new().run(str(resolved.base_url), self, ca_bundle_reader)
		report["detail"] = "%s; base_url_source=%s" % [str(report.get("detail", "")), str(resolved.source)]
	else:
		report = TlsDiagnostics.failure_report(str(request.get("base_url", "")),
			str(resolved.get("code", "INVALID_BASE_URL")), str(resolved.get("detail", "")))
	print(JSON.stringify(report, "", false))
	return TlsDiagnostics.exit_code_for(report)


## 读取已保存服务器但绝不读取用户名、令牌或密码；读取失败时回落到默认服务器。
func _saved_login_server() -> String:
	var storage := StorageService.new("user://account.cfg", null)
	var loaded: Dictionary = storage.read_login_profile()
	if not bool(loaded.get("ok", false)) or not loaded.get("data") is Dictionary:
		return ""
	var data: Dictionary = loaded.data
	return str(data.server) if data.get("server") is String else ""


func _enter_preview_mode() -> void:
	_exit_dialog.queue_free()
	_resize_window(WindowCoordinator.PREVIEW_LAYOUT.size, WindowCoordinator.PREVIEW_LAYOUT.minimum)
	var preview = load("res://scenes/preview/chat_preview.tscn").instantiate()
	_page_slot.add_child(preview)
	preview.offset_top = 0
	move_child(_chrome, get_child_count() - 1)


func _init_services_and_logging() -> void:
	_images_presenter = preload("res://src/ui/image_presenter.gd").new(_geometry, window_system)
	add_child(_images_presenter)

	_services = Services.new(_layout_path, runtime)
	_services.ui_style.set_window_system(window_system)
	_services.set_host_callbacks({"open_logs": func(): _log_ui("logs", _log_window.open),
		"reset_window_layout": reset_window_layout, "get_avatar_framing": get_avatar_framing,
		"reset_avatar_framing": reset_avatar_framing})
	_images_presenter.set_ui_style(_services.ui_style)
	_log = _services.log
	_diagnostics = preload("res://src/logging/log_diagnostics.gd").new(_log, _diagnostic_facts, _started_msec)
	add_child(_diagnostics)
	_chrome.set_logger(_log)
	_log_problem_tracker = LogProblemTracker.new()
	_log.entry_added.connect(_log_problem_tracker.record)
	_log_problem_tracker.problem_state_changed.connect(_sync_log_problem)
	ErrorDialog.set_logger(_log)
	# 日志系统自身写盘失败只能回落到引擎通道，避免递归写日志。
	_log.write_failed.connect(func(error): push_warning("Client log write failed: %s" % error))
	# 目录就绪失败会由 ClientLog 内部或首次写入触发 write_failed 上报。
	var _ready_error: Error = _log.ensure_ready()
	_log.record_as("business", "app_started", {"phase":"starting", "reason":"normal", "uptime_ms":0, "pid":runtime.process_id()})
	_log.record_as("system", "system_tls_trust", TlsTrust.event_fields(ca_bundle_reader))
	_log_previous_incomplete()
	_record_startup_phase("services_ready")

	_engine_log = EngineLogSink.new(_log)
	runtime.register_logger(_engine_log)

	_log_window = preload("res://scenes/ui/windows/log_window.tscn").instantiate() as Window
	_remember_window_defaults(_log_window)
	_window_layout_defaults[_log_window] = WindowCoordinator.LOGS_LAYOUT.duplicate()
	_log_window.setup(_log, runtime)
	_log_window.visibility_changed.connect(func():
		if not _log_window.visible:
			_log_problem_tracker.set_suppressed(false))
	_services.ui_style.apply_view(_log_window, {"CopyButton":"action_copy", "ExportButton":"action_export"})
	add_child(_log_window)
	_log_window.get_node("%Chrome").configure(_geometry, "logs")
	_log_window.get_node("%Chrome").set_logger(_log)
	_record_startup_phase("log_window_ready")


func _init_window_coordinator() -> void:
	get_tree().auto_accept_quit = false
	get_window().close_requested.connect(func(): _request_close("exit"))

	_coordinator = preload("res://src/application/window_coordinator.gd").new(
		self,
		_exit_dialog,
		_images_presenter,
		_geometry,
		_services.create_settings,
		_services.create_dynamics,
		func(): return is_instance_valid(_workspace) and _workspace.is_dirty(),
		_log,
		_flush_workspace_drafts,
		_workspace_losses)
	_coordinator.exit_requested.connect(func(): _request_persisted_close("exit"))
	_coordinator.logout_requested.connect(func(): _request_persisted_close("logout"))


func _mount_login_page() -> void:
	_login_page = LOGIN_PAGE_SCENE.instantiate() as Control
	_page_slot.add_child(_login_page)
	if _login_page.has_signal("exit_requested"):
		_login_page.exit_requested.connect(func(): _request_close("exit"))
	_login_page.log_requested.connect(func(): _log_ui("logs", _log_window.open))
	if _external_links == null:
		_external_links = Services.external_links()
	_login_page.feedback_requested.connect(func(): _login_page.report_feedback_result(_external_links.open_project()))


func _handle_security_unavailable() -> void:
	_log.record_as("system", "system_security_component", {
		"action":"check", "outcome":"failure", "reason_code":"SECURITY_UNAVAILABLE", "code":"SECURITY_UNAVAILABLE",
		"subject":LogSchema.hash_subject("", "system"), "channel":"app", "detail":"认证加密组件不可用",
		"phase":"failed", "level":"ERROR"})
	%SecurityError.show()
	%SecurityError.text = "账号与聊天功能暂不可用"
	call_deferred("_present_security_error")


func _mount_account_session() -> void:
	_services.mount(self, _session, _layout_path, password_encryption, secret_protection, decoder_factory)
	_init_personalization()
	_record_startup_phase("account_mounted")
	_session = _services.account
	_models = _services.models
	_dynamics = _services.dynamics
	_chat = _services.chat
	_lifecycle = preload("res://src/application/account_lifecycle.gd").new(_chat, _models, _dynamics, _log, appearance, world, devices, _services.avatar)

	_login_page.set_logger(_log)
	_login_page.setup(_session, _services.ui_style)
	_sync_log_problem()
	_session.changed.connect(_account_changed)
	var settings: Resource = _services.settings
	_restore_settings(settings)
	_chat.state_changed.connect(func(_state): _save_volume_setting(settings))


func _save_volume_setting(settings: Resource) -> void:
	var volume: float = _chat.get_audio_state().volume
	if settings.get_value("audio", "volume", 1.0) == volume:
		return
	settings.set_value("audio", "volume", volume)
	if settings.save_settings() != OK:
		_log.record_as("business", "settings_save_failed", {"code":"SETTINGS_SAVE_FAILED", "detail":"音频音量保存失败", "phase":"failed", "level":"WARN"})


## 账户状态变化回调：登录后在 PageSlot 实例化聊天工作区，登出后销毁工作区并显示登录页。
func _present_security_error() -> void:
	ErrorDialog.present(self, "程序文件不完整，无法启动账号与聊天功能。请重新解压或重新安装；日志和问题反馈仍可使用。")


func _account_changed(state: Dictionary) -> void:
	_log.record_as("business", "account_state", {
		"phase":state.phase,
		"code":"STORAGE_ERROR" if state.storage_error else state.code,
		"detail":str(state.get("detail", "")),
		"reason":"account",
		"level":"WARN" if state.code not in ACCOUNT_INFO_CODES or state.storage_error else "INFO",
		"uptime_ms":Time.get_ticks_msec() - _started_msec,
		"pid":runtime.process_id()})
	# 本地登录状态写入失败时保留页内警告；下一个没有 storage_error 的状态再收起。
	%AccountStorageWarning.visible = bool(state.get("storage_error", false))

	if state.phase == "signed_in":
		_show_signed_in()
	else:
		_show_signed_out()


func _show_signed_in() -> void:
	if is_instance_valid(_login_page):
		_login_page.hide()
	_mount_workspace()

	if not _expanded:
		_expanded = true
		_resize_window(_expanded_size, WindowCoordinator.EXPANDED_LAYOUT.minimum)

	var lifecycle_result: Error = _lifecycle.start(_session.get_session())
	if lifecycle_result != OK:
		_log.record_as("business", "account_state", {
			"phase":"signed_out", "code":"ACCOUNT_START_FAILED", "reason":"account_start_failed",
			"level":"ERROR", "uptime_ms":Time.get_ticks_msec() - _started_msec, "pid":runtime.process_id()})
		_session.logout()
		return
	if _services.data_transfer != null:
		_services.data_transfer.start(_session.get_session())
	_coordinator.prewarm("settings")


func _mount_workspace() -> void:
	if is_instance_valid(_workspace):
		_workspace.show()
		return
	_workspace = WORKSPACE_SCENE.instantiate() as Control
	_page_slot.add_child(_workspace)
	_workspace.setup(_chat, _dynamics, _services.settings, _session.get_session(), _services.ui_style, _log, _services.drafts)
	if _workspace.has_method("set_personalization"):
		_workspace.set_personalization(_services.client_preferences, _services.local_assets)
	_workspace.chat_requested.connect(func(): _log_ui("chat", func(): _chrome.open_window()))
	_workspace.dynamics_requested.connect(func(): _open_settings("dynamics"))
	_workspace.settings_requested.connect(func(): _open_settings("settings"))
	_workspace.logs_requested.connect(func(): _log_ui("logs", _log_window.open))
	_workspace.dynamic_post_requested.connect(_open_dynamic_post)
	_workspace.image_requested.connect(func(provider): _images_presenter.open_image(get_window(), provider))
	_workspace.attachment_requested.connect(func(provider, confirm): _images_presenter.open_image(get_window(), provider, confirm))
	_workspace.attachment_cleared.connect(func(): _images_presenter.close_confirmation(get_window()))
	_sync_log_problem()


## 根据登录/展开状态切换窗口尺寸与 Chrome 布局。
func _resize_window(target: Vector2i, minimum: Vector2i) -> void:
	var expanded: bool = _expanded or "--preview" in runtime.arguments()
	_chrome.set_login_mode(not expanded)
	_chrome.select_layout("expanded" if expanded else "login", target, minimum)


## 节点退出时释放协调器、账户生命周期、日志注册与日志资源。
func _exit_tree() -> void:
	if _coordinator != null: _coordinator.dispose()
	if _lifecycle != null: _lifecycle.stop()
	_stop_log_producers()
	if _engine_log != null:
		runtime.unregister_logger(_engine_log)
		_engine_log.stop()
	if _log != null:
		_log.drain()
		if is_instance_valid(_diagnostics):
			_diagnostics.stop()
		_log.finish()


func _process(_delta: float) -> void:
	if _log != null:
		_log.drain()
	if _engine_log != null:
		_engine_log.flush()


## 打开设置类窗口（如 dynamics/settings）。
func _open_settings(kind: String) -> void:
	_coordinator.open(kind)


## 角色未读卡片只负责发起请求；窗口打开与选中由协调器统一处理。
func _open_dynamic_post(post: Dictionary) -> void:
	if post.is_empty():
		return
	var opened: bool = await _coordinator.open_post(post)
	_dynamics.dismiss_preview(str(post.get("id", "")))
	if not opened and is_inside_tree():
		ErrorDialog.present(self, "暂时无法打开这条动态，可能已被删除。")


## 将关闭请求转交给窗口协调器统一处理。
func _request_close(action: String) -> void:
	if action == "exit" and _coordinator != null and _coordinator.try_hide_to_tray():
		return
	if _log != null:
		_log.record_as("business", "window_state_changed", {
			"phase":"close", "reason":action, "action":"close", "route":"main",
			"uptime_ms":Time.get_ticks_msec() - _started_msec, "pid":runtime.process_id()})
	if _coordinator != null: _coordinator.request_close(action)

func _init_personalization() -> void:
	_coordinator.set_personalization(_services.client_preferences, window_system,
		_services.system_tray, preload("res://assets/ui/app_icon.svg"))
	_services.client_preferences.changed.connect(_window_preferences_changed)
	get_tree().node_added.connect(_personalization_node_added)
	_window_preferences_changed(["always_on_top", "ui_scale", "close_action"])

func _window_preferences_changed(keys: Array[String]) -> void:
	if "always_on_top" in keys:
		window_system.set_always_on_top(get_window(), bool(_services.client_preferences.get_value("always_on_top")))
	if "ui_scale" in keys:
		var scale := float(_services.client_preferences.get_value("ui_scale"))
		window_system.set_ui_scale(get_window(), scale)
		_scale_child_windows(self, scale)
	if "close_action" in keys:
		_coordinator.update_tray()

func _scale_child_windows(parent: Node, scale: float) -> void:
	for child in parent.get_children():
		if child is Window:
			window_system.set_ui_scale(child, scale)
		_scale_child_windows(child, scale)

func _personalization_node_added(node: Node) -> void:
	if node is Window and is_ancestor_of(node):
		_remember_window_defaults(node)
		window_system.set_ui_scale(node, float(_services.client_preferences.get_value("ui_scale")))

func _remember_window_defaults(window: Window) -> void:
	_window_layout_defaults[window] = {"size": window.size, "minimum": window.min_size}
	window.tree_exited.connect(func(): _window_layout_defaults.erase(window), CONNECT_ONE_SHOT)

func _reset_auxiliary_window_layouts() -> void:
	for window in _window_layout_defaults:
		if not is_instance_valid(window):
			continue
		if _coordinator != null and _coordinator.manages_window(window):
			continue
		var chrome := window.get_node_or_null("%Chrome") as Control
		if chrome == null:
			continue
		var layout: Dictionary = _window_layout_defaults[window]
		chrome.host.reset_layout(layout.size, layout.minimum)

func get_avatar_framing() -> Dictionary:
	var panel := _avatar_panel()
	if panel != null and panel.has_method("get_framing_state"):
		return panel.get_framing_state()
	return preload("res://src/avatar/avatar_framing.gd").new().get_state()

func reset_avatar_framing() -> void:
	var panel := _avatar_panel()
	if panel != null and panel.has_method("reset_framing"):
		panel.reset_framing()

func _avatar_panel() -> Control:
	if is_instance_valid(_workspace) and _workspace.has_method("get_avatar_panel"):
		return _workspace.get_avatar_panel()
	return null

func reset_window_layout() -> void:
	_report_layout_reset(_geometry.reset_all())
	_report_layout_reset(_services.settings.reset_layout_values())
	_report_layout_reset(_services.dynamics_settings.clear_section("window"))
	_expanded_size = WindowCoordinator.EXPANDED_LAYOUT.size
	if is_instance_valid(_workspace) and _workspace.has_method("reset_layout_visuals"):
		_workspace.reset_layout_visuals()
	_coordinator.reset_window_layouts()
	_reset_auxiliary_window_layouts()
	var layout: Dictionary = WindowCoordinator.EXPANDED_LAYOUT if _expanded else WindowCoordinator.LOGIN_LAYOUT
	_chrome.host.reset_layout(layout.size, layout.minimum)

func _report_layout_reset(error: Error) -> void:
	if error != OK:
		_log.record_as("business", "settings_save_failed", {"code": "SETTINGS_SAVE_FAILED",
			"phase": "failed", "level": "WARN", "detail": "Window layout reset failed: " + error_string(error)})


## 退出或登出前先把本地记录收口：写不进去只记 WARN 日志，不提示、不拦截、不改变退出流程。
func _flush_workspace_drafts() -> void:
	if is_instance_valid(_workspace) and not _workspace.flush_drafts() and _log != null:
		_log.record_as("business", "settings_save_failed", {
			"module": "app", "code": "SAVE_FAILED", "phase": "failed",
			"level": "WARN", "detail": "workspace draft flush failed before close",
		})


func _workspace_losses() -> Array[String]:
	if not is_instance_valid(_workspace):
		return []
	var warnings: Array[String] = []
	for item in _workspace.loss_warnings():
		warnings.append(str(item))
	return warnings


func _request_persisted_close(action: String) -> void:
	if _closing:
		return
	if not is_instance_valid(_chat):
		_finish_close(action)
		return
	_closing = true
	if is_instance_valid(_workspace):
		_workspace.flush_drafts()
	_chat.prepare_close()
	if _lifecycle != null:
		_lifecycle.stop()
	var result: Dictionary = await _chat.close_persistence()
	_record_close_persistence(action, result, _chat.unsaved_count())
	_closing = false
	_finish_close(action)


func _finish_close(action: String) -> void:
	if action == "logout":
		if is_instance_valid(_session):
			_session.logout()
		return
	if is_instance_valid(_session):
		_session.cancel()
	get_tree().quit()


func _restore_settings(settings: Resource) -> void:
	if settings.load_settings() != OK:
		return
	_restore_volume(settings)
	if _log != null:
		var ratio: Variant = settings.get_value("layout", "ratio", 1.0 / 3.0)
		_log.record_as("system", "state_snapshot", {"level":"DEBUG", "data":{"ratio":ratio, "volume":_chat.get_audio_state().volume}})


func _restore_volume(settings: Resource) -> void:
	var volume: Variant = settings.get_value("audio", "volume", 1.0)
	if (volume is float or volume is int) and is_finite(float(volume)) and volume >= 0 and volume <= 1:
		_chat.set_volume(float(volume))


func _record_startup_phase(phase: String) -> void:
	if _log == null:
		return
	_log.record_as("system", "system_startup", {
		"operation":phase, "outcome":"success",
		"duration_ms":int((Time.get_ticks_usec() - _started_usec) / 1000), "phase":"complete"})


func _log_previous_incomplete() -> void:
	if _log == null:
		return
	for run in _log.list_runs():
		if run.id == _log.get_run_id() or run.get("active", false) or run.get("closed", false):
			continue
		_log.record_as("business", "previous_run_incomplete", {
			"phase":"abnormal", "reason":"abnormal", "uptime_ms":0,
			"pid":int(run.get("pid", 0)), "previous_run_id":str(run.id), "count":1, "level":"WARN"})
		return


func _log_ui(route: String, action: Callable) -> void:
	var started := Time.get_ticks_usec()
	action.call()
	if route == "logs" and _log_problem_tracker != null:
		_log_problem_tracker.set_suppressed(true)
	LogEvents.ui(_log, route, "open", int((Time.get_ticks_usec() - started) / 1000))


func _sync_log_problem(active: bool = false) -> void:
	var shown: bool = _log_problem_tracker.is_active() if _log_problem_tracker != null else active
	if is_instance_valid(_login_page):
		_login_page.set_log_problem(shown)
	if is_instance_valid(_workspace):
		_workspace.set_log_problem(shown)


func _start_performance_sampling() -> void:
	if not runtime.is_headless() and is_instance_valid(_diagnostics):
		_diagnostics.start_sampling()


func _diagnostic_facts() -> Dictionary:
	var facts := {"queue_depth":0, "unsaved":0}
	if _services == null:
		return facts
	if is_instance_valid(_services.storage_worker):
		facts.queue_depth = _services.storage_worker.pending_jobs()
	if _services.persistence != null:
		facts.unsaved = _services.persistence.unsaved_count()
	return facts


func _record_close_persistence(action: String, result: Dictionary, unsaved: int) -> void:
	if _log == null:
		return
	var dropped := int(result.get("data", {}).get("dropped", 0))
	var remaining := maxi(unsaved, int(result.get("unsaved", 0))) + dropped
	var saved := bool(result.get("ok", false)) and remaining == 0
	_log.record_as("business", "app_close_persistence", {
		"phase":"complete" if saved else "failed", "action":action,
		"outcome":"success" if saved else "failure", "level":"INFO" if saved else "ERROR",
		"code":"OK" if saved else str(result.get("code", "SAVE_FAILED")) if not result.get("ok", false) else "SAVE_FAILED",
		"detail":str(result.get("detail", "")) if saved else "Persistence incomplete: %s; unsaved=%d; dropped=%d" % [str(result.get("detail", result.get("code", ""))), remaining, dropped],
		"count":remaining, "data":{"persisted":saved, "unsaved":remaining, "dropped":dropped}})


func _stop_log_producers() -> void:
	if is_instance_valid(_diagnostics):
		_diagnostics.pause()
	if is_instance_valid(_session):
		_session.cancel()
	if _services == null:
		return
	if _services.data_transfer != null:
		_services.data_transfer.set_session("", "")
	if is_instance_valid(_services.storage_worker):
		_services.storage_worker.begin_shutdown()
		_services.storage_worker.wait_to_finish()


func _capture_or_resume() -> void:
	var capture := ""
	for argument in runtime.arguments():
		if argument.begins_with("--capture="):
			capture = argument.trim_prefix("--capture=")

	if not capture.is_empty():
		await get_tree().create_timer(1.0).timeout
		await RenderingServer.frame_post_draw
		var saved: Error = runtime.capture(get_viewport(), capture)
		get_tree().quit(0 if saved == OK else 1)
	elif not runtime.is_headless():
		_session.resume()


func _show_signed_out() -> void:
	_coordinator.close_all()
	_lifecycle.stop()
	if _services != null and _services.data_transfer != null:
		_services.data_transfer.set_session("", "")

	if is_instance_valid(_workspace):
		_workspace.hide()
		_workspace.queue_free()
		_workspace = null

	if is_instance_valid(_login_page):
		_login_page.show()

	if _expanded:
		if window_system.windowed(get_window()):
			_expanded_size = window_system.geometry(get_window()).size
		_expanded = false
		_resize_window(WindowCoordinator.LOGIN_LAYOUT.size, WindowCoordinator.LOGIN_LAYOUT.minimum)
