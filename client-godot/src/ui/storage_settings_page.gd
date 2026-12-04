extends MarginContainer
## 存储与缓存设置：显示媒体缓存占用、管理缓存策略与目录，并导入 Python 客户端媒体。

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
const CacheUsageBar = preload("res://src/ui/cache_usage_bar.gd")
const DecisionDialog = preload("res://src/ui/decision_dialog.gd")
const ErrorDialog = preload("res://src/ui/error_dialog.gd")
const ACTION_START := "start"
const ACTION_DETECT := "detect"
const ACTION_IMPORT := "import"
const PYTHON_PICKER_RATIO := 0.7
const MEDIA_DIRECTORY_PICKER_RATIO := 0.65
const MIB_PER_GIB := 1024
const CODE_CLEANUP_PARTIAL := "PARTIAL"

var _controller: CacheSettingsController
var _ui_style: UiStyleController
var _log: ModuleLogger
var _prefs: ClientPreferences
var _migration_kind := StatusBanner.StatusKind.MUTED
var _cache_kind := StatusBanner.StatusKind.MUTED
var _recovery_kind := StatusBanner.StatusKind.MUTED
var _has_scan_succeeded := false
var _has_importable_media := false
var _has_imported_all := false
var _button_action := ACTION_START
var _is_ui_ready := false
var _has_pending_palette := false
var _pending_palette: Dictionary = {}
var _pending_dark := false
var _has_configuration := false
var _configuration_generation := 0
var _cleanup_controller: CacheSettingsController
var _clear_cache: Callable
var _account_store: AccountStore
var _cache_directory := ""
var _migration: MigrationPort
var _app_data_directory := ""
var _settings_store: SettingsStore
var _scope := ""
var _cache_stats_labels: Dictionary[String, Label] = {}
var _cleanup_mode_by_id: Dictionary[String, Dictionary] = {}
var _pending_media_dir := ""
var _recovery_plan: Dictionary = {}

@onready var _storage_bar: CacheUsageBar = %UsageBar
@onready var _storage_summary: Label = %StorageSummary
@onready var _storage_limit_label: Label = %StorageLimit
@onready var _storage_audio_label: Label = %AudioUsage
@onready var _storage_image_label: Label = %ImageUsage
@onready var _capacity_dropdown: UnifiedDropdown = %CapacityDropdown
@onready var _media_dir_input: LineEdit = %MediaDirectoryInput
@onready var _media_dir_btn: Button = %ChooseMediaDirectoryButton
@onready var _media_dir_picker: FileDialog = %MediaDirectoryPicker
@onready var _migrate_dir_dialog: DecisionDialog = %MediaDirectoryDialog
@onready var _recovery_dialog: DecisionDialog = %RecoveryCleanupDialog
@onready var _recovery_preview: AcceptDialog = %RecoveryPreviewDialog
@onready var _recovery_groups: ItemList = %RecoveryGroupList
@onready var _recovery_text: TextEdit = %RecoveryText


func _ready() -> void:
	_bind_cache_stats_labels()
	_populate_capacity_options()
	_populate_cleanup_modes()
	_is_ui_ready = true
	_bind_controller()
	_bind_preferences()
	UiMotion.bind_interactive_cursors(self)
	_connect_signals()
	_refresh_controller_view()
	_apply_initial_theme()


func _connect_signals() -> void:
	%ClearCache.pressed.connect(_request_clear)
	%PreviewClear.pressed.connect(_preview_cleanup)
	%CleanupMode.activated.connect(_on_cleanup_mode_activated)
	_capacity_dropdown.activated.connect(_on_capacity_selected)
	_media_dir_btn.pressed.connect(_on_media_dir_button_pressed)
	%MigrateMedia.pressed.connect(_request_migrate)
	%BrowsePython.pressed.connect(_request_pick)
	%PythonPicker.file_selected.connect(_on_python_selected)
	%PythonPicker.canceled.connect(%PythonPicker.hide)
	%ClearDialog.confirmed.connect(_on_clear_dialog_confirmed_async)
	%MigrationDialog.confirmed.connect(_on_migration_dialog_confirmed)
	_media_dir_picker.dir_selected.connect(_on_media_dir_selected)
	_media_dir_picker.canceled.connect(_media_dir_picker.hide)
	_migrate_dir_dialog.confirmed.connect(_on_migrate_dir_dialog_confirmed)
	%OpenRecoveryLocation.pressed.connect(_open_recovery_location)
	%ExtractRecovery.pressed.connect(_show_recovery_preview)
	%ClearRecovery.pressed.connect(_request_recovery_cleanup)
	_recovery_dialog.confirmed.connect(_confirm_recovery_cleanup)
	_recovery_groups.item_selected.connect(_select_recovery_group)
	_recovery_preview.visibility_changed.connect(_on_recovery_preview_visibility_changed)
	visibility_changed.connect(_on_visibility_changed)


func _apply_initial_theme() -> void:
	if _has_pending_palette:
		apply_theme_palette(_pending_palette, _pending_dark)
	elif _ui_style != null:
		apply_theme_palette(_ui_style.get_accent_palette(), _ui_style.is_dark())
	_on_style_changed()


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
	if _is_ui_ready:
		_refresh_controller_view()


func set_media_migration(migration: MigrationPort) -> void:
	_migration = migration
	if _controller != null:
		_controller.set_migration(migration)
	if _is_ui_ready:
		_apply_migration()
		if is_visible_in_tree():
			_reset_import_view()


func set_ui_style(ui_style: UiStyleController) -> void:
	if _ui_style != null and _ui_style.style_changed.is_connected(_on_style_changed):
		_ui_style.style_changed.disconnect(_on_style_changed)
	_ui_style = ui_style
	if _ui_style != null:
		_ui_style.style_changed.connect(_on_style_changed)
	if _is_ui_ready:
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
	if _is_ui_ready:
		_bind_controller()
		_refresh_controller_view()


func setup_storage_controls(preferences: ClientPreferences) -> void:
	if _prefs != null and _prefs.values_changed.is_connected(_on_preferences_changed):
		_prefs.values_changed.disconnect(_on_preferences_changed)
	_prefs = preferences
	if _is_ui_ready:
		_bind_preferences()
		_sync_storage_controls()


func apply_theme_palette(palette: Dictionary, is_dark: bool) -> void:
	_pending_palette = palette.duplicate(true)
	_pending_dark = is_dark
	_has_pending_palette = true
	if not _is_ui_ready:
		return
	var accent: Color = palette.get("accent", Color("66ccff"))
	SettingsUiFactory.apply_dark_surfaces(self, is_dark, palette)
	_storage_bar.apply_palette(accent, is_dark)


func _on_style_changed() -> void:
	if not _is_ui_ready:
		return
	StatusBanner.apply_surface_status(%MigrationStatusPanel, %MigrationStatus, _migration_kind, _ui_style)
	if %CacheStatusPanel.visible:
		StatusBanner.apply_surface_status(%CacheStatusPanel, %CacheStatus, _cache_kind, _ui_style)
	if %RecoveryStatusPanel.visible:
		StatusBanner.apply_surface_status(%RecoveryStatusPanel, %RecoveryStatus, _recovery_kind, _ui_style)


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


## 暂时不启用：恢复备份卡片已隐藏（RecoveryCard.visible = false）。
## 以下逻辑与 CacheSettingsController 的恢复备份接口保留，恢复功能时删除本注释并显示卡片。
func _set_recovery_status(text: String, kind: String) -> void:
	_recovery_kind = kind
	%RecoveryStatusPanel.visible = not text.is_empty()
	%RecoveryStatus.text = text
	if not text.is_empty():
		StatusBanner.apply_surface_status(%RecoveryStatusPanel, %RecoveryStatus, kind, _ui_style)


func _render_recovery_stats(refresh: bool = false) -> void:
	if _controller == null or _controller.get_history_directory().is_empty():
		%RecoverySummary.text = "登录后可查看本账号的恢复备份。"
		return
	if not refresh and _controller.get_cache_stats_snapshot().is_empty():
		%RecoverySummary.text = "恢复备份：尚未统计"
		return
	var recovery := _controller.get_recovery_stats_snapshot(refresh)
	%RecoverySummary.text = "%d 份，%s。清理时保留最近 %d 份。" % [
		recovery.get("count", 0), _format_bytes(int(recovery.get("bytes", 0))), CachePolicy.RECOVERY_KEEP,
	]


func _open_recovery_location() -> void:
	if _is_recovery_busy():
		return
	var directory := _controller.get_history_directory()
	if CachePolicy.open_safe_history_directory(directory) == null:
		_set_recovery_status("当前账号的备份目录不可用。", StatusBanner.StatusKind.WARNING)
		return
	var error := OS.shell_open(ProjectSettings.globalize_path(directory))
	if error != OK:
		_set_recovery_status("无法打开备份位置（%s）。" % error_string(error), StatusBanner.StatusKind.ERROR)


func _show_recovery_preview() -> void:
	if _is_recovery_busy():
		return
	_recovery_groups.clear()
	var snapshot := _controller.get_recovery_stats_snapshot(true)
	for group: Dictionary in snapshot.get("groups", []):
		var id: String = group.get("backup_id", "")
		var bytes := _format_bytes(int(group.get("bytes", 0)))
		var suffix := "" if group.get("readable", false) else " · 不可提取"
		var index := _recovery_groups.add_item("%s · %s%s" % [id, bytes, suffix])
		_recovery_groups.set_item_metadata(index, id)
	_recovery_text.text = "暂无恢复备份。" if _recovery_groups.item_count == 0 else ""
	_recovery_preview.popup_centered()


func _select_recovery_group(index: int) -> void:
	if _is_recovery_busy():
		_recovery_text.text = "存储正在使用，请稍后选择备份。"
		return
	var result := _controller.extract_unsent(str(_recovery_groups.get_item_metadata(index)))
	if not result.get("ok", false):
		_recovery_text.text = "%s（%s）" % [result.get("error", "不可提取。"), result.get("code", "")]
		return
	var messages: Array[String] = []
	for entry: Dictionary in result.get("entries", []):
		messages.append(str(entry.get("content", "")))
	_recovery_text.text = "没有未发送内容。" if messages.is_empty() else "\n\n".join(messages)


func _on_recovery_preview_visibility_changed() -> void:
	if not _recovery_preview.visible:
		_recovery_text.clear()


func _request_recovery_cleanup() -> void:
	if _is_recovery_busy():
		return
	_recovery_plan = _controller.plan_recovery_cleanup()
	if not _recovery_plan.get("ok", false):
		_set_recovery_status("当前账号的备份目录不可用。", StatusBanner.StatusKind.WARNING)
		return
	if int(_recovery_plan.get("count", 0)) == 0:
		_set_recovery_status("没有可清理的旧备份。", StatusBanner.StatusKind.INFO)
		return
	_recovery_dialog.dialog_text = "将 %d 份旧备份（%s）移至系统回收站。\n保留最新的 %d 份（%s）。" % [
		_recovery_plan.get("count", 0), _format_bytes(int(_recovery_plan.get("bytes", 0))),
		_recovery_plan.get("kept_count", 0), _format_bytes(int(_recovery_plan.get("kept_bytes", 0))),
	]
	_recovery_dialog.popup_centered()


func _confirm_recovery_cleanup() -> void:
	var plan := _recovery_plan
	_recovery_plan = {}
	var outcome := _controller.execute_recovery_cleanup(plan)
	_render_cache_stats()
	_update_cache_controls()
	var count: int = outcome.get("removed_count", 0)
	var bytes := _format_bytes(int(outcome.get("freed_bytes", 0)))
	var summary := "已将 %d 份备份移出缓存目录（%s）。" % [count, bytes]
	if outcome.get("ok", false):
		_set_recovery_status(summary, StatusBanner.StatusKind.SUCCESS)
		return
	var skipped: Array[String] = []
	for group: Dictionary in outcome.get("skipped", []):
		skipped.append("%s（%s）" % [group.get("backup_id", ""), group.get("reason", "")])
	if skipped.is_empty():
		summary = "无法清理恢复备份（%s）。" % outcome.get("code", "")
	else:
		summary += "\n再次选择清理旧备份可重试：%s" % "、".join(skipped)
	_set_recovery_status(summary, StatusBanner.StatusKind.WARNING)


func _is_recovery_busy() -> bool:
	return _is_storage_busy()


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
	if _is_ui_ready:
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


func _refresh_cache_usage() -> void:
	if _controller == null:
		return
	_controller.refresh_stats()
	_render_cache_stats()


func _render_cache_stats() -> void:
	if not _is_ui_ready:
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
	_render_recovery_stats()
	_update_storage_bar()


func _render_cache_stats_unscanned() -> void:
	if not _is_ui_ready:
		return
	for label: Label in _cache_stats_labels.values():
		label.text = "%s：尚未统计" % str(label.get_meta(&"caption"))
	_render_recovery_stats()
	_update_storage_bar()


func _update_cache_controls(is_blocked: bool = false) -> void:
	if not _is_ui_ready:
		return
	var is_busy := is_blocked or _is_storage_busy()
	var can_cleanup := not is_busy and _controller.can_cleanup()
	%ClearCache.disabled = not can_cleanup
	%PreviewClear.disabled = not can_cleanup
	%CleanupMode.disabled = is_busy
	_capacity_dropdown.disabled = is_busy
	_media_dir_btn.disabled = is_busy or not _controller.can_migrate_media_root()
	var recovery_disabled := is_blocked or _is_recovery_busy() or _controller.get_history_directory().is_empty()
	%OpenRecoveryLocation.disabled = recovery_disabled
	%ExtractRecovery.disabled = recovery_disabled
	%ClearRecovery.disabled = recovery_disabled


func _bind_controller() -> void:
	if _controller == null:
		return
	if not _controller.usage_invalidated.is_connected(_on_usage_invalidated):
		_controller.usage_invalidated.connect(_on_usage_invalidated)
	if not _controller.migration_progress_changed.is_connected(_on_migration_progress_changed):
		_controller.migration_progress_changed.connect(_on_migration_progress_changed)


func _sync_storage_controls() -> void:
	if not _is_ui_ready or _controller == null:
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
	if not _is_ui_ready:
		return
	var limit_mib := _controller.get_capacity_mib() if _controller != null else CachePolicy.DEFAULT_CAPACITY_MIB
	_storage_limit_label.text = "/ 上限 %s" % _capacity_label(limit_mib)
	var limit_bytes := CachePolicy.compute_capacity_bytes(limit_mib)
	var stats := _controller.get_cache_stats_snapshot() if _controller != null else {}
	if stats.is_empty() or not bool(stats.get("ok", false)):
		_storage_summary.text = "暂无数据"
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
	_recovery_dialog.hide()
	_recovery_preview.hide()
	_recovery_groups.clear()
	_set_recovery_status("", StatusBanner.StatusKind.MUTED)
	_load_capacity()
	_sync_storage_controls()
	_apply_migration()
	_refresh_cache_usage()
	_update_cache_controls()
	if is_visible_in_tree():
		_reset_import_view()


func _cancel_pending_operations() -> void:
	_configuration_generation += 1
	if _cleanup_controller != null:
		_cleanup_controller.cancel_cleanup()
		_cleanup_controller = null
	_pending_media_dir = ""
	_recovery_plan = {}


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
		_refresh_cache_usage()
	else:
		_recovery_preview.hide()


func _on_usage_invalidated() -> void:
	_refresh_cache_usage()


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


func _bind_cache_stats_labels() -> void:
	_cache_stats_labels = {
		"CacheStatsTotal": %CacheStatsTotal,
		"CacheStatsMessages": %CacheStatsMessages,
		"CacheStatsDatabase": %CacheStatsDatabase,
		"CacheStatsImages": %CacheStatsImages,
		"CacheStatsUserAudio": %CacheStatsUserAudio,
		"CacheStatsAssistantTts": %CacheStatsAssistantTts,
	}


func _populate_capacity_options() -> void:
	var items: Array[Dictionary] = []
	for mib in CachePolicy.list_capacity_options():
		items.append({"id": str(mib), "label": _capacity_label(mib)})
	var capacity_error := _capacity_dropdown.set_items(items)
	if capacity_error != OK:
		_capacity_dropdown.disabled = true
		push_error("缓存容量选项无效：%s" % error_string(capacity_error))


func _populate_cleanup_modes() -> void:
	var mode: UnifiedDropdown = %CleanupMode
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


func _on_cleanup_mode_activated(_id: String) -> void:
	_refresh_preview()


func _capacity_label(mib: int) -> String:
	if mib >= MIB_PER_GIB and mib % MIB_PER_GIB == 0:
		return "%d GiB" % int(float(mib) / MIB_PER_GIB)
	return "%d MiB" % mib


func _on_media_dir_button_pressed() -> void:
	if not _is_storage_busy() and _controller.can_migrate_media_root():
		_media_dir_picker.popup_centered_ratio(MEDIA_DIRECTORY_PICKER_RATIO)
