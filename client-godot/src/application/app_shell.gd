extends Control
## 常驻应用壳：持有服务装配、日志、窗口几何与协调器，按账号会话切换页面。

const AccountLifecycleCoordinator = preload("res://src/application/account_lifecycle_coordinator.gd")
const AccountSession = preload("res://src/session/account_session.gd")
const AccountView = preload("res://src/ui/account_view.gd")
const AppearanceService = preload("res://src/extensions/appearance_service.gd")
const AvatarFraming = preload("res://src/avatar/avatar_framing.gd")
const AvatarPanel = preload("res://src/avatar/avatar_panel.gd")
const CaBundleReader = preload("res://src/network/ca_bundle_reader.gd")
const ChatPreview = preload("res://src/preview/chat_preview.gd")
const ChatWorkspace = preload("res://src/ui/chat_workspace.gd")
const ClientLog = preload("res://src/logging/client_log.gd")
const DecisionDialog = preload("res://src/ui/decision_dialog.gd")
const DecoderFactory = preload("res://src/media/decoder_factory.gd")
const DeviceService = preload("res://src/extensions/device_service.gd")
const EngineLogSink = preload("res://src/logging/engine_log_sink.gd")
const ErrorDialog = preload("res://src/ui/error_dialog.gd")
const ExternalLinkOpener = preload("res://src/platform/external_link_opener.gd")
const GodotCaBundleReader = preload("res://src/platform/godot_ca_bundle_reader.gd")
const ImagePresenter = preload("res://src/ui/image_presenter.gd")
const LocalAccountStore = preload("res://src/storage/local_account_store.gd")
const LogDiagnostics = preload("res://src/logging/log_diagnostics.gd")
const LogEvents = preload("res://src/logging/log_events.gd")
const LogProblemTracker = preload("res://src/logging/log_problem_tracker.gd")
const LogSchema = preload("res://src/logging/log_schema.gd")
const LogWindow = preload("res://src/ui/log_window.gd")
const PasswordEncryption = preload("res://src/platform/password_encryption.gd")
const RuntimeEnvironment = preload("res://src/platform/runtime_environment.gd")
const SecretProtection = preload("res://src/platform/secret_protection.gd")
const Services = preload("res://src/composition/application_services.gd")
const SettingsStore = preload("res://src/storage/settings_store.gd")
const SplitLayout = preload("res://src/ui/workspace_split_layout.gd")
const TlsDiagnostics = preload("res://src/network/tls_diagnostics.gd")
const TlsTrust = preload("res://src/network/tls_trust.gd")
const WindowCoordinator = preload("res://src/application/window_coordinator.gd")
const WindowGeometryStore = preload("res://src/storage/window_geometry_store.gd")
const WindowHostAdapter = preload("res://src/ui/window_host_adapter.gd")
const WindowSystem = preload("res://src/platform/window_system.gd")
const WorldService = preload("res://src/extensions/world_service.gd")
const APP_ICON = preload("res://assets/ui/app_icon.svg")
const CHAT_PREVIEW_SCENE = preload("res://scenes/preview/chat_preview.tscn")
const LOGIN_PAGE_SCENE = preload("res://scenes/ui/pages/account_view.tscn")
const LOG_WINDOW_SCENE = preload("res://scenes/ui/windows/log_window.tscn")
const WORKSPACE_SCENE = preload("res://scenes/ui/pages/chat_workspace.tscn")

const DEFAULT_LAYOUT_PATH := "user://window_layout.cfg"
const ARG_PREVIEW := "--preview"
const ARG_CAPTURE_PREFIX := "--capture="
const CAPTURE_DELAY_SECONDS := 1.0
const USEC_PER_MSEC := 1000.0
const PROJECT_URL := "https://github.com/SheepLiu712/Agent-LuoTianyi"
const ACCOUNT_INFO_CODES: Array[String] = [
	"",
	AccountSession.CODE_OK,
	AccountSession.CODE_PENDING,
	AccountSession.CODE_CHECKING_SERVER,
	AccountSession.CODE_SERVER_CHANGED,
	AccountSession.CODE_ACCOUNT_SELECTED,
	AccountSession.CODE_OPTIONS_CHANGED,
	AccountSession.CODE_ACCOUNT_REMOVED,
	AccountSession.CODE_LOGGED_OUT,
]

@export var appearance: AppearanceService = AppearanceService.new()
@export var world: WorldService = WorldService.new()
@export var devices: DeviceService = DeviceService.new()
@export var decoder_factory: DecoderFactory = DecoderFactory.new()
@export var secret_protection: SecretProtection = SecretProtection.new()
@export var password_encryption: PasswordEncryption = PasswordEncryption.new()
@export var window_system: WindowSystem = WindowSystem.new()
@export var runtime: RuntimeEnvironment = RuntimeEnvironment.new()
@export var ca_bundle_reader: CaBundleReader = GodotCaBundleReader.new()

var _services: Services
var _lifecycle: AccountLifecycleCoordinator
var _coordinator: WindowCoordinator
var _login_page: AccountView
var _workspace: ChatWorkspace
var _is_closing := false
var _geometry: WindowGeometryStore
var _layout_path := DEFAULT_LAYOUT_PATH
var _is_expanded := false
var _expanded_size: Vector2i = WindowCoordinator.EXPANDED_LAYOUT.get("size", Vector2i.ZERO)
var _account_generation := 0
var _account_identity := ""
var _log: ClientLog
var _log_problem_tracker: LogProblemTracker
var _log_window: LogWindow
var _engine_log: EngineLogSink
var _started_usec := Time.get_ticks_usec()
var _started_msec := Time.get_ticks_msec()
var _diagnostics: LogDiagnostics
var _images_presenter: ImagePresenter
var _external_links: ExternalLinkOpener
var _window_layout_defaults: Dictionary[Window, Dictionary] = {}

@onready var _chrome: WindowHostAdapter = %Chrome
@onready var _page_slot: Control = %PageSlot
@onready var _exit_dialog: DecisionDialog = %ExitDialog
@onready var _security_error_notice: Label = %SecurityErrorNotice
@onready var _account_storage_warning_label: Label = %AccountStorageWarningLabel


## 引擎生命周期入口：初始化顺序固定；此 await 方法保留引擎约定名称。
func _ready() -> void:
	if runtime.get_script() == RuntimeEnvironment or window_system.get_script() == WindowSystem:
		push_warning("Application is using a null platform port; check the injected runtime/window resources.")
	var release_title: String = runtime.get_release_title()
	if not release_title.is_empty():
		get_window().title = release_title
	var diagnose := TlsDiagnostics.parse_arguments(runtime.get_user_arguments())
	if bool(diagnose.get("requested", false)):
		var exit_code: int = await _run_tls_diagnostics_async(diagnose)
		if not _is_active_in_tree():
			return
		get_tree().quit(exit_code)
		return
	_geometry = Services.create_window_geometry_store(_layout_path)
	_chrome.configure(_geometry, "login")

	if ARG_PREVIEW in runtime.get_user_arguments():
		_enter_preview_mode()
		return

	_resize_window(
		WindowCoordinator.LOGIN_LAYOUT.get("size", Vector2i.ZERO),
		WindowCoordinator.LOGIN_LAYOUT.get("minimum", Vector2i.ZERO)
	)
	_init_services_and_logging()
	_init_window_coordinator()
	_mount_login_page()

	if not password_encryption.is_available() or not secret_protection.is_available():
		_handle_security_unavailable()
		return

	_mount_account_session()

	await get_tree().process_frame
	if not _is_active_in_tree():
		return
	_record_startup_phase("first_frame")
	if "--verify-startup" in runtime.get_user_arguments():
		print("AGENTLUO_STARTUP_READY")
	_start_performance_sampling()
	await _capture_or_resume_async()


func _exit_tree() -> void:
	_account_generation += 1
	if _coordinator != null:
		_coordinator.dispose()
	if _lifecycle != null:
		_lifecycle.stop()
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
	if _services != null and _services.ui_style != null:
		_services.ui_style.poll_system_theme(_delta)
	if _log != null:
		_log.drain()
	if _engine_log != null:
		_engine_log.flush()


## 取得当前工作区的头像取景；登录前返回默认取景。
func get_avatar_framing() -> Dictionary:
	var panel := _avatar_panel()
	if panel != null:
		return panel.get_framing_state()
	return AvatarFraming.new().get_state()


## 重置当前工作区的头像取景。
func reset_avatar_framing() -> void:
	var panel := _avatar_panel()
	if panel != null:
		panel.reset_framing()


## 当前角色面板宽高比，供角色背景取景框使用。
func get_avatar_background_aspect_ratio() -> float:
	var panel := _avatar_panel()
	if panel != null and panel.size.x > 0.0 and panel.size.y > 0.0:
		return panel.size.x / panel.size.y
	return 0.56


## 恢复默认尺寸与分栏比例，但保留窗口当前位置。
func reset_window_layout() -> void:
	_report_layout_reset(
		_geometry.resize_layout(
			"expanded", WindowCoordinator.EXPANDED_LAYOUT.get("size", Vector2i.ZERO),
			WindowCoordinator.EXPANDED_LAYOUT.get("minimum", Vector2i.ZERO)
		)
	)
	_report_layout_reset(
		_geometry.resize_layout(
			"login", WindowCoordinator.LOGIN_LAYOUT.get("size", Vector2i.ZERO),
			WindowCoordinator.LOGIN_LAYOUT.get("minimum", Vector2i.ZERO)
		)
	)
	_report_layout_reset(
		_geometry.resize_layout(
			"logs", WindowCoordinator.LOGS_LAYOUT.get("size", Vector2i.ZERO),
			WindowCoordinator.LOGS_LAYOUT.get("minimum", Vector2i.ZERO)
		)
	)
	_report_layout_reset(_services.settings.clear_section(SplitLayout.LAYOUT_SECTION))
	_report_layout_reset(_services.dynamics_settings.clear_section("window"))
	_expanded_size = WindowCoordinator.EXPANDED_LAYOUT.get("size", Vector2i.ZERO)
	if is_instance_valid(_workspace):
		_workspace.reset_layout_visuals()
	_coordinator.reset_window_layouts()
	_reset_auxiliary_window_layouts()
	var layout: Dictionary = WindowCoordinator.EXPANDED_LAYOUT if _is_expanded else WindowCoordinator.LOGIN_LAYOUT
	_chrome.reset_layout_preserving_position(
		layout.get("size", Vector2i.ZERO), layout.get("minimum", Vector2i.ZERO)
	)


func _is_active_in_tree() -> bool:
	return is_inside_tree() and not is_queued_for_deletion()


func _run_tls_diagnostics_async(request: Dictionary) -> int:
	var resolved: Dictionary = TlsDiagnostics.resolve_base_url(str(request.get("base_url", "")), _saved_login_server())
	var report: Dictionary
	if bool(resolved.get("ok", false)):
		report = await TlsDiagnostics.new().run_async(str(resolved.get("base_url", "")), self, ca_bundle_reader)
		if not _is_active_in_tree():
			return 1
		report["detail"] = "%s; base_url_source=%s" % [str(report.get("detail", "")), str(resolved.get("source", ""))]
	else:
		report = TlsDiagnostics.create_failure_report(
			str(request.get("base_url", "")),
			str(resolved.get("code", "INVALID_BASE_URL")),
			str(resolved.get("detail", ""))
		)
	print(JSON.stringify(report, "", false))
	return TlsDiagnostics.compute_exit_code(report)


func _saved_login_server() -> String:
	var storage := LocalAccountStore.new(_layout_path.get_base_dir().path_join(Services.ACCOUNT_PROFILE_FILE), null)
	var loaded: Dictionary = storage.read_login_profile()
	if not bool(loaded.get("ok", false)) or not loaded.get("data") is Dictionary:
		return ""
	var data: Dictionary = loaded.get("data", {})
	return str(data.get("server", "")) if data.get("server") is String else ""


func _enter_preview_mode() -> void:
	_exit_dialog.queue_free()
	_resize_window(
		WindowCoordinator.PREVIEW_LAYOUT.get("size", Vector2i.ZERO),
		WindowCoordinator.PREVIEW_LAYOUT.get("minimum", Vector2i.ZERO)
	)
	var preview := CHAT_PREVIEW_SCENE.instantiate() as ChatPreview
	_page_slot.add_child(preview)
	preview.offset_top = 0
	move_child(_chrome, get_child_count() - 1)


func _init_services_and_logging() -> void:
	_images_presenter = ImagePresenter.new(_geometry, window_system)
	add_child(_images_presenter)
	_services = Services.new(_layout_path, runtime, _layout_path.get_base_dir().path_join("logs"))
	_services.ui_style.set_window_system(window_system)
	_services.set_host_callbacks(
		{
			"open_logs": func() -> void: _log_ui(WindowCoordinator.KIND_LOGS, _log_window.open),
			"reset_window_layout": reset_window_layout,
			"get_avatar_framing": get_avatar_framing,
			"reset_avatar_framing": reset_avatar_framing,
			"get_avatar_background_aspect_ratio": get_avatar_background_aspect_ratio,
		}
	)
	_images_presenter.set_ui_style(_services.ui_style)
	_log = _services.log
	_diagnostics = LogDiagnostics.new(_log, _diagnostic_facts, _started_msec)
	add_child(_diagnostics)
	_chrome.set_logger(_log)
	_log_problem_tracker = LogProblemTracker.new()
	_log.entry_added.connect(_log_problem_tracker.record)
	_log_problem_tracker.problem_state_changed.connect(_sync_log_problem)
	ErrorDialog.set_logger(_log)
	# 日志系统自身写盘失败只能回落到引擎通道，避免递归写日志。
	_log.write_failed.connect(func(error: Error) -> void: push_warning("Client log write failed: %s" % error))
	# ensure_ready 内部已通过 write_failed 报告失败。
	var _unused_ready_error: Error = _log.ensure_ready()
	(
		_log
		. record_as(
			"business",
			"app_started",
			{
				"phase": "starting",
				"reason": "normal",
				"uptime_ms": 0,
				"pid": runtime.get_process_id(),
			}
		)
	)
	_log.record_as("system", "system_tls_trust", TlsTrust.get_event_fields(ca_bundle_reader))
	_log_previous_incomplete()
	_record_startup_phase("services_ready")
	_engine_log = EngineLogSink.new(_log)
	runtime.register_logger(_engine_log)
	_init_log_window()


func _init_log_window() -> void:
	_log_window = LOG_WINDOW_SCENE.instantiate() as LogWindow
	_remember_window_defaults(_log_window)
	_window_layout_defaults[_log_window] = WindowCoordinator.LOGS_LAYOUT.duplicate()
	_log_window.setup(_log, runtime)
	_log_window.visibility_changed.connect(
		func() -> void:
			if not _log_window.visible:
				_log_problem_tracker.set_suppressed(false)
	)
	_services.ui_style.apply_view(_log_window, {"CopyButton": "action_copy", "ExportButton": "action_export"})
	_log_window.set_ui_style(_services.ui_style)
	add_child(_log_window)
	_log_window.configure_chrome(_geometry, _log)
	_record_startup_phase("log_window_ready")


func _init_window_coordinator() -> void:
	get_tree().auto_accept_quit = false
	get_window().close_requested.connect(func() -> void: _request_close(WindowCoordinator.ACTION_EXIT))

	var window_factories: Dictionary[String, Callable] = {
		"settings": _services.create_settings_window,
		"dynamics": _services.create_dynamics_window,
	}
	_coordinator = (
		WindowCoordinator.create(self, _exit_dialog, _images_presenter, _geometry, window_factories, _log)
		as WindowCoordinator
	)
	_coordinator.set_chat_draft_probes(
		func() -> bool: return is_instance_valid(_workspace) and _workspace.is_dirty(),
		_flush_workspace_drafts,
		_workspace_losses
	)
	_coordinator.exit_requested.connect(func() -> void: _request_persisted_close_async(WindowCoordinator.ACTION_EXIT))
	_coordinator.logout_requested.connect(
		func() -> void: _request_persisted_close_async(WindowCoordinator.ACTION_LOGOUT)
	)


func _mount_login_page() -> void:
	_login_page = LOGIN_PAGE_SCENE.instantiate() as AccountView
	_page_slot.add_child(_login_page)
	_login_page.exit_requested.connect(func() -> void: _request_close(WindowCoordinator.ACTION_EXIT))
	_login_page.log_requested.connect(func() -> void: _log_ui(WindowCoordinator.KIND_LOGS, _log_window.open))
	_external_links = Services.create_external_link_opener()
	_login_page.feedback_requested.connect(
		func() -> void: _login_page.report_feedback_result(_external_links.open_url(PROJECT_URL))
	)


func _handle_security_unavailable() -> void:
	_log.record_as(
		"system",
		"system_security_component",
		{
			"action": "check",
			"outcome": "failure",
			"reason_code": "SECURITY_UNAVAILABLE",
			"code": "SECURITY_UNAVAILABLE",
			"subject": LogSchema.hash_subject("", "system"),
			"channel": "app",
			"detail": "认证加密组件不可用",
			"phase": "failed",
			"level": "ERROR"
		}
	)
	_security_error_notice.show()
	_security_error_notice.text = "账号与聊天功能暂不可用"
	call_deferred("_present_security_error")


func _mount_account_session() -> void:
	_services.mount_services(self, null, _layout_path, password_encryption, secret_protection, decoder_factory)
	_init_personalization()
	_record_startup_phase("account_mounted")
	_lifecycle = (
		AccountLifecycleCoordinator.create(_services.chat, _services.models, _services.dynamics, _log)
		as AccountLifecycleCoordinator
	)
	_lifecycle.set_optional_services(appearance, world, devices, _services.avatar)
	_login_page.set_logger(_log)
	_login_page.setup(_services.account, _services.ui_style)
	_sync_log_problem()
	_services.account.account_state_changed.connect(_on_account_session_changed)
	var settings: SettingsStore = _services.settings
	_restore_settings(settings)
	_services.chat.state_changed.connect(func(_state: Dictionary) -> void: _save_volume_setting(settings))


func _save_volume_setting(settings: SettingsStore) -> void:
	var volume: float = _services.chat.get_audio_state().get("volume", 1.0)
	if settings.get_value("audio", "volume", 1.0) == volume:
		return
	settings.set_value("audio", "volume", volume)
	if settings.save_settings() != OK:
		_log.record_as(
			"business",
			"settings_save_failed",
			{"code": "SETTINGS_SAVE_FAILED", "detail": "音频音量保存失败", "phase": "failed", "level": "WARN"}
		)


func _present_security_error() -> void:
	ErrorDialog.present(self, "程序文件不完整，无法启动账号与聊天功能。请重新解压或重新安装；日志和问题反馈仍可使用。")


func _on_account_session_changed(state: Dictionary) -> void:
	var identity := _get_account_identity()
	if identity != _account_identity:
		_account_identity = identity
		_account_generation += 1
	var has_storage_error := bool(state.get("storage_error", false))
	var code := str(state.get("code", ""))
	(
		_log
		. record_as(
			"business",
			"account_state",
			{
				"phase": AccountSession.PHASE_NAMES.get(state.get("phase"), "signed_out"),
				"code": AccountSession.CODE_STORAGE_ERROR if has_storage_error else code,
				"detail": str(state.get("detail", "")),
				"reason": "account",
				"level": "WARN" if code not in ACCOUNT_INFO_CODES or has_storage_error else "INFO",
				"uptime_ms": Time.get_ticks_msec() - _started_msec,
				"pid": runtime.get_process_id(),
			}
		)
	)
	_account_storage_warning_label.visible = has_storage_error
	if state.get("phase") == AccountSession.AccountPhase.SIGNED_IN:
		_show_signed_in()
	else:
		_show_signed_out()


func _get_account_identity() -> String:
	if _services == null or not is_instance_valid(_services.account):
		return ""
	var session: Dictionary = _services.account.get_session()
	var parts: Array[String] = [
		str(session.get("server", "")),
		str(session.get("username", "")),
		str(session.get("message_token", "")),
	]
	return JSON.stringify(parts)


func _show_signed_in() -> void:
	if is_instance_valid(_login_page):
		_login_page.hide()
	_mount_workspace()

	if not _is_expanded:
		_is_expanded = true
		_resize_window(_expanded_size, WindowCoordinator.EXPANDED_LAYOUT.get("minimum", Vector2i.ZERO))

	var lifecycle_result: Error = _lifecycle.start(_services.account.get_session())
	if lifecycle_result != OK:
		_log.record_as(
			"business",
			"account_state",
			{
				"phase": "signed_out",
				"code": "ACCOUNT_START_FAILED",
				"reason": "account_start_failed",
				"level": "ERROR",
				"uptime_ms": Time.get_ticks_msec() - _started_msec,
				"pid": runtime.get_process_id()
			}
		)
		_services.account.logout()
		return
	if _services.data_transfer != null:
		_services.data_transfer.start(_services.account.get_session())
	_coordinator.prewarm(WindowCoordinator.KIND_SETTINGS)


func _mount_workspace() -> void:
	if is_instance_valid(_workspace):
		_workspace.show()
		return
	_workspace = WORKSPACE_SCENE.instantiate() as ChatWorkspace
	_page_slot.add_child(_workspace)
	_workspace.setup(
		_services.chat,
		_services.dynamics,
		_services.settings,
		_services.account.get_session(),
		_services.ui_style,
		_log,
		_services.drafts
	)
	_workspace.set_personalization(_services.client_preferences, _services.local_assets)
	_workspace.chat_requested.connect(func() -> void: _log_ui("chat", _chrome.open_window))
	_workspace.dynamics_requested.connect(func() -> void: _open_settings_async(WindowCoordinator.KIND_DYNAMICS))
	_workspace.avatar_edit_requested.connect(_coordinator.open_avatar_async)
	_workspace.settings_requested.connect(func() -> void: _open_settings_async(WindowCoordinator.KIND_SETTINGS))
	_workspace.logs_requested.connect(func() -> void: _log_ui(WindowCoordinator.KIND_LOGS, _log_window.open))
	_workspace.dynamic_post_requested.connect(_open_dynamic_post_async)
	_workspace.image_requested.connect(
		func(provider: Callable) -> void: _images_presenter.open_image(get_window(), provider)
	)
	_workspace.attachment_requested.connect(
		func(provider: Callable, confirm: Callable) -> void:
			_images_presenter.open_image(get_window(), provider, confirm)
	)
	_workspace.attachment_cleared.connect(func() -> void: _images_presenter.close_confirmation(get_window()))
	_sync_log_problem()


func _resize_window(target: Vector2i, minimum: Vector2i) -> void:
	var is_expanded: bool = _is_expanded or ARG_PREVIEW in runtime.get_user_arguments()
	_chrome.set_login_mode(not is_expanded)
	_chrome.select_layout("expanded" if is_expanded else "login", target, minimum)


func _open_settings_async(kind: String) -> void:
	if not is_inside_tree():
		return
	await _coordinator.open_async(kind)


func _open_dynamic_post_async(post: Dictionary) -> void:
	if post.is_empty() or not is_inside_tree():
		return
	var generation := _account_generation
	var is_opened: bool = await _coordinator.open_post_async(post)
	if not _is_active_in_tree() or generation != _account_generation:
		return
	_services.dynamics.dismiss_preview(str(post.get("id", "")))
	if not is_opened:
		ErrorDialog.present(self, "暂时无法打开这条动态，可能已被删除。")


func _request_close(action: String) -> void:
	if action == WindowCoordinator.ACTION_EXIT and _coordinator != null and _coordinator.try_hide_to_tray():
		return
	if _log != null:
		_log.record_as(
			"business",
			"window_state_changed",
			{
				"phase": "close",
				"reason": action,
				"action": "close",
				"route": "main",
				"uptime_ms": Time.get_ticks_msec() - _started_msec,
				"pid": runtime.get_process_id()
			}
		)
	if _coordinator != null:
		_coordinator.request_close(action)


func _init_personalization() -> void:
	_coordinator.set_personalization(_services.client_preferences, window_system, _services.system_tray, APP_ICON)
	_services.client_preferences.values_changed.connect(_on_preferences_changed)
	get_tree().node_added.connect(_on_node_added)
	_on_preferences_changed(["always_on_top", "ui_scale", "close_action"])


func _on_preferences_changed(keys: Array[String]) -> void:
	if "always_on_top" in keys:
		window_system.set_always_on_top(get_window(), bool(_services.client_preferences.get_value("always_on_top")))
	if "ui_scale" in keys:
		var scale := float(_services.client_preferences.get_value("ui_scale"))
		window_system.set_ui_scale(get_window(), scale)
		_scale_child_windows(self, scale)
	if "close_action" in keys:
		_coordinator.update_tray()


func _scale_child_windows(parent: Node, scale: float) -> void:
	for child: Node in parent.get_children():
		if child is Window:
			window_system.set_ui_scale(child, scale)
		_scale_child_windows(child, scale)


func _on_node_added(node: Node) -> void:
	if node is Window and is_ancestor_of(node):
		_remember_window_defaults(node)
		window_system.set_ui_scale(node, float(_services.client_preferences.get_value("ui_scale")))


func _remember_window_defaults(window: Window) -> void:
	_window_layout_defaults[window] = {"size": window.size, "minimum": window.min_size}
	window.tree_exited.connect(func() -> void: _window_layout_defaults.erase(window), CONNECT_ONE_SHOT)


func _reset_auxiliary_window_layouts() -> void:
	for window: Window in _window_layout_defaults:
		if not is_instance_valid(window):
			continue
		if _coordinator != null and _coordinator.manages_window(window):
			continue
		if window.transient:
			continue
		var layout: Dictionary = _window_layout_defaults[window]
		if window == _log_window:
			_log_window.reset_layout_preserving_position(
				layout.get("size", Vector2i.ZERO), layout.get("minimum", Vector2i.ZERO)
			)
			continue
		# 其余辅助窗口沿用项目的唯一名 Chrome 宿主契约。
		var chrome := window.get_node_or_null("%Chrome") as WindowHostAdapter
		if chrome != null and chrome.is_bound_to(window):
			chrome.reset_layout_preserving_position(
				layout.get("size", Vector2i.ZERO), layout.get("minimum", Vector2i.ZERO)
			)


func _avatar_panel() -> AvatarPanel:
	return _workspace.get_avatar_panel() if is_instance_valid(_workspace) else null


func _report_layout_reset(error: Error) -> void:
	if error != OK:
		_log.record_as(
			"business",
			"settings_save_failed",
			{
				"code": "SETTINGS_SAVE_FAILED",
				"phase": "failed",
				"level": "WARN",
				"detail": "Window layout reset failed: " + error_string(error)
			}
		)


func _flush_workspace_drafts() -> void:
	if is_instance_valid(_workspace) and not _workspace.flush_drafts() and _log != null:
		(
			_log
			. record_as(
				"business",
				"settings_save_failed",
				{
					"module": "app",
					"code": "SAVE_FAILED",
					"phase": "failed",
					"level": "WARN",
					"detail": "workspace draft flush failed before close",
				}
			)
		)


func _workspace_losses() -> Array[String]:
	if not is_instance_valid(_workspace):
		return []
	return _workspace.loss_warnings()


func _request_persisted_close_async(action: String) -> void:
	if _is_closing:
		return
	if _services == null or not is_instance_valid(_services.chat):
		_finish_close(action)
		return
	_is_closing = true
	var generation := _account_generation
	var closing_chat := _services.chat
	_flush_workspace_drafts()
	closing_chat.prepare_close()
	if _lifecycle != null:
		_lifecycle.stop()
	var result: Dictionary = await closing_chat.close_persistence_async()
	if not _is_active_in_tree():
		return
	_is_closing = false
	if generation != _account_generation or not is_instance_valid(closing_chat) or closing_chat != _services.chat:
		return
	_record_close_persistence(action, result, closing_chat.unsaved_count())
	_finish_close(action)


func _finish_close(action: String) -> void:
	var account: AccountSession = _services.account if _services != null else null
	if action == WindowCoordinator.ACTION_LOGOUT:
		if is_instance_valid(account):
			account.logout()
		return
	if is_instance_valid(account):
		account.cancel()
	get_tree().quit()


func _restore_settings(settings: SettingsStore) -> void:
	if settings.load_settings() != OK:
		return
	_restore_volume(settings)
	if _log != null:
		var ratio: Variant = settings.get_value(
			SplitLayout.LAYOUT_SECTION, SplitLayout.RATIO_KEY, SplitLayout.DEFAULT_SPLIT_RATIO
		)
		_log.record_as(
			"system",
			"state_snapshot",
			{"level": "DEBUG", "data": {"ratio": ratio, "volume": _services.chat.get_audio_state().get("volume", 1.0)}}
		)


func _restore_volume(settings: SettingsStore) -> void:
	var volume: Variant = settings.get_value("audio", "volume", 1.0)
	if (volume is float or volume is int) and is_finite(float(volume)) and volume >= 0 and volume <= 1:
		_services.chat.set_volume(float(volume))


func _record_startup_phase(phase: String) -> void:
	if _log == null:
		return
	_log.record_as(
		"system",
		"system_startup",
		{
			"operation": phase,
			"outcome": "success",
			"duration_ms": floori(float(Time.get_ticks_usec() - _started_usec) / USEC_PER_MSEC),
			"phase": "complete"
		}
	)


func _log_previous_incomplete() -> void:
	if _log == null:
		return
	for run: Dictionary in _log.list_runs():
		if str(run.get("id", "")) == _log.get_run_id() or run.get("active", false) or run.get("closed", false):
			continue
		_log.record_as(
			"business",
			"previous_run_incomplete",
			{
				"phase": "abnormal",
				"reason": "abnormal",
				"uptime_ms": 0,
				"pid": int(run.get("pid", 0)),
				"previous_run_id": str(run.get("id", "")),
				"count": 1,
				"level": "WARN"
			}
		)
		return


func _log_ui(route: String, action: Callable) -> void:
	var started := Time.get_ticks_usec()
	action.call()
	if route == WindowCoordinator.KIND_LOGS and _log_problem_tracker != null:
		_log_problem_tracker.set_suppressed(true)
	LogEvents.record_ui_access(_log, route, "open", floori(float(Time.get_ticks_usec() - started) / USEC_PER_MSEC))


func _sync_log_problem(is_active: bool = false) -> void:
	var is_shown: bool = _log_problem_tracker.is_active() if _log_problem_tracker != null else is_active
	if is_instance_valid(_login_page):
		_login_page.set_log_problem(is_shown)
	if is_instance_valid(_workspace):
		_workspace.set_log_problem(is_shown)


func _start_performance_sampling() -> void:
	if not runtime.is_headless() and is_instance_valid(_diagnostics):
		_diagnostics.start_sampling()


func _diagnostic_facts() -> Dictionary:
	var facts: Dictionary = {"queue_depth": 0, "unsaved": 0}
	if _services == null:
		return facts
	if is_instance_valid(_services.storage_worker):
		facts["queue_depth"] = _services.storage_worker.count_pending_jobs()
	if _services.persistence != null:
		facts["unsaved"] = _services.persistence.unsaved_count()
	return facts


func _record_close_persistence(action: String, result: Dictionary, unsaved: int) -> void:
	if _log == null:
		return
	var data: Dictionary = result.get("data", {})
	var dropped := int(data.get("dropped", 0))
	var remaining := maxi(unsaved, int(result.get("unsaved", 0))) + dropped
	var is_saved := bool(result.get("ok", false)) and remaining == 0
	var code := "OK"
	var detail := str(result.get("detail", ""))
	if not is_saved:
		code = str(result.get("code", "SAVE_FAILED")) if not bool(result.get("ok", false)) else "SAVE_FAILED"
		detail = (
			"Persistence incomplete: %s; unsaved=%d; dropped=%d"
			% [
				str(result.get("detail", result.get("code", ""))),
				remaining,
				dropped,
			]
		)
	(
		_log
		. record_as(
			"business",
			"app_close_persistence",
			{
				"phase": "complete" if is_saved else "failed",
				"action": action,
				"outcome": "success" if is_saved else "failure",
				"level": "INFO" if is_saved else "ERROR",
				"code": code,
				"detail": detail,
				"count": remaining,
				"data": {"persisted": is_saved, "unsaved": remaining, "dropped": dropped},
			}
		)
	)


func _stop_log_producers() -> void:
	if is_instance_valid(_diagnostics):
		_diagnostics.pause()
	if _services == null:
		return
	if is_instance_valid(_services.account):
		_services.account.cancel()
	if _services.data_transfer != null:
		_services.data_transfer.set_session("", "")
	if is_instance_valid(_services.storage_worker):
		_services.storage_worker.begin_shutdown()
		_services.storage_worker.wait_to_finish()


func _capture_or_resume_async() -> void:
	var capture := ""
	for argument: String in runtime.get_user_arguments():
		if argument.begins_with(ARG_CAPTURE_PREFIX):
			capture = argument.trim_prefix(ARG_CAPTURE_PREFIX)
	if not capture.is_empty():
		await get_tree().create_timer(CAPTURE_DELAY_SECONDS).timeout
		if not _is_active_in_tree():
			return
		await RenderingServer.frame_post_draw
		if not _is_active_in_tree():
			return
		var capture_error: Error = runtime.capture(get_viewport(), capture)
		get_tree().quit(0 if capture_error == OK else 1)
	elif not runtime.is_headless() and is_instance_valid(_services.account):
		await _services.account.resume_saved_login_async()


func _show_signed_out() -> void:
	if _coordinator != null:
		_coordinator.close_all()
	if _lifecycle != null:
		_lifecycle.stop()
	if _services != null and _services.data_transfer != null:
		_services.data_transfer.set_session("", "")

	if is_instance_valid(_workspace):
		_workspace.hide()
		_workspace.queue_free()
		_workspace = null

	if is_instance_valid(_login_page):
		_login_page.show()

	if _is_expanded:
		if window_system.is_windowed(get_window()):
			_expanded_size = window_system.get_geometry(get_window()).size
		_is_expanded = false
		_resize_window(
			WindowCoordinator.LOGIN_LAYOUT.get("size", Vector2i.ZERO),
			WindowCoordinator.LOGIN_LAYOUT.get("minimum", Vector2i.ZERO)
		)
