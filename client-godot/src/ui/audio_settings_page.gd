extends MarginContainer

const StorageService = preload("res://src/storage/storage_service.gd")
const MigrationPort = preload("res://src/storage/python_media_migration_port.gd")
const CachePolicy = preload("res://src/storage/cache_pruner.gd")
const StatusBanner = preload("res://src/ui/status_banner.gd")
const UiMotion = preload("res://src/ui/ui_motion.gd")
const Builder = preload("res://src/ui/setting_row_builder.gd")
const SegmentedControl = preload("res://src/ui/segmented_control.gd")
const StorageBar = preload("res://src/ui/storage_bar.gd")
const ErrorDialog = preload("res://src/ui/error_dialog.gd")
const DECISION_SCENE = preload("res://scenes/ui/components/decision_dialog.tscn")
const BUTTON_START := "开始扫描"
const BUTTON_RESCAN := "重新扫描"
const BUTTON_SCANNING := "正在扫描…"
const LABEL_UNSCANNED := "尚未扫描"
const LABEL_SCANNING := "扫描中…"
const LABEL_AVAILABLE := "客户端占磁盘"
const LABEL_UNAVAILABLE := "容量数据暂不可用"
const ACTION_START := "start"
const ACTION_DETECT := "detect"
const ACTION_IMPORT := "import"

const CacheSettingsController = preload("res://src/session/cache_settings_controller.gd")
var _controller := CacheSettingsController.new()

var _ui_style: RefCounted
var _migration_kind := "muted"
var _cache_kind := "muted"

var _clear_cache: Callable:
	get: return _controller._clear_cache
	set(value): _controller._clear_cache = value
var _clearing: bool:
	get: return _controller._clearing
	set(value): _controller._clearing = value
var _directory: String:
	get: return _controller._directory
	set(value): _controller._directory = value
var _pending_days := 0
var _migration: MigrationPort:
	get: return _controller._migration
var _last_imported: int:
	get: return _controller._last_imported
	set(value): _controller._last_imported = value
var _scanning: bool:
	get: return _controller._scanning
	set(value): _controller._scanning = value
var _last_scan_at: int:
	get: return _controller._last_scan_at
	set(value): _controller._last_scan_at = value
var _has_snapshot: bool:
	get: return _controller._has_snapshot
	set(value): _controller._has_snapshot = value
var _scan_ok := false
var _importable := false
var _already_imported := false
var _pending_audio := 0
var _pending_images := 0
var _button_action := ACTION_START
var _capacity_mib: int:
	get: return _controller._capacity_mib
	set(value): _controller._capacity_mib = value
var _pending_plan: Dictionary:
	get: return _controller._pending_plan
	set(value): _controller._pending_plan = value
var _cache_stats: Dictionary:
	get: return _controller._cache_stats
	set(value): _controller._cache_stats = value
var _policy_ui_ready := false
var _storage_extra_ready := false
var _prefs: RefCounted
var _apply_cache_limit: Callable
var _apply_media_root: Callable
var _storage_bar: StorageBar
var _storage_summary: Label
var _storage_limit_lbl: Label
var _storage_audio_lbl: Label
var _storage_image_lbl: Label
var _capacity_seg: SegmentedControl
var _media_dir_input: LineEdit
var _media_dir_btn: Button
var _media_dir_picker: FileDialog
var _migrate_dir_dialog: Window
var _pending_media_dir := ""
var _log: RefCounted:
	get: return _controller._log
	set(value): _controller._log = value


func set_logger(logger: RefCounted) -> void:
	_log = logger.for_module("settings")


func setup(
	clear_cache: Callable,
	storage_service: StorageService = null,
	cache_directory: String = "",
	migration: MigrationPort = null,
	app_data_directory: String = "",
	settings_store: Resource = null,
	scope: String = ""
) -> void:
	_controller.configure(clear_cache, storage_service, cache_directory, migration, app_data_directory, settings_store, scope)
	if is_node_ready():
		_ensure_policy_ui()
		_load_capacity()
		_update_cache_controls()
		_apply_migration()
		# 设置窗预暖时父 Window 仍隐藏；显示后再恢复未检测状态。
		if is_visible_in_tree():
			_reset_import_view()
		_load_saved_usage()


## 设置窗可能在页面就绪后才拿到导入服务，所以允许二次注入。
func set_media_migration(migration: MigrationPort) -> void:
	_controller.set_migration(migration)
	if is_node_ready():
		_apply_migration()
		if is_visible_in_tree():
			_reset_import_view()


func set_ui_style(ui_style: RefCounted) -> void:
	if _ui_style != null and _ui_style.style_changed.is_connected(_reapply_banner_styles):
		_ui_style.style_changed.disconnect(_reapply_banner_styles)
	_ui_style = ui_style
	if _ui_style != null:
		_ui_style.style_changed.connect(_reapply_banner_styles)
	if is_node_ready():
		_reapply_banner_styles()


func _reapply_banner_styles() -> void:
	StatusBanner.apply_surface_status(%MigrationStatusPanel, %MigrationStatus, _migration_kind, _ui_style)
	if %CacheStatusPanel.visible:
		StatusBanner.apply_surface_status(%CacheStatusPanel, %CacheStatus, _cache_kind, _ui_style)


func _ready() -> void:
	_bind_controller()
	UiMotion.bind_interactive_cursors(self)
	%OlderThanDays.custom_minimum_size.y = maxf(%OlderThanDays.custom_minimum_size.y, 40.0)
	%OlderThanDays.get_line_edit().theme_type_variation = &"SettingsLineEdit"
	_ensure_policy_ui()
	_ensure_storage_extras()
	_update_cache_controls()
	%ClearCache.pressed.connect(_request_clear)
	%MigrateMedia.pressed.connect(_request_migrate)
	%BrowsePython.pressed.connect(_request_pick)
	%PythonPicker.file_selected.connect(_on_python_selected)
	%PythonPicker.canceled.connect(func(): %PythonPicker.hide())
	%ClearDialog.confirmed.connect(_clear)
	%MigrationDialog.confirmed.connect(_migrate)
	%RefreshUsage.pressed.connect(_scan_usage)
	visibility_changed.connect(func():
		if is_visible_in_tree():
			_reset_import_view())
	_load_capacity()
	_apply_migration()
	_load_saved_usage()
	if is_visible_in_tree():
		_reset_import_view()


## 未接线时导入按钮保持禁用：没有服务就不能让用户以为已经点过了。
func _apply_migration() -> void:
	%MigrateMedia.disabled = _migration == null
	%BrowsePython.disabled = _migration == null
	if _migration == null:
		%PythonPath.text = ""
		%PythonPath.tooltip_text = ""
		_button_action = ACTION_START
		_set_migration_status("导入暂不可用。", "muted")
		_update_import_button(false)
		return
	var state: Dictionary = _migration.get_state()
	# 预暖时同步一次已有进度，不能把历史导入量当成刚刚发生的缓存变化。
	_last_imported = int(state.get("imported", 0))
	_on_migration_progress(state)


## 显式检测才扫描：打开页面不自动读盘。
func _refresh_scan() -> void:
	if _migration == null:
		_set_migration_status("导入暂不可用。", "muted")
		return
	var result := _controller.scan_migration()
	_show_target()
	_apply_scan(result)


func _reset_import_view() -> void:
	_scan_ok = false
	_importable = false
	_already_imported = false
	_pending_audio = 0
	_pending_images = 0
	_show_target()
	if _migration == null:
		_button_action = ACTION_START
		_set_migration_status("导入暂不可用。", "muted")
	else:
		_button_action = ACTION_DETECT if not %PythonPath.text.strip_edges().is_empty() else ACTION_START
		_set_migration_status("", "muted")
	_update_import_button(false)


func _show_target() -> void:
	var path := _migration.get_target_path() if _migration != null else ""
	%PythonPath.text = path
	%PythonPath.tooltip_text = path


func _apply_scan(result: Dictionary) -> void:
	_scan_ok = bool(result.get("ok", false))
	var audio := int(result.get("audio_count", 0))
	var images := int(result.get("image_count", 0))
	_pending_audio = int(result.get("pending_audio_count", 0))
	_pending_images = int(result.get("pending_image_count", 0))
	_already_imported = _scan_ok and bool(result.get("already_imported", false))
	_importable = _scan_ok and _pending_audio + _pending_images > 0
	if not _scan_ok:
		_button_action = ACTION_DETECT if not %PythonPath.text.strip_edges().is_empty() else ACTION_START
		_update_import_button(false)
		_show_scan_failure(result)
		return
	_button_action = ACTION_IMPORT if _importable or _already_imported else ACTION_DETECT
	_update_import_button(false)
	_set_migration_status(_scan_summary(result, audio, images), _scan_kind())


func _show_scan_failure(result: Dictionary) -> void:
	var code := str(result.get("code", "TARGET_MISSING"))
	var kind := "muted" if code == "TARGET_MISSING" and %PythonPath.text.is_empty() else ("warning" if code == "TARGET_MISSING" else "error")
	_set_migration_status(_scan_failure(code), kind)


func _scan_kind() -> String:
	if _already_imported:
		return "success"
	var mismatch := _migration != null and bool(_migration.get_state().get("mismatch", false))
	return "warning" if mismatch or not _importable else "success"


func _scan_summary(result: Dictionary, audio: int, images: int) -> String:
	if bool(result.get("already_imported", false)):
		return "已导入：语音 %d 条，图片 %d 张。" % [audio, images]
	var pending_audio := int(result.get("pending_audio_count", 0))
	var pending_images := int(result.get("pending_image_count", 0))
	var text := "没有可导入的媒体。"
	if pending_audio + pending_images > 0:
		text = ("新增：语音 %d 条，图片 %d 张。" if bool(result.get("has_previous_import", false))
			else "可导入：语音 %d 条，图片 %d 张。") % [pending_audio, pending_images]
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
	if _migration != null and bool(_migration.get_state().get("mismatch", false)):
		text += " 客户端账号与当前登录不同，导入前会确认。"
	return text


func _scan_failure(code: String) -> String:
	match code:
		"TARGET_INVALID":
			return "不是可识别的客户端程序，请重新选择。"
		"TARGET_MISSING":
			return "目标目录不存在，请重新选择程序。" if not %PythonPath.text.is_empty() else "尚未选择客户端程序。"
		_:
			return "导入暂不可用，请重新选择程序。"


func _update_import_button(busy: bool) -> void:
	var enabled := _migration != null and not busy
	if _button_action == ACTION_IMPORT:
		enabled = enabled and _importable and not _already_imported
	%MigrateMedia.disabled = not enabled
	%MigrateMedia.text = _action_text()
	%BrowsePython.disabled = _migration == null or busy
	_update_cache_controls(busy)


func _action_text() -> String:
	match _button_action:
		ACTION_IMPORT:
			return "导入媒体…"
		ACTION_DETECT:
			return "重新检测"
		_:
			return "开始检测"


func _request_pick() -> void:
	if _migration == null:
		return
	%PythonPicker.popup_centered_ratio(0.7)


func _on_python_selected(path: String) -> void:
	if _migration == null:
		return
	var result := _controller.select_migration_target(path)
	_show_target()
	_apply_scan(result)


func _request_clear() -> void:
	if _migration != null and _migration.is_busy():
		_set_cache_status("正在导入媒体，请等导入完成后再清理。", "warning")
		return
	_pending_days = 0
	var plan := _build_plan()
	_pending_plan = plan
	%ClearDialog.dialog_text = _confirmation_text(plan)
	%ClearDialog.popup_centered()


func _clear() -> void:
	if _clearing:
		return
	_clearing = true
	%ClearCache.disabled = true
	if is_instance_valid(%PreviewClear):
		%PreviewClear.disabled = true
	_set_cache_status("正在清理…", "info")
	await get_tree().process_frame
	var outcome := _controller.execute_cleanup(_selected_mode())
	_clearing = false
	_update_cache_controls()
	if bool(outcome.get("ok", false)):
		_render_cache_stats()
		_set_cache_status(_clear_result_text(outcome), "success" if int(outcome.get("removed_count", 0)) > 0 else "info")
	else:
		_render_cache_stats()
		_set_cache_status("有 %d 个文件被占用，已跳过；其余缓存已清理。" % int(outcome.get("skipped", []).size()), "warning")


func _request_migrate() -> void:
	if _migration == null or _migration.is_busy():
		return
	if _button_action != ACTION_IMPORT:
		if _migration.get_target_path().strip_edges().is_empty():
			_request_pick()
		else:
			_refresh_scan()
		return
	if not _scan_ok:
		_refresh_scan()
		return
	%MigrationDialog.dialog_text = _confirmation()
	%MigrationDialog.popup_centered()


func _confirmation() -> String:
	var text := "把 Python 客户端保存的语音与历史图片复制到当前账号？\n\n只新增、不覆盖：已有缓存保持不变，源文件保留。"
	var state := _migration.get_state()
	if bool(state.get("mismatch", false)):
		var scan: Dictionary = state.get("scan", {})
		var account: Variant = scan.get("account", {})
		text = "%s\n\n注意：Python 客户端记录的是 %s @ %s，与当前登录不同；媒体仍会写入当前账号。" % [
			text, str(account.get("username", "未知账号")), str(account.get("server_url", "未知服务器")),
		]
	return text


func _migrate() -> void:
	if _migration == null:
		return
	_set_migration_status("正在导入 Python 客户端媒体…", "info")
	_update_import_button(true)
	_controller.import_media()


## 进度由端口推来：批量显示双进度，结束后给出可核对的计数。
func _on_migration_progress(state: Dictionary) -> void:
	if _migration == null:
		return
	var busy := bool(state.get("busy", false))
	var mode := str(state.get("mode", "idle"))
	var imported := int(state.get("imported", 0))
	_update_import_button(busy)
	if busy:
		_show_migration_progress(state)
	else:
		_show_migration_result(state, mode, imported)


func _show_migration_progress(state: Dictionary) -> void:
	_set_migration_status("正在导入 %d / %d（语音 %d / %d，图片 %d / %d）…" % [
		int(state.get("done", 0)), int(state.get("total", 0)),
		int(state.get("audio_done", 0)), int(state.get("audio_total", 0)),
		int(state.get("image_done", 0)), int(state.get("image_total", 0)),
	], "info")


func _show_migration_result(state: Dictionary, mode: String, imported: int) -> void:
	if mode == "done":
		_show_done(state)
	elif mode == "unavailable":
		_set_detection_action()
		_set_migration_status(_unavailable(str(state.get("code", ""))), "error")
	elif mode == "incremental" and imported > 0:
		_set_migration_status("已按需导入 %d 条语音。" % imported, "success")


func _show_done(state: Dictionary) -> void:
	if not _migration_failure(state):
		_refresh_scan()
		return
	_set_migration_status(_summary(state), "warning")
	if str(state.get("code", "")) != "PARTIAL":
		_set_detection_action()


func _set_detection_action() -> void:
	_button_action = ACTION_DETECT if not %PythonPath.text.strip_edges().is_empty() else ACTION_START
	_update_import_button(false)




func _unavailable(code: String) -> String:
	if code in ["TARGET_MISSING", "TARGET_INVALID", "SOURCE_NOT_FOUND"]:
		return _scan_failure(code)
	if code == "STORAGE_UNAVAILABLE":
		return "缓存目录不可用，请先登录后再导入。"
	return "导入暂不可用，请重新选择 Python 客户端程序。"


func _migration_failure(state: Dictionary) -> bool:
	return str(state.get("code", "")) in ["TARGET_MISSING", "TARGET_INVALID", "SOURCE_NOT_FOUND", "STORAGE_UNAVAILABLE", "PARTIAL"]


func _summary(state: Dictionary) -> String:
	match str(state.get("code", "")):
		"SOURCE_EMPTY":
			return "选中的客户端里没有可导入的媒体文件。"
		"TARGET_MISSING", "TARGET_INVALID", "SOURCE_NOT_FOUND":
			return _scan_failure(str(state.get("code", "")))
		"STORAGE_UNAVAILABLE":
			return "缓存目录不可用，请先登录后再导入。"
		_:
			var text := "已处理 %d 条（语音 %d、图片 %d）：导入 %d 条，跳过 %d 条，失败 %d 条。" % [
				int(state.get("done", 0)), int(state.get("audio_total", 0)),
				int(state.get("image_total", 0)), int(state.get("imported", 0)),
				int(state.get("skipped", 0)), int(state.get("failed", 0)),
			]
			if int(state.get("failed", 0)) > 0:
				text = "部分文件未导入，已成功的内容会保留；未成功的条目会在翻看历史时自动重试。"
			return text


## 唯一的容量入口：只有用户点击按钮时才读盘。
func _scan_usage() -> void:
	var generation := _controller.begin_scan()
	if generation < 0:
		return
	%UsageState.text = LABEL_SCANNING
	_update_scan_controls()
	await get_tree().process_frame
	if not is_inside_tree():
		return
	var usage := _controller.complete_scan(generation)
	if usage.is_empty():
		return
	_render_usage(usage.root, usage.cache)
	_render_cache_stats()
	_update_scan_controls()


func _render_usage(root_data: Dictionary, cache_data: Dictionary) -> void:
	var client: int = root_data.get("directory_bytes", -1)
	var total: int = root_data.get("total_bytes", -1)
	var free: int = root_data.get("free_bytes", -1)
	var account: int = cache_data.get("directory_bytes", -1)
	var known := client >= 0 and total > 0 and free >= 0 and free <= total
	var client_used := 0
	if known:
		client_used = mini(client, total - free)
		%UsageRing.set_usage(client, total, free)
		var segments: Array = %UsageRing.get_segments()
		var other_used := _segment_bytes(segments, "other")
		var free_used := _segment_bytes(segments, "free")
		%UsagePercent.text = _format_share(client_used, total)
		%UsageState.text = LABEL_AVAILABLE
		%StorageTotal.text = "整盘 %s" % _format_bytes(total)
		_set_usage_legend(
			_format_bytes(client_used), _format_share(client_used, total),
			_format_bytes(other_used), _format_share(other_used, total),
			_format_bytes(free_used), _format_share(free_used, total)
		)
		%AccountNote.text = "其中本账号语音缓存：%s" % (_format_bytes(account) if account >= 0 else "暂不可用")
	else:
		%UsageRing.set_unavailable()
		%UsagePercent.text = "--%"
		%UsageState.text = LABEL_UNAVAILABLE
		%StorageTotal.text = "整盘 --"
		_set_usage_legend("--", "--", "--", "--", "--", "--")
		%AccountNote.text = "其中本账号语音缓存：%s" % (_format_bytes(account) if account >= 0 else "暂不可用")


func _render_unscanned() -> void:
	%UsageRing.set_unavailable()
	%UsagePercent.text = "--%"
	%UsageState.text = LABEL_UNSCANNED
	%StorageTotal.text = "整盘 --"
	_set_usage_legend("--", "--", "--", "--", "--", "--")
	%AccountNote.text = "其中本账号语音缓存：--"
	_render_cache_stats_unscanned()
	_update_scan_controls()


func _update_scan_controls() -> void:
	%RefreshUsage.disabled = _scanning
	%RefreshUsage.text = BUTTON_SCANNING if _scanning else (
		BUTTON_RESCAN if _has_snapshot or _last_scan_at > 0 else BUTTON_START)
	%LastScan.text = "尚未扫描" if _last_scan_at <= 0 else "上次扫描：%s" % _format_scan_time(_last_scan_at)


func _format_scan_time(timestamp: int) -> String:
	var bias: int = int(Time.get_time_zone_from_system().get("bias", 0)) * 60
	return Time.get_datetime_string_from_unix_time(timestamp + bias).replace("T", " ").substr(0, 16)




func _load_saved_usage() -> void:
	var usage := _controller.load_usage()
	if usage.is_empty():
		_render_unscanned()
	else:
		_render_usage(usage.root, usage.cache)
		_update_scan_controls()










func _invalidate_usage() -> void:
	_controller.invalidate_usage()




func _segment_bytes(segments: Array, kind: String) -> int:
	for segment in segments:
		if str(segment.get("kind", "")) == kind:
			return int(segment.get("bytes", 0))
	return 0


func _set_usage_legend(
	client_value: String,
	client_percent: String,
	other_value: String,
	other_percent: String,
	free_value: String,
	free_percent: String
) -> void:
	%ClientValue.text = client_value
	%ClientPercent.text = client_percent
	%OtherValue.text = other_value
	%OtherPercent.text = other_percent
	%FreeValue.text = free_value
	%FreePercent.text = free_percent


func _set_migration_status(text: String, kind: String) -> void:
	_migration_kind = kind
	var active := not text.is_empty()
	%MigrationStatusPanel.visible = active
	%MigrationStatus.text = text
	if active:
		StatusBanner.apply_surface_status(%MigrationStatusPanel, %MigrationStatus, kind, _ui_style)


func _set_cache_status(text: String, kind: String) -> void:
	_cache_kind = kind
	var active := not text.is_empty()
	%CacheStatusPanel.visible = active
	%CacheStatus.text = text
	if active:
		StatusBanner.apply_surface_status(%CacheStatusPanel, %CacheStatus, kind, _ui_style)


func _format_share(bytes: int, total: int) -> String:
	if bytes <= 0 or total <= 0:
		return "0%"
	var percent := 100.0 * float(bytes) / float(total)
	if percent < 0.01:
		return "<0.01%"
	return "%.2f%%" % percent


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


## 场景文件不在 T10 的改动范围内，新增控件在这里一次性搭好。
func _ensure_policy_ui() -> void:
	if _policy_ui_ready:
		return
	var content := %CleanupCard.get_node("Content") as VBoxContainer
	var title := content.get_node("Title") as Label
	title.text = "缓存容量与清理"
	var stats := VBoxContainer.new()
	stats.name = "CacheStats"
	stats.add_theme_constant_override("separation", 4)
	content.add_child(stats)
	stats.owner = self
	stats.unique_name_in_owner = true
	_add_stats_label(stats, "CacheStatsTotal", "缓存总量：尚未统计")
	_add_stats_label(stats, "CacheStatsMessages", "消息：尚未统计")
	_add_stats_label(stats, "CacheStatsDatabase", "数据库：尚未统计")
	_add_stats_label(stats, "CacheStatsImages", "图片：尚未统计")
	_add_stats_label(stats, "CacheStatsUserAudio", "用户语音：尚未统计")
	_add_stats_label(stats, "CacheStatsAssistantTts", "角色语音缓存：尚未统计")
	content.move_child(stats, title.get_index() + 1)

	var capacity_row := HBoxContainer.new()
	capacity_row.name = "CapacityRow"
	capacity_row.hide()
	capacity_row.add_theme_constant_override("separation", 12)
	content.add_child(capacity_row)
	capacity_row.owner = self
	var capacity_label := Label.new()
	capacity_label.text = "容量上限"
	capacity_row.add_child(capacity_label)
	var capacity := OptionButton.new()
	capacity.name = "CacheCapacity"
	capacity.custom_minimum_size = Vector2(140, 40)
	for mib in CachePolicy.capacity_options():
		var index := capacity.item_count
		capacity.add_item("%d MiB" % mib)
		capacity.set_item_metadata(index, mib)
	capacity_row.add_child(capacity)
	capacity.owner = self
	capacity.unique_name_in_owner = true
	content.move_child(capacity_row, stats.get_index() + 1)

	var mode_row := HBoxContainer.new()
	mode_row.name = "CleanupModeRow"
	mode_row.add_theme_constant_override("separation", 12)
	content.add_child(mode_row)
	mode_row.owner = self
	var mode_label := Label.new()
	mode_label.text = "清理范围"
	mode_row.add_child(mode_label)
	var mode := OptionButton.new()
	mode.name = "CleanupMode"
	mode.custom_minimum_size = Vector2(200, 40)
	mode.tooltip_text = "自然月按日历月计算；全部缓存不会删除角色语音缓存。"
	for months in CachePolicy.MONTH_OPTIONS:
		var index := mode.item_count
		mode.add_item("最近 %d 个自然月" % months)
		mode.set_item_metadata(index, CachePolicy.mode_months(months))
	mode.add_item("全部媒体")
	mode.set_item_metadata(mode.item_count - 1, CachePolicy.mode_all_media())
	mode.add_item("全部缓存")
	mode.set_item_metadata(mode.item_count - 1, CachePolicy.mode_all_cache())
	mode.item_selected.connect(func(_index): _refresh_preview())
	mode_row.add_child(mode)
	mode.owner = self
	mode.unique_name_in_owner = true
	content.move_child(mode_row, capacity_row.get_index() + 1)

	var preview_row := HBoxContainer.new()
	preview_row.name = "PreviewRow"
	preview_row.add_theme_constant_override("separation", 8)
	content.add_child(preview_row)
	preview_row.owner = self
	var release := Label.new()
	release.name = "ReleasePreview"
	release.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	release.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	release.theme_type_variation = &"SettingsHelpText"
	release.text = "预计释放：--（先预览再确认）"
	preview_row.add_child(release)
	release.owner = self
	release.unique_name_in_owner = true
	var preview_button := Button.new()
	preview_button.name = "PreviewClear"
	preview_button.custom_minimum_size = Vector2(112, 40)
	preview_button.theme_type_variation = &"SettingsButton"
	preview_button.text = "预览释放量"
	preview_button.pressed.connect(_preview_cleanup)
	preview_row.add_child(preview_button)
	preview_button.owner = self
	preview_button.unique_name_in_owner = true
	%ClearCache.reparent(preview_row)
	%ClearCache.text = "清理缓存…"
	content.move_child(preview_row, mode_row.get_index() + 1)
	(%CleanupCard.get_node("Content/AgeRow") as Control).visible = false
	(%CleanupCard.get_node("Content/CleanupHint") as Label).text = \
		"语音和图片缓存分别按原有 256 MiB 阈值清理。角色语音及保留或正在使用的文件会保留。手动清理按所选范围执行，不删除消息记录、尚未发送的消息、登录信息和设置。"
	_policy_ui_ready = true


func _add_stats_label(parent: VBoxContainer, name: String, text: String) -> void:
	var label := Label.new()
	label.name = name
	label.text = text
	label.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	label.theme_type_variation = &"SettingsHelpText"
	parent.add_child(label)
	label.owner = self
	label.unique_name_in_owner = true


func _load_capacity() -> void:
	if not _policy_ui_ready:
		return
	_capacity_mib = _controller.load_capacity()
	_select_capacity(_capacity_mib)
	_render_cache_stats()


func _select_capacity(mib: int) -> void:
	for index in %CacheCapacity.item_count:
		if int(%CacheCapacity.get_item_metadata(index)) == mib:
			%CacheCapacity.select(index)
			return






func _selected_mode() -> Dictionary:
	var index: int = %CleanupMode.selected
	if index < 0:
		return CachePolicy.mode_months(1)
	var value: Variant = %CleanupMode.get_item_metadata(index)
	return value if value is Dictionary else CachePolicy.mode_months(1)


func _preview_cleanup() -> void:
	var plan := _build_plan()
	_pending_plan = plan
	%ReleasePreview.text = _preview_text(plan)


func _refresh_preview() -> void:
	if _policy_ui_ready:
		_preview_cleanup()


func _build_plan() -> Dictionary:
	var plan := _controller.preview(_selected_mode())
	_render_cache_stats()
	return plan


func _preview_text(plan: Dictionary) -> String:
	var count := int(plan.get("count", 0))
	var skipped := int(plan.get("skipped_count", 0))
	if count <= 0:
		return "预计释放：0 bytes（没有符合条件的缓存；受保护项已保留 %d 项）" % skipped
	return "预计释放：%s（%d 个文件）；角色语音缓存 %s，跳过 %d 项（保留或正在使用的文件）。" % [
		_format_bytes(int(plan.get("bytes", 0))), count,
		_format_bytes(int(plan.get("protected_bytes", 0))),
		skipped,
	]


func _confirmation_text(plan: Dictionary) -> String:
	var count := int(plan.get("count", 0))
	return "清理范围：%s\n预计释放：%s（%d 个文件）\n\n将保留：角色语音缓存 %s、保留或正在使用的文件、消息索引、尚未发送的消息、登录信息与设置。\n\n继续清理？" % [
		_mode_text(_selected_mode()), _format_bytes(int(plan.get("bytes", 0))), count,
		_format_bytes(int(plan.get("protected_bytes", 0))),
	]


func _clear_result_text(outcome: Dictionary) -> String:
	var removed := int(outcome.get("removed_count", 0))
	if removed <= 0:
		return "没有可清理的缓存；角色语音缓存与保留或正在使用的文件已保留。"
	return "已清理 %d 个文件，释放 %s；角色语音缓存与保留或正在使用的文件已保留。" % [
		removed, _format_bytes(int(outcome.get("freed_bytes", 0))),
	]


func _mode_text(mode: Dictionary) -> String:
	if str(mode.get("kind", "")) == CachePolicy.MODE_MONTHS:
		return "最近 %d 个自然月" % int(mode.get("months", 1))
	if str(mode.get("kind", "")) == CachePolicy.MODE_ALL_MEDIA:
		return "全部媒体"
	return "全部缓存"


func _refresh_cache_stats() -> void:
	_controller.refresh_stats()
	_render_cache_stats()






func _render_cache_stats() -> void:
	if not _policy_ui_ready:
		return
	if _cache_stats.is_empty() or not bool(_cache_stats.get("ok", false)):
		_render_cache_stats_unscanned()
		return
	var messages := int(_cache_stats.get("messages", -1))
	%CacheStatsTotal.text = "缓存总量：%s" % [
		_format_bytes(int(_cache_stats.get("total_bytes", 0))),
	]
	%CacheStatsMessages.text = "消息：%s" % ("尚未统计" if messages < 0 else "%d 条" % messages)
	%CacheStatsDatabase.text = "数据库：%s（%d 个）" % [
		_format_bytes(int(_cache_stats.get("database_bytes", 0))),
		int(_cache_stats.get("database_count", 0)),
	]
	%CacheStatsImages.text = "图片：%s" % _format_bytes(int(_cache_stats.get("images_bytes", 0)))
	%CacheStatsUserAudio.text = "用户语音：%s" % _format_bytes(int(_cache_stats.get("user_audio_bytes", 0)))
	%CacheStatsAssistantTts.text = "角色语音缓存：%s" % _format_bytes(int(_cache_stats.get("assistant_tts_bytes", 0)))
	_update_storage_bar()


func _render_cache_stats_unscanned() -> void:
	if not _policy_ui_ready:
		return
	%CacheStatsTotal.text = "缓存总量：尚未统计"
	var labels := {
		"CacheStatsMessages": "消息",
		"CacheStatsDatabase": "数据库",
		"CacheStatsImages": "图片",
		"CacheStatsUserAudio": "用户语音",
		"CacheStatsAssistantTts": "角色语音缓存",
	}
	for name in labels:
		var label := get_node_or_null("%" + name) as Label
		if label != null:
			label.text = "%s：尚未统计" % labels[name]
	_update_storage_bar()


func _update_cache_controls(busy: bool = false) -> void:
	if not _policy_ui_ready:
		return
	var enabled := not busy and not _clearing and (_clear_cache.is_valid() or not _directory.is_empty())
	%ClearCache.disabled = not enabled
	%PreviewClear.disabled = not enabled
	%CacheCapacity.disabled = busy or _clearing
	%CleanupMode.disabled = busy or _clearing


func set_cache_controller(controller: CacheSettingsController) -> void:
	if _controller.usage_invalidated.is_connected(_render_unscanned):
		_controller.usage_invalidated.disconnect(_render_unscanned)
	if _controller.migration_progress.is_connected(_on_migration_progress):
		_controller.migration_progress.disconnect(_on_migration_progress)
	_controller = controller
	if is_node_ready():
		_bind_controller()
		_load_saved_usage()

func _bind_controller() -> void:
	if not _controller.usage_invalidated.is_connected(_render_unscanned):
		_controller.usage_invalidated.connect(_render_unscanned)
	if not _controller.migration_progress.is_connected(_on_migration_progress):
		_controller.migration_progress.connect(_on_migration_progress)


func setup_storage_controls(preferences: RefCounted, apply_cache_limit: Callable = Callable(), apply_media_root: Callable = Callable()) -> void:
	_prefs = preferences
	_apply_cache_limit = apply_cache_limit
	_apply_media_root = apply_media_root
	if is_node_ready():
		_sync_storage_controls()


func _ensure_storage_extras() -> void:
	if _storage_extra_ready:
		return
	_storage_extra_ready = true
	var col := get_node("Column") as VBoxContainer
	var title_lbl := col.get_node_or_null("Title") as Label
	if title_lbl != null:
		title_lbl.text = "存储与缓存"
		var row := HBoxContainer.new()
		row.add_theme_constant_override("separation", 10)
		col.add_child(row)
		col.move_child(row, title_lbl.get_index())
		title_lbl.reparent(row)
		row.add_child(Builder.make_badge("本机", "local"))
	_build_storage_bar_section()
	_build_capacity_location_card(col)
	_build_media_dir_dialogs()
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
	_storage_limit_lbl = Label.new()
	_storage_limit_lbl.text = "/ 上限 512 MiB"
	_storage_limit_lbl.theme_type_variation = &"SettingsHelpText"
	top.add_child(_storage_limit_lbl)
	wrap.add_child(top)
	_storage_bar = StorageBar.new()
	wrap.add_child(_storage_bar)
	var legend := HBoxContainer.new()
	legend.add_theme_constant_override("separation", 16)
	_storage_audio_lbl = Label.new()
	_storage_audio_lbl.text = "语音 --"
	_storage_audio_lbl.theme_type_variation = &"SettingsHelpText"
	legend.add_child(_storage_audio_lbl)
	_storage_image_lbl = Label.new()
	_storage_image_lbl.text = "聊天图片 --"
	_storage_image_lbl.theme_type_variation = &"SettingsHelpText"
	legend.add_child(_storage_image_lbl)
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
	var card := Builder.make_card("容量与位置")
	col.add_child(card.card)
	col.move_child(card.card, %StorageCard.get_index() + 1)
	_capacity_seg = SegmentedControl.new()
	_capacity_seg.set_items([
		{"id": 128, "label": "128 MiB"},
		{"id": 256, "label": "256 MiB"},
		{"id": 512, "label": "512 MiB"},
		{"id": 1024, "label": "1 GiB"},
	])
	_capacity_seg.selected.connect(_on_capacity_picked)
	Builder.add_row(card.body, "媒体缓存上限", "超过上限后按最近使用时间自动清理非受保护媒体", [_capacity_seg])
	_media_dir_input = LineEdit.new()
	_media_dir_input.editable = false
	_media_dir_input.custom_minimum_size = Vector2(210, 32)
	_media_dir_input.theme_type_variation = &"SettingsLineEdit"
	_media_dir_input.placeholder_text = "默认数据目录"
	_media_dir_btn = Button.new()
	_media_dir_btn.text = "更改…"
	_media_dir_btn.custom_minimum_size = Vector2(72, 32)
	_media_dir_btn.theme_type_variation = &"SettingsButton"
	_media_dir_btn.pressed.connect(func(): _media_dir_picker.popup_centered_ratio(0.65))
	Builder.add_row(card.body, "媒体存储目录", "audio/ 和 images/ 可以移到其他磁盘", [_media_dir_input, _media_dir_btn])
	card.body.add_child(Builder.make_divider())
	card.body.add_child(Builder.make_security_note("账号记录和受保护的凭据始终保存在 %APPDATA%\\AgentLuo-Godot，不会随媒体目录一起迁移。"))


func _build_media_dir_dialogs() -> void:
	_media_dir_picker = FileDialog.new()
	_media_dir_picker.file_mode = FileDialog.FILE_MODE_OPEN_DIR
	_media_dir_picker.access = FileDialog.ACCESS_FILESYSTEM
	_media_dir_picker.use_native_dialog = true
	_media_dir_picker.dir_selected.connect(_on_media_dir_selected)
	_media_dir_picker.canceled.connect(_media_dir_picker.hide)
	add_child(_media_dir_picker)
	_migrate_dir_dialog = DECISION_SCENE.instantiate()
	_migrate_dir_dialog.title = "迁移媒体存储目录"
	_migrate_dir_dialog.ok_button_text = "开始迁移"
	_migrate_dir_dialog.cancel_button_text = "取消"
	_migrate_dir_dialog.confirmed.connect(_confirm_media_dir_migration)
	add_child(_migrate_dir_dialog)


func _sync_storage_controls() -> void:
	if not _storage_extra_ready:
		return
	var mib := _capacity_mib
	if _prefs != null:
		mib = int(_prefs.get_value("cache_limit_mib"))
	_capacity_seg.set_selected_id(mib)
	_select_capacity(mib)
	var root_path := str(_prefs.get_value("media_root")) if _prefs != null else ""
	_media_dir_input.text = root_path if not root_path.is_empty() else "默认数据目录"
	_media_dir_input.tooltip_text = root_path
	_media_dir_btn.disabled = not _apply_media_root.is_valid()
	_update_storage_bar()


func _on_capacity_picked(value: Variant) -> void:
	var mib := int(value)
	_capacity_mib = mib
	_select_capacity(mib)
	if _prefs != null:
		_prefs.save_values({"cache_limit_mib": mib})
	elif _controller.has_method("save_capacity"):
		_controller.save_capacity(mib)
	if _apply_cache_limit.is_valid():
		_apply_cache_limit.call(mib)
	_update_storage_bar()


func _on_media_dir_selected(dir: String) -> void:
	if dir.strip_edges().is_empty():
		return
	_pending_media_dir = dir
	_migrate_dir_dialog.dialog_text = "将本账号的 audio/ 与 images/ 缓存迁移到：\n%s\n\n账号记录与受保护凭据仍保留在默认应用目录。" % dir
	_migrate_dir_dialog.popup_centered()


func _confirm_media_dir_migration() -> void:
	if _pending_media_dir.is_empty() or not _apply_media_root.is_valid():
		return
	var target := _pending_media_dir
	_pending_media_dir = ""
	var res: Variant = _apply_media_root.call(target)
	if res is Dictionary and bool(res.get("ok", false)):
		_sync_storage_controls()
		_set_cache_status("媒体目录已迁移至：%s" % str(res.get("target_root", target)), "success")
	else:
		var detail := str(res.get("code", "")) if res is Dictionary else ""
		ErrorDialog.present(self, "媒体目录迁移失败（%s），原有缓存未受影响。" % (detail if not detail.is_empty() else "目录不可写"))


func _update_storage_bar() -> void:
	if not _storage_extra_ready or _storage_bar == null:
		return
	var limit_mib := maxi(128, _capacity_mib)
	var limit_text := "1 GiB" if limit_mib == 1024 else "%d MiB" % limit_mib
	_storage_limit_lbl.text = "/ 上限 %s" % limit_text
	if _cache_stats.is_empty() or not bool(_cache_stats.get("ok", false)):
		_storage_summary.text = "尚未扫描"
		_storage_audio_lbl.text = "语音 --"
		_storage_image_lbl.text = "聊天图片 --"
		_storage_bar.set_usage(0, 0, limit_mib * 1024 * 1024)
		return
	var audio_bytes := int(_cache_stats.get("user_audio_bytes", 0)) + int(_cache_stats.get("assistant_tts_bytes", 0))
	var img_bytes := int(_cache_stats.get("images_bytes", 0))
	_storage_summary.text = _format_bytes(audio_bytes + img_bytes)
	_storage_audio_lbl.text = "语音 %s" % _format_bytes(audio_bytes)
	_storage_image_lbl.text = "聊天图片 %s" % _format_bytes(img_bytes)
	_storage_bar.set_usage(audio_bytes, img_bytes, limit_mib * 1024 * 1024)


func apply_theme_palette(palette: Dictionary, dark: bool) -> void:
	if not _storage_extra_ready:
		return
	var accent: Color = palette.get("accent", Color("66ccff"))
	var deep: Color = palette.get("deep", Color("1278ad"))
	Builder.apply_dark_surfaces(self, dark)
	_capacity_seg.apply_palette(deep, dark)
	_storage_bar.apply_palette(accent, dark)
