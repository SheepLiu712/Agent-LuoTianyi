extends MarginContainer
## 存储与缓存设置：显示磁盘快照、管理缓存策略与目录，并导入 Python 客户端媒体。

const AccountStore = preload("res://src/storage/account_store.gd")
const SettingsStore = preload("res://src/storage/settings_store.gd")
const MigrationPort = preload("res://src/storage/python_media_migration_port.gd")
const CachePolicy = preload("res://src/storage/cache_policy.gd")
const CacheSettingsController = preload("res://src/session/cache_settings_controller.gd")
const ClientPreferences = preload("res://src/application/client_preferences.gd")
const UiStyleController = preload("res://src/application/ui_style_controller.gd")
const ClientLog = preload("res://src/logging/client_log.gd")
const ModuleLogger = preload("res://src/logging/module_logger.gd")
const StatusBanner = preload("res://src/ui/status_banner.gd")
const UiMotion = preload("res://src/ui/ui_motion.gd")
const SettingsUiFactory = preload("res://src/ui/settings_ui_factory.gd")
const UnifiedDropdown = preload("res://src/ui/unified_dropdown.gd")
const DROPDOWN_SCENE = preload("res://scenes/ui/components/unified_dropdown.tscn")
const CacheUsageBar = preload("res://src/ui/cache_usage_bar.gd")
const DecisionDialog = preload("res://src/ui/decision_dialog.gd")
const ErrorDialog = preload("res://src/ui/error_dialog.gd")
const BUTTON_START := "开始扫描"
const BUTTON_RESCAN := "重新扫描"
const BUTTON_SCANNING := "正在扫描…"
const LABEL_UNSCANNED := "尚未扫描"
const ACTION_START := "start"
const ACTION_DETECT := "detect"
const ACTION_IMPORT := "import"
const PYTHON_PICKER_RATIO := 0.7
const MEDIA_DIRECTORY_PICKER_RATIO := 0.65
const SECONDS_PER_MINUTE := 60
const SCAN_TIME_DISPLAY_LENGTH := 16
const MIB_PER_GIB := 1024
const CODE_CLEANUP_PARTIAL := "PARTIAL"

var _controller: CacheSettingsController
var _ui_style: UiStyleController
var _log: ModuleLogger
var _prefs: ClientPreferences
var _migration_kind := StatusBanner.StatusKind.MUTED
var _cache_kind := StatusBanner.StatusKind.MUTED
var _has_scan_succeeded := false
var _has_importable_media := false
var _has_imported_all := false
var _button_action := ACTION_START
var _is_policy_ui_ready := false
var _is_storage_extra_ready := false
var _has_configuration := false
var _configuration_generation := 0
var _active_scan_generation := -1
var _cleanup_controller: CacheSettingsController
var _clear_cache: Callable
var _account_store: AccountStore
var _cache_directory := ""
var _migration: MigrationPort
var _app_data_directory := ""
var _settings_store: SettingsStore
var _scope := ""
var _cache_stats_labels: Dictionary[String, Label] = {}
var _storage_bar: CacheUsageBar
var _storage_summary: Label
var _storage_limit_label: Label
var _storage_audio_label: Label
var _storage_image_label: Label
var _capacity_dropdown: UnifiedDropdown
var _cleanup_mode_by_id: Dictionary[String, Dictionary] = {}
var _media_dir_input: LineEdit
var _media_dir_btn: Button
var _pending_media_dir := ""

@onready var _media_dir_picker: FileDialog = %MediaDirectoryPicker
@onready var _migrate_dir_dialog: DecisionDialog = %MediaDirectoryDialog


func _ready() -> void:
	_bind_controller()
	_bind_preferences()
	_ensure_policy_ui()
	_ensure_storage_extras()
	UiMotion.bind_interactive_cursors(self)
	%ClearCache.pressed.connect(_request_clear)
	%MigrateMedia.pressed.connect(_request_migrate)
	%BrowsePython.pressed.connect(_request_pick)
	%PythonPicker.file_selected.connect(_on_python_selected)
	%PythonPicker.canceled.connect(%PythonPicker.hide)
	%ClearDialog.confirmed.connect(_on_clear_dialog_confirmed_async)
	%MigrationDialog.confirmed.connect(_on_migration_dialog_confirmed)
	%RefreshUsage.pressed.connect(_on_refresh_usage_pressed_async)
	_media_dir_picker.dir_selected.connect(_on_media_dir_selected)
	_media_dir_picker.canceled.connect(_media_dir_picker.hide)
	_migrate_dir_dialog.confirmed.connect(_on_migrate_dir_dialog_confirmed)
	visibility_changed.connect(_on_visibility_changed)
	_refresh_controller_view()


func _exit_tree() -> void:
	_cancel_pending_operations()
	_unbind_controller()
	if _prefs != null and _prefs.values_changed.is_connected(_on_preferences_changed):
		_prefs.values_changed.disconnect(_on_preferences_changed)
	if _ui_style != null and _ui_style.style_changed.is_connected(_on_style_changed):
		_ui_style.style_changed.disconnect(_on_style_changed)


func set_logger(logger: ClientLog) -> void:
	if logger == null:
		return
	_log = logger.create_module_logger("settings")
	if _controller == null:
		set_cache_controller(CacheSettingsController.new(_log))
	else:
		_controller.set_logger(_log)


func setup(
	clear_cache: Callable,
	storage_service: AccountStore = null,
	cache_directory: String = "",
	migration: MigrationPort = null,
	app_data_directory: String = "",
	settings_store: SettingsStore = null,
	scope: String = ""
) -> void:
	_cancel_pending_operations()
	_clear_cache = clear_cache
	_account_store = storage_service
	_cache_directory = cache_directory
	_migration = migration
	_app_data_directory = app_data_directory
	_settings_store = settings_store
	_scope = scope
	_has_configuration = true
	_configure_controller()
	if is_node_ready():
		_refresh_controller_view()


func set_media_migration(migration: MigrationPort) -> void:
	_migration = migration
	if _controller != null:
		_controller.set_migration(migration)
	if is_node_ready():
		_apply_migration()
		if is_visible_in_tree():
			_reset_import_view()


func set_ui_style(ui_style: UiStyleController) -> void:
	if _ui_style != null and _ui_style.style_changed.is_connected(_on_style_changed):
		_ui_style.style_changed.disconnect(_on_style_changed)
	_ui_style = ui_style
	if _ui_style != null:
		_ui_style.style_changed.connect(_on_style_changed)
	if is_node_ready():
		_on_style_changed()


func set_cache_controller(controller: CacheSettingsController) -> void:
	if controller == null or controller == _controller:
		return
	_cancel_pending_operations()
	_unbind_controller()
	_controller = controller
	if _log != null:
		_controller.set_logger(_log)
	_configure_controller()
	if is_node_ready():
		_bind_controller()
		_refresh_controller_view()


func setup_storage_controls(preferences: ClientPreferences) -> void:
	if _prefs != null and _prefs.values_changed.is_connected(_on_preferences_changed):
		_prefs.values_changed.disconnect(_on_preferences_changed)
	_prefs = preferences
	if is_node_ready():
		_bind_preferences()
		_sync_storage_controls()


func apply_theme_palette(palette: Dictionary, is_dark: bool) -> void:
	if not _is_storage_extra_ready:
		return
	var accent: Color = palette.get("accent", Color("66ccff"))
	SettingsUiFactory.apply_dark_surfaces(self, is_dark, palette)
	_storage_bar.apply_palette(accent, is_dark)


func _on_style_changed() -> void:
	StatusBanner.apply_surface_status(%MigrationStatusPanel, %MigrationStatus, _migration_kind, _ui_style)
	if %CacheStatusPanel.visible:
		StatusBanner.apply_surface_status(%CacheStatusPanel, %CacheStatus, _cache_kind, _ui_style)


func _apply_migration() -> void:
	%MigrateMedia.disabled = not _has_migration()
	%BrowsePython.disabled = not _has_migration()
	if not _has_migration():
		%PythonPath.text = ""
		%PythonPath.tooltip_text = ""
		_button_action = ACTION_START
		_set_migration_status("导入暂不可用。", StatusBanner.StatusKind.MUTED)
		_update_import_button(false)
		return
	var state: Dictionary = _controller.get_migration_state()
	# 预暖时同步一次已有进度，不能把历史导入量当成刚刚发生的缓存变化。
	_on_migration_progress_changed(state)


func _refresh_scan() -> void:
	if not _has_migration():
		_set_migration_status("导入暂不可用。", StatusBanner.StatusKind.MUTED)
		return
	var result := _controller.scan_migration()
	_show_target()
	_apply_scan(result)


func _reset_import_view() -> void:
	if _controller != null and _controller.is_migration_busy():
		_update_import_button(true)
		return
	_has_scan_succeeded = false
	_has_importable_media = false
	_has_imported_all = false
	_show_target()
	if not _has_migration():
		_button_action = ACTION_START
		_set_migration_status("导入暂不可用。", StatusBanner.StatusKind.MUTED)
	else:
		_button_action = ACTION_DETECT if not %PythonPath.text.strip_edges().is_empty() else ACTION_START
		_set_migration_status("", StatusBanner.StatusKind.MUTED)
	_update_import_button(false)


func _show_target() -> void:
	var path := _controller.get_migration_target() if _has_migration() else ""
	%PythonPath.text = path
	%PythonPath.tooltip_text = path


func _apply_scan(result: Dictionary) -> void:
	_has_scan_succeeded = bool(result.get("ok", false))
	var audio := int(result.get("audio_count", 0))
	var images := int(result.get("image_count", 0))
	var pending_audio := int(result.get("pending_audio_count", 0))
	var pending_images := int(result.get("pending_image_count", 0))
	_has_imported_all = _has_scan_succeeded and bool(result.get("already_imported", false))
	_has_importable_media = _has_scan_succeeded and pending_audio + pending_images > 0
	if not _has_scan_succeeded:
		_button_action = ACTION_DETECT if not %PythonPath.text.strip_edges().is_empty() else ACTION_START
		_update_import_button(false)
		_show_scan_failure(result)
		return
	_button_action = ACTION_IMPORT if _has_importable_media or _has_imported_all else ACTION_DETECT
	_update_import_button(false)
	_set_migration_status(_scan_summary(result, audio, images), _scan_kind())


func _show_scan_failure(result: Dictionary) -> void:
	var code := str(result.get("code", MigrationPort.CODE_TARGET_MISSING))
	var kind := StatusBanner.StatusKind.ERROR
	if code == MigrationPort.CODE_TARGET_MISSING:
		kind = StatusBanner.StatusKind.MUTED if %PythonPath.text.is_empty() else StatusBanner.StatusKind.WARNING
	_set_migration_status(_scan_failure(code), kind)


func _scan_kind() -> String:
	if _has_imported_all:
		return StatusBanner.StatusKind.SUCCESS
	var has_mismatch := _has_migration() and bool(_controller.get_migration_state().get("mismatch", false))
	return (
		StatusBanner.StatusKind.WARNING
		if has_mismatch or not _has_importable_media
		else StatusBanner.StatusKind.SUCCESS
	)


func _scan_summary(result: Dictionary, audio: int, images: int) -> String:
	if bool(result.get("already_imported", false)):
		return "已导入：语音 %d 条，图片 %d 张。" % [audio, images]
	var pending_audio := int(result.get("pending_audio_count", 0))
	var pending_images := int(result.get("pending_image_count", 0))
	var text := "没有可导入的媒体。"
	if pending_audio + pending_images > 0:
		text = (
			("新增：语音 %d 条，图片 %d 张。" if bool(result.get("has_previous_import", false)) else "可导入：语音 %d 条，图片 %d 张。")
			% [pending_audio, pending_images]
		)
	var unmatched := int(result.get("unmatched_count", 0))
	if unmatched > 0:
		text += " 另有 %d 张图片无法匹配，将跳过。" % unmatched
	var missing: Array[String] = []
	if not bool(result.get("has_audio", false)):
		missing.append("语音")
	if not bool(result.get("has_images", false)):
		missing.append("图片")
	if not missing.is_empty():
		text += " 缺少%s目录。" % "、".join(missing)
	if _has_migration() and bool(_controller.get_migration_state().get("mismatch", false)):
		text += " 客户端账号与当前登录不同，导入前会确认。"
	return text


func _scan_failure(code: String) -> String:
	match code:
		MigrationPort.CODE_TARGET_INVALID:
			return "不是可识别的客户端程序，请重新选择。"
		MigrationPort.CODE_TARGET_MISSING:
			return "目标目录不存在，请重新选择程序。" if not %PythonPath.text.is_empty() else "尚未选择客户端程序。"
		_:
			return "导入暂不可用，请重新选择程序。"


func _update_import_button(is_busy: bool) -> void:
	var is_blocked := is_busy or _is_storage_busy()
	var is_enabled := _has_migration() and not is_blocked
	if _button_action == ACTION_IMPORT:
		is_enabled = is_enabled and _has_importable_media and not _has_imported_all
	%MigrateMedia.disabled = not is_enabled
	%MigrateMedia.text = _action_text()
	%BrowsePython.disabled = not _has_migration() or is_blocked
	_update_cache_controls(is_blocked)


func _action_text() -> String:
	match _button_action:
		ACTION_IMPORT:
			return "导入媒体…"
		ACTION_DETECT:
			return "重新检测"
		_:
			return "开始检测"


func _request_pick() -> void:
	if not _has_migration() or _is_storage_busy():
		return
	%PythonPicker.popup_centered_ratio(PYTHON_PICKER_RATIO)


func _on_python_selected(path: String) -> void:
	if not _has_migration() or _is_storage_busy():
		return
	var result := _controller.select_migration_target(path)
	_show_target()
	_apply_scan(result)


func _request_clear() -> void:
	if _is_storage_busy():
		_set_cache_status("正在导入媒体，请等导入完成后再清理。", StatusBanner.StatusKind.WARNING)
		return
	var plan := _build_plan()
	%ClearDialog.dialog_text = _confirmation_text(plan)
	%ClearDialog.popup_centered()


func _on_clear_dialog_confirmed_async() -> void:
	if _controller == null or not _controller.begin_cleanup():
		return
	var controller := _controller
	var generation := _configuration_generation
	var mode := _selected_mode()
	_cleanup_controller = controller
	_update_cache_controls()
	_update_import_button(false)
	_set_cache_status("正在清理…", StatusBanner.StatusKind.INFO)
	await get_tree().process_frame
	if not is_inside_tree() or generation != _configuration_generation or controller != _controller:
		return
	_cleanup_controller = null
	var outcome := controller.execute_cleanup(mode)
	_update_import_button(false)
	_render_cache_stats()
	if bool(outcome.get("ok", false)):
		var kind := (
			StatusBanner.StatusKind.SUCCESS
			if int(outcome.get("removed_count", 0)) > 0
			else StatusBanner.StatusKind.INFO
		)
		_set_cache_status(_clear_result_text(outcome), kind)
	else:
		_show_cleanup_failure(outcome)


func _request_migrate() -> void:
	if not _has_migration() or _is_storage_busy():
		return
	if _button_action != ACTION_IMPORT:
		if _controller.get_migration_target().strip_edges().is_empty():
			_request_pick()
		else:
			_refresh_scan()
		return
	if not _has_scan_succeeded:
		_refresh_scan()
		return
	%MigrationDialog.dialog_text = _confirmation()
	%MigrationDialog.popup_centered()


func _confirmation() -> String:
	var text := "把 Python 客户端保存的语音与历史图片复制到当前账号？\n\n只新增、不覆盖：已有缓存保持不变，源文件保留。"
	var state := _controller.get_migration_state()
	if bool(state.get("mismatch", false)):
		var scan: Dictionary = state.get("scan", {})
		var account_value: Variant = scan.get("account")
		var account: Dictionary = account_value if account_value is Dictionary else {}
		text = (
			"%s\n\n注意：Python 客户端记录的是 %s @ %s，与当前登录不同；媒体仍会写入当前账号。"
			% [
				text,
				str(account.get("username", "未知账号")),
				str(account.get("server_url", "未知服务器")),
			]
		)
	return text


func _on_migration_dialog_confirmed() -> void:
	if not _has_migration() or _is_storage_busy():
		return
	_set_migration_status("正在导入 Python 客户端媒体…", StatusBanner.StatusKind.INFO)
	_update_import_button(true)
	_controller.import_media()


func _on_migration_progress_changed(state: Dictionary) -> void:
	if not _has_migration():
		return
	var is_busy := bool(state.get("busy", false))
	var mode := str(state.get("mode", MigrationPort.mode_text(MigrationPort.RunMode.IDLE)))
	var imported := int(state.get("imported", 0))
	_update_import_button(is_busy)
	if is_busy:
		_show_migration_progress(state)
	else:
		_show_migration_result(state, mode, imported)


func _show_migration_progress(state: Dictionary) -> void:
	_set_migration_status(
		(
			"正在导入 %d / %d（语音 %d / %d，图片 %d / %d）…"
			% [
				int(state.get("done", 0)),
				int(state.get("total", 0)),
				int(state.get("audio_done", 0)),
				int(state.get("audio_total", 0)),
				int(state.get("image_done", 0)),
				int(state.get("image_total", 0)),
			]
		),
		StatusBanner.StatusKind.INFO
	)


func _show_migration_result(state: Dictionary, mode: String, imported: int) -> void:
	if mode == MigrationPort.mode_text(MigrationPort.RunMode.DONE):
		_show_done(state)
	elif mode == MigrationPort.mode_text(MigrationPort.RunMode.UNAVAILABLE):
		_set_detection_action()
		_set_migration_status(_unavailable(str(state.get("code", ""))), StatusBanner.StatusKind.ERROR)
	elif mode == MigrationPort.mode_text(MigrationPort.RunMode.INCREMENTAL) and imported > 0:
		_set_migration_status("已按需导入 %d 条语音。" % imported, StatusBanner.StatusKind.SUCCESS)


func _show_done(state: Dictionary) -> void:
	if not _migration_failure(state):
		_refresh_scan()
		return
	_set_migration_status(_summary(state), StatusBanner.StatusKind.WARNING)
	if str(state.get("code", "")) != MigrationPort.CODE_PARTIAL:
		_set_detection_action()


func _set_detection_action() -> void:
	_button_action = ACTION_DETECT if not %PythonPath.text.strip_edges().is_empty() else ACTION_START
	_update_import_button(false)


func _unavailable(code: String) -> String:
	if code == MigrationPort.CODE_STORAGE_UNAVAILABLE:
		return "缓存目录不可用，请先登录后再导入。"
	if _is_unavailable_code(code):
		return _scan_failure(code)
	return "导入暂不可用，请重新选择 Python 客户端程序。"


func _migration_failure(state: Dictionary) -> bool:
	var code := str(state.get("code", ""))
	return _is_unavailable_code(code) or code == MigrationPort.CODE_PARTIAL


func _summary(state: Dictionary) -> String:
	var code := str(state.get("code", ""))
	if code == MigrationPort.CODE_SOURCE_EMPTY:
		return "选中的客户端里没有可导入的媒体文件。"
	if _is_unavailable_code(code):
		return _unavailable(code)
	if int(state.get("failed", 0)) > 0:
		return "部分文件未导入，已成功的内容会保留；未成功的条目会在翻看历史时自动重试。"
	return (
		"已处理 %d 条（语音 %d、图片 %d）：导入 %d 条，跳过 %d 条，失败 %d 条。"
		% [
			int(state.get("done", 0)),
			int(state.get("audio_total", 0)),
			int(state.get("image_total", 0)),
			int(state.get("imported", 0)),
			int(state.get("skipped", 0)),
			int(state.get("failed", 0)),
		]
	)


func _on_refresh_usage_pressed_async() -> void:
	if _controller == null:
		return
	var controller := _controller
	var generation := controller.begin_scan()
	if generation < 0:
		return
	var configuration_generation := _configuration_generation
	_active_scan_generation = generation
	_update_scan_controls()
	await get_tree().process_frame
	if not is_inside_tree() or configuration_generation != _configuration_generation or controller != _controller:
		controller.cancel_scan(generation)
		return
	_active_scan_generation = -1
	var usage := controller.complete_scan(generation)
	if usage.is_empty():
		controller.cancel_scan(generation)
		_render_unscanned()
		return
	_render_usage(usage.get("root", {}), usage.get("cache", {}))
	_render_cache_stats()
	_update_scan_controls()


func _render_usage(root_data: Dictionary, cache_data: Dictionary) -> void:
	var client: int = root_data.get("directory_bytes", -1)
	var total: int = root_data.get("total_bytes", -1)
	var free: int = root_data.get("free_bytes", -1)
	var account: int = cache_data.get("directory_bytes", -1)
	var is_known := client >= 0 and total > 0 and free >= 0 and free <= total
	var client_used := 0
	if is_known:
		client_used = mini(client, total - free)
		var other_used := maxi(0, total - free - client_used)
		%StorageTotal.text = "整盘 %s" % _format_bytes(total)
		_set_usage_legend(
			_format_bytes(client_used),
			_format_bytes(other_used),
			_format_bytes(free)
		)
		%AccountNote.text = "其中本账号语音缓存：%s" % (_format_bytes(account) if account >= 0 else "暂不可用")
	else:
		%StorageTotal.text = "整盘 --"
		_set_usage_legend("--", "--", "--")
		%AccountNote.text = "其中本账号语音缓存：%s" % (_format_bytes(account) if account >= 0 else "暂不可用")


func _render_unscanned() -> void:
	%StorageTotal.text = "整盘 --"
	_set_usage_legend("--", "--", "--")
	%AccountNote.text = "其中本账号语音缓存：--"
	_render_cache_stats_unscanned()
	_update_scan_controls()


func _update_scan_controls() -> void:
	var usage := _controller.get_usage_state() if _controller != null else {}
	var is_scanning := bool(usage.get("is_scanning", false))
	var last_scan_at := int(usage.get("last_scan_at", 0))
	var has_snapshot := bool(usage.get("has_snapshot", false))
	%RefreshUsage.disabled = _controller == null or is_scanning
	%RefreshUsage.text = (
		BUTTON_SCANNING if is_scanning else (BUTTON_RESCAN if has_snapshot or last_scan_at > 0 else BUTTON_START)
	)
	%LastScan.text = LABEL_UNSCANNED if last_scan_at <= 0 else "上次扫描：%s" % _format_scan_time(last_scan_at)


func _format_scan_time(timestamp: int) -> String:
	var bias: int = int(Time.get_time_zone_from_system().get("bias", 0)) * SECONDS_PER_MINUTE
	return Time.get_datetime_string_from_unix_time(timestamp + bias).replace("T", " ").substr(
		0, SCAN_TIME_DISPLAY_LENGTH
	)


func _load_saved_usage() -> void:
	var usage := _controller.load_usage() if _controller != null else {}
	if usage.is_empty():
		_render_unscanned()
	else:
		_render_usage(usage.get("root", {}), usage.get("cache", {}))
		_update_scan_controls()


func _set_usage_legend(
	client_value: String,
	other_value: String,
	free_value: String
) -> void:
	%ClientValue.text = client_value
	%OtherValue.text = other_value
	%FreeValue.text = free_value


func _set_migration_status(text: String, kind: String) -> void:
	_migration_kind = kind
	var is_active := not text.is_empty()
	%MigrationStatusPanel.visible = is_active
	%MigrationStatus.text = text
	if is_active:
		StatusBanner.apply_surface_status(%MigrationStatusPanel, %MigrationStatus, kind, _ui_style)


func _set_cache_status(text: String, kind: String) -> void:
	_cache_kind = kind
	var is_active := not text.is_empty()
	%CacheStatusPanel.visible = is_active
	%CacheStatus.text = text
	if is_active:
		StatusBanner.apply_surface_status(%CacheStatusPanel, %CacheStatus, kind, _ui_style)


func _format_bytes(bytes: int) -> String:
	if bytes < 0:
		return "无法读取"
	if bytes < 1024:
		return "%s bytes" % bytes
	var amount := float(bytes)
	for unit in ["KiB", "MiB", "GiB", "TiB", "PiB"]:
		amount /= 1024.0
		if amount < 1024.0:
			return "%.2f %s" % [amount, unit]
	return "%s bytes" % bytes


func _ensure_policy_ui() -> void:
	if _is_policy_ui_ready:
		return
	var content := %CleanupCard.get_node("Content") as VBoxContainer
	_build_cache_stats_labels(content)
	_build_cleanup_mode_row(content)
	_build_preview_row(content)
	_is_policy_ui_ready = true


func _add_stats_label(parent: VBoxContainer, label_name: String, caption: String) -> void:
	var label := Label.new()
	label.name = label_name
	label.text = "%s：尚未统计" % caption
	label.set_meta(&"caption", caption)
	label.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	label.theme_type_variation = &"SettingsHelpText"
	parent.add_child(label)
	_cache_stats_labels[label_name] = label


func _load_capacity() -> void:
	if _controller == null:
		return
	_controller.load_capacity()
	_render_cache_stats()


func _selected_mode() -> Dictionary:
	return _cleanup_mode_by_id.get(
		%CleanupMode.get_selected_id(), CachePolicy.create_months_mode(1)
	)


func _preview_cleanup() -> void:
	var plan := _build_plan()
	%ReleasePreview.text = _preview_text(plan)


func _refresh_preview() -> void:
	if _is_policy_ui_ready:
		_preview_cleanup()


func _build_plan() -> Dictionary:
	var plan := _controller.plan_cleanup(_selected_mode())
	_render_cache_stats()
	return plan


func _preview_text(plan: Dictionary) -> String:
	var count := int(plan.get("count", 0))
	var skipped := int(plan.get("skipped_count", 0))
	if count <= 0:
		return "预计释放：0 bytes（没有符合条件的缓存；受保护项已保留 %d 项）" % skipped
	return (
		"预计释放：%s（%d 个文件）；角色语音缓存 %s，跳过 %d 项（保留或正在使用的文件）。"
		% [
			_format_bytes(int(plan.get("bytes", 0))),
			count,
			_format_bytes(int(plan.get("protected_bytes", 0))),
			skipped,
		]
	)


func _confirmation_text(plan: Dictionary) -> String:
	var count := int(plan.get("count", 0))
	return (
		"清理范围：%s\n预计释放：%s（%d 个文件）\n\n将保留：角色语音缓存 %s、保留或正在使用的文件、消息索引、尚未发送的消息、登录信息与设置。\n\n继续清理？"
		% [
			_mode_text(_selected_mode()),
			_format_bytes(int(plan.get("bytes", 0))),
			count,
			_format_bytes(int(plan.get("protected_bytes", 0))),
		]
	)


func _clear_result_text(outcome: Dictionary) -> String:
	var removed := int(outcome.get("removed_count", 0))
	if removed <= 0:
		return "没有可清理的缓存；角色语音缓存与保留或正在使用的文件已保留。"
	return (
		"已清理 %d 个文件，释放 %s；角色语音缓存与保留或正在使用的文件已保留。"
		% [
			removed,
			_format_bytes(int(outcome.get("freed_bytes", 0))),
		]
	)


func _mode_text(mode: Dictionary) -> String:
	if str(mode.get("kind", "")) == CachePolicy.MODE_MONTHS:
		return "最近 %d 个自然月" % int(mode.get("months", 1))
	if str(mode.get("kind", "")) == CachePolicy.MODE_ALL_MEDIA:
		return "全部媒体"
	return "全部缓存"


func _render_cache_stats() -> void:
	if not _is_policy_ui_ready:
		return
	var stats := _controller.get_cache_stats_snapshot() if _controller != null else {}
	if stats.is_empty() or not bool(stats.get("ok", false)):
		_render_cache_stats_unscanned()
		return
	var messages := int(stats.get("messages", -1))
	_cache_stats_labels["CacheStatsTotal"].text = (
		"缓存总量：%s"
		% [
			_format_bytes(int(stats.get("total_bytes", 0))),
		]
	)
	_cache_stats_labels["CacheStatsMessages"].text = "消息：%s" % ("尚未统计" if messages < 0 else "%d 条" % messages)
	_cache_stats_labels["CacheStatsDatabase"].text = (
		"数据库：%s（%d 个）"
		% [
			_format_bytes(int(stats.get("database_bytes", 0))),
			int(stats.get("database_count", 0)),
		]
	)
	_cache_stats_labels["CacheStatsImages"].text = "图片：%s" % _format_bytes(int(stats.get("images_bytes", 0)))
	_cache_stats_labels["CacheStatsUserAudio"].text = "用户语音：%s" % _format_bytes(int(stats.get("user_audio_bytes", 0)))
	_cache_stats_labels["CacheStatsAssistantTts"].text = (
		"角色语音缓存：%s" % _format_bytes(int(stats.get("assistant_tts_bytes", 0)))
	)
	_update_storage_bar()


func _render_cache_stats_unscanned() -> void:
	if not _is_policy_ui_ready:
		return
	for label: Label in _cache_stats_labels.values():
		label.text = "%s：尚未统计" % str(label.get_meta(&"caption"))
	_update_storage_bar()


func _update_cache_controls(is_blocked: bool = false) -> void:
	if not _is_policy_ui_ready:
		return
	var is_busy := is_blocked or _is_storage_busy()
	var can_cleanup := not is_busy and _controller.can_cleanup()
	%ClearCache.disabled = not can_cleanup
	%PreviewClear.disabled = not can_cleanup
	%CleanupMode.disabled = is_busy
	if _is_storage_extra_ready:
		_capacity_dropdown.disabled = is_busy
		_media_dir_btn.disabled = is_busy or not _controller.can_migrate_media_root()


func _bind_controller() -> void:
	if _controller == null:
		return
	if not _controller.usage_invalidated.is_connected(_on_usage_invalidated):
		_controller.usage_invalidated.connect(_on_usage_invalidated)
	if not _controller.migration_progress_changed.is_connected(_on_migration_progress_changed):
		_controller.migration_progress_changed.connect(_on_migration_progress_changed)


func _ensure_storage_extras() -> void:
	if _is_storage_extra_ready:
		return
	var column := get_node("Column") as VBoxContainer
	_build_storage_bar_section()
	_build_capacity_location_card(column)
	_is_storage_extra_ready = true
	_sync_storage_controls()


func _build_storage_bar_section() -> void:
	var content := %StorageCard.get_node("Content") as VBoxContainer
	var wrap := VBoxContainer.new()
	wrap.add_theme_constant_override("separation", 8)
	var top := HBoxContainer.new()
	top.add_theme_constant_override("separation", 8)
	_storage_summary = Label.new()
	_storage_summary.text = "--"
	_storage_summary.add_theme_font_size_override("font_size", 18)
	top.add_child(_storage_summary)
	_storage_limit_label = Label.new()
	_storage_limit_label.text = "/ 上限 %s" % _capacity_label(CachePolicy.DEFAULT_CAPACITY_MIB)
	_storage_limit_label.theme_type_variation = &"SettingsHelpText"
	top.add_child(_storage_limit_label)
	wrap.add_child(top)
	_storage_bar = CacheUsageBar.new()
	wrap.add_child(_storage_bar)
	var legend := HBoxContainer.new()
	legend.add_theme_constant_override("separation", 16)
	_storage_audio_label = Label.new()
	_storage_audio_label.text = "语音 --"
	_storage_audio_label.theme_type_variation = &"SettingsHelpText"
	legend.add_child(_storage_audio_label)
	_storage_image_label = Label.new()
	_storage_image_label.text = "聊天图片 --"
	_storage_image_label.theme_type_variation = &"SettingsHelpText"
	legend.add_child(_storage_image_label)
	var hint := Label.new()
	hint.text = "超出上限时会自动清理最早的文件"
	hint.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	hint.horizontal_alignment = HORIZONTAL_ALIGNMENT_RIGHT
	hint.theme_type_variation = &"SettingsHelpText"
	legend.add_child(hint)
	wrap.add_child(legend)
	content.add_child(wrap)
	content.move_child(wrap, 1)


func _build_capacity_location_card(col: VBoxContainer) -> void:
	var card: SettingsUiFactory.CardParts = SettingsUiFactory.make_card("容量与位置")
	col.add_child(card.card)
	col.move_child(card.card, %StorageCard.get_index() + 1)
	_capacity_dropdown = DROPDOWN_SCENE.instantiate() as UnifiedDropdown
	_capacity_dropdown.custom_minimum_size = Vector2(200, 40)
	var items: Array[Dictionary] = []
	for mib in CachePolicy.list_capacity_options():
		items.append({"id": str(mib), "label": _capacity_label(mib)})
	var capacity_error := _capacity_dropdown.set_items(items)
	if capacity_error != OK:
		_capacity_dropdown.disabled = true
		push_error("缓存容量选项无效：%s" % error_string(capacity_error))
	_capacity_dropdown.activated.connect(_on_capacity_selected)
	SettingsUiFactory.add_row(card.body, "媒体缓存上限", "超过上限后按最近使用时间自动清理非受保护媒体", [_capacity_dropdown])
	_media_dir_input = LineEdit.new()
	_media_dir_input.editable = false
	_media_dir_input.custom_minimum_size = Vector2(210, 32)
	_media_dir_input.theme_type_variation = &"SettingsLineEdit"
	_media_dir_input.placeholder_text = "默认数据目录"
	_media_dir_btn = Button.new()
	_media_dir_btn.text = "更改…"
	_media_dir_btn.custom_minimum_size = Vector2(72, 32)
	_media_dir_btn.theme_type_variation = &"SettingsButton"
	_media_dir_btn.pressed.connect(_on_media_dir_button_pressed)
	SettingsUiFactory.add_row(card.body, "媒体存储目录", "audio/ 和 images/ 可以移到其他磁盘", [_media_dir_input, _media_dir_btn])
	card.body.add_child(SettingsUiFactory.make_divider())
	card.body.add_child(SettingsUiFactory.make_security_note("账号记录和受保护的凭据始终保存在 %APPDATA%\\AgentLuo-Godot，不会随媒体目录一起迁移。"))


func _sync_storage_controls() -> void:
	if not _is_storage_extra_ready or _controller == null:
		_update_cache_controls()
		return
	_capacity_dropdown.set_selected_id(str(_controller.load_capacity()))
	var root_path := _controller.get_media_root()
	_media_dir_input.text = root_path if not root_path.is_empty() else "默认数据目录"
	_media_dir_input.tooltip_text = root_path
	_update_storage_bar()
	_update_cache_controls()


func _on_capacity_selected(value: String) -> void:
	if _is_storage_busy():
		_sync_storage_controls()
		return
	var mib := int(value)
	var error := _controller.save_capacity(mib)
	_sync_storage_controls()
	if error != OK:
		ErrorDialog.present(self, "缓存容量设置未保存，请重试。")


func _on_media_dir_selected(dir: String) -> void:
	if dir.strip_edges().is_empty() or _is_storage_busy():
		return
	_pending_media_dir = dir
	_migrate_dir_dialog.dialog_text = "将本账号的 audio/ 与 images/ 缓存迁移到：\n%s\n\n账号记录与受保护凭据仍保留在默认应用目录。" % dir
	_migrate_dir_dialog.popup_centered()


func _on_migrate_dir_dialog_confirmed() -> void:
	if _pending_media_dir.is_empty() or _is_storage_busy() or not _controller.can_migrate_media_root():
		return
	var target := _pending_media_dir
	_pending_media_dir = ""
	var result := _controller.migrate_media_root(target)
	_sync_storage_controls()
	if bool(result.get("ok", false)):
		_set_cache_status("媒体目录已迁移至：%s" % str(result.get("target_root", target)), StatusBanner.StatusKind.SUCCESS)
	else:
		var detail := str(result.get("code", ""))
		ErrorDialog.present(self, "媒体目录迁移失败（%s），原有缓存未受影响。" % (detail if not detail.is_empty() else "目录不可写"))


func _update_storage_bar() -> void:
	if not _is_storage_extra_ready:
		return
	var limit_mib := _controller.get_capacity_mib() if _controller != null else CachePolicy.DEFAULT_CAPACITY_MIB
	_storage_limit_label.text = "/ 上限 %s" % _capacity_label(limit_mib)
	var limit_bytes := CachePolicy.compute_capacity_bytes(limit_mib)
	var stats := _controller.get_cache_stats_snapshot() if _controller != null else {}
	if stats.is_empty() or not bool(stats.get("ok", false)):
		_storage_summary.text = "尚未扫描"
		_storage_audio_label.text = "语音 --"
		_storage_image_label.text = "聊天图片 --"
		_storage_bar.set_usage(0, 0, limit_bytes)
		return
	var audio_bytes := int(stats.get("audio_bytes", 0))
	var image_bytes := int(stats.get("images_bytes", 0))
	_storage_summary.text = _format_bytes(int(stats.get("media_bytes", 0)))
	_storage_audio_label.text = "语音 %s" % _format_bytes(audio_bytes)
	_storage_image_label.text = "聊天图片 %s" % _format_bytes(image_bytes)
	_storage_bar.set_usage(audio_bytes, image_bytes, limit_bytes)


func _configure_controller() -> void:
	if _controller == null:
		return
	if _has_configuration:
		_controller.configure(
			_clear_cache, _account_store, _cache_directory, _migration, _app_data_directory, _settings_store, _scope
		)
	elif _migration != null:
		_controller.set_migration(_migration)


func _refresh_controller_view() -> void:
	%ClearDialog.hide()
	%MigrationDialog.hide()
	%PythonPicker.hide()
	_migrate_dir_dialog.hide()
	_media_dir_picker.hide()
	_load_capacity()
	_sync_storage_controls()
	_apply_migration()
	_load_saved_usage()
	_update_cache_controls()
	if is_visible_in_tree():
		_reset_import_view()


func _cancel_pending_operations() -> void:
	_configuration_generation += 1
	if _controller != null and _active_scan_generation >= 0:
		_controller.cancel_scan(_active_scan_generation)
	_active_scan_generation = -1
	if _cleanup_controller != null:
		_cleanup_controller.cancel_cleanup()
		_cleanup_controller = null
	_pending_media_dir = ""


func _unbind_controller() -> void:
	if _controller == null:
		return
	if _controller.usage_invalidated.is_connected(_on_usage_invalidated):
		_controller.usage_invalidated.disconnect(_on_usage_invalidated)
	if _controller.migration_progress_changed.is_connected(_on_migration_progress_changed):
		_controller.migration_progress_changed.disconnect(_on_migration_progress_changed)


func _bind_preferences() -> void:
	if _prefs != null and not _prefs.values_changed.is_connected(_on_preferences_changed):
		_prefs.values_changed.connect(_on_preferences_changed)


func _on_preferences_changed(keys: Array[String]) -> void:
	if ClientPreferences.KEY_CACHE_LIMIT_MIB in keys or ClientPreferences.KEY_MEDIA_ROOT in keys:
		_sync_storage_controls()


func _on_visibility_changed() -> void:
	if is_visible_in_tree():
		_reset_import_view()


func _on_usage_invalidated() -> void:
	_render_unscanned()


func _has_migration() -> bool:
	return _controller != null and _controller.has_migration()


func _is_storage_busy() -> bool:
	return (
		_controller == null
		or _controller.is_migration_busy()
		or bool(_controller.get_usage_state().get("is_clearing", false))
	)


func _show_cleanup_failure(outcome: Dictionary) -> void:
	var code := str(outcome.get("code", ""))
	match code:
		CacheSettingsController.CODE_MIGRATION_BUSY:
			_set_cache_status("正在导入媒体，本次未清理；请等导入完成后重试。", StatusBanner.StatusKind.WARNING)
		CacheSettingsController.CODE_HISTORY_CLEAR_FAILED:
			_set_cache_status("部分媒体可能已清理，但历史缓存清理失败，请重试。", StatusBanner.StatusKind.ERROR)
		CODE_CLEANUP_PARTIAL:
			_set_cache_status(
				(
					"有 %d 个文件未能清理，已跳过；已清理 %d 个文件，释放 %s。"
					% [
						int(outcome.get("skipped_count", 0)),
						int(outcome.get("removed_count", 0)),
						_format_bytes(int(outcome.get("freed_bytes", 0))),
					]
				),
				StatusBanner.StatusKind.WARNING
			)
		_:
			_set_cache_status("缓存清理失败（%s），请重试。" % code, StatusBanner.StatusKind.ERROR)


func _is_unavailable_code(code: String) -> bool:
	return code in MigrationPort.UNAVAILABLE_CODES


func _build_cache_stats_labels(content: VBoxContainer) -> void:
	var stats := VBoxContainer.new()
	stats.name = "CacheStats"
	stats.add_theme_constant_override("separation", 4)
	content.add_child(stats)
	_add_stats_label(stats, "CacheStatsTotal", "缓存总量")
	_add_stats_label(stats, "CacheStatsMessages", "消息")
	_add_stats_label(stats, "CacheStatsDatabase", "数据库")
	_add_stats_label(stats, "CacheStatsImages", "图片")
	_add_stats_label(stats, "CacheStatsUserAudio", "用户语音")
	_add_stats_label(stats, "CacheStatsAssistantTts", "角色语音缓存")
	content.move_child(stats, 1)


func _build_cleanup_mode_row(content: VBoxContainer) -> void:
	var row := HBoxContainer.new()
	row.name = "CleanupModeRow"
	row.add_theme_constant_override("separation", 12)
	content.add_child(row)
	var label := Label.new()
	label.text = "清理范围"
	row.add_child(label)
	var mode := DROPDOWN_SCENE.instantiate() as UnifiedDropdown
	mode.name = "CleanupMode"
	mode.custom_minimum_size = Vector2(200, 40)
	mode.tooltip_text = "自然月按日历月计算；全部缓存不会删除角色语音缓存。"
	var items: Array[Dictionary] = []
	_cleanup_mode_by_id.clear()
	for months in CachePolicy.MONTH_OPTIONS:
		var id := "months_%d" % months
		_cleanup_mode_by_id[id] = CachePolicy.create_months_mode(months)
		items.append({"id": id, "label": "最近 %d 个自然月" % months})
	_cleanup_mode_by_id["all_media"] = CachePolicy.create_all_media_mode()
	items.append({"id": "all_media", "label": "全部媒体"})
	_cleanup_mode_by_id["all_cache"] = CachePolicy.create_all_cache_mode()
	items.append({"id": "all_cache", "label": "全部缓存"})
	var error := mode.set_items(items)
	if error != OK:
		mode.disabled = true
		push_error("清理范围选项无效：%s" % error_string(error))
	mode.activated.connect(func(_id: String) -> void: _refresh_preview())
	row.add_child(mode)
	mode.owner = self
	mode.unique_name_in_owner = true
	content.move_child(row, 2)


func _build_preview_row(content: VBoxContainer) -> void:
	var row := HBoxContainer.new()
	row.name = "PreviewRow"
	row.add_theme_constant_override("separation", 8)
	content.add_child(row)
	var release := Label.new()
	release.name = "ReleasePreview"
	release.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	release.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	release.theme_type_variation = &"SettingsHelpText"
	release.text = "预计释放：--（先预览再确认）"
	row.add_child(release)
	release.owner = self
	release.unique_name_in_owner = true
	var preview := Button.new()
	preview.name = "PreviewClear"
	preview.custom_minimum_size = Vector2(112, 40)
	preview.theme_type_variation = &"SettingsButton"
	preview.text = "预览释放量"
	preview.pressed.connect(_preview_cleanup)
	row.add_child(preview)
	preview.owner = self
	preview.unique_name_in_owner = true
	%ClearCache.reparent(row)
	content.move_child(row, 3)


func _capacity_label(mib: int) -> String:
	if mib >= MIB_PER_GIB and mib % MIB_PER_GIB == 0:
		return "%d GiB" % int(float(mib) / MIB_PER_GIB)
	return "%d MiB" % mib


func _on_media_dir_button_pressed() -> void:
	if not _is_storage_busy() and _controller.can_migrate_media_root():
		_media_dir_picker.popup_centered_ratio(MEDIA_DIRECTORY_PICKER_RATIO)
