extends Window
## 客户端结构化日志检查器：筛选、查看、复制及导出日志运行记录。

const ClientLog = preload("res://src/logging/client_log.gd")
const DecisionDialog = preload("res://src/ui/decision_dialog.gd")
const ErrorDialog = preload("res://src/ui/error_dialog.gd")
const FilePicker = preload("res://src/platform/file_picker.gd")
const InputService = preload("res://src/platform/input_service.gd")
const LogExportTarget = preload("res://src/platform/log_export_target.gd")
const LogRow = preload("res://src/ui/log_entry_row.gd")
const RuntimeEnvironment = preload("res://src/platform/runtime_environment.gd")
const Schema = preload("res://src/logging/log_schema.gd")
const ToastOverlay = preload("res://src/ui/toast_overlay.gd")
const ToggleSwitch = preload("res://src/ui/toggle_switch.gd")
const UiStyleController = preload("res://src/application/ui_style_controller.gd")
const UnifiedDropdown = preload("res://src/ui/unified_dropdown.gd")
const UiMotion = preload("res://src/ui/ui_motion.gd")
const DesignTokens = preload("res://src/ui/design_tokens.gd")
const WindowHostAdapter = preload("res://src/ui/window_host_adapter.gd")
const WindowGeometryStore = preload("res://src/storage/window_geometry_store.gd")
const LOG_ROW_SCENE = preload("res://scenes/ui/windows/log_entry_row.tscn")

const MAX_RENDER_ENTRIES := 500
const FILTER_ALL := "all"
const DEFAULT_CATEGORY := "system"
const DISABLED_CHIP_ALPHA := 0.45
const SEARCH_DEBOUNCE_SECONDS := 0.2
const EXPORT_FILE_PREFIX := "agentluo-diagnostics-"
@export var files: FilePicker = FilePicker.new()
@export var input_service: InputService = InputService.new()

var _logger: ClientLog
var _runtime: RuntimeEnvironment
var _ui_style: UiStyleController
var _is_dark := false
var _selected := ""
var _export_id := ""
var _is_initialized := false
var _is_truncated := false
var _total_count := 0
var _matched_count := 0
var _rendered_count := 0
var _level_counts: Dictionary = {}
var _level_enabled: Dictionary = {}
var _visible_entries: Array[Dictionary] = []
var _incomplete_announced_run_ids: Dictionary = {}
var _search_timer: Timer
var _mono_font: SystemFont

@onready var _runs: UnifiedDropdown = %RunsDropdown
@onready var _debug_label: Label = %DebugLabel
@onready var _debug_toggle: ToggleSwitch = %DebugToggle
@onready var _clear_history_btn: Button = %ClearHistoryButton
@onready var _clear_history_dialog: DecisionDialog = %ClearHistoryDialog
@onready var _category: UnifiedDropdown = %CategoryDropdown
@onready var _module: UnifiedDropdown = %ModuleDropdown
@onready var _origin: UnifiedDropdown = %OriginDropdown
@onready var _search: LineEdit = %Search
@onready var _follow: BaseButton = %Follow
@onready var _log_scroll: ScrollContainer = %LogScroll
@onready var _log_rows: VBoxContainer = %LogRows
@onready var _status: Label = %Status
@onready var _dropped: Label = %Dropped
@onready var _picker: FileDialog = %Picker
@onready var _copy: Button = %CopyButton
@onready var _export: Button = %ExportButton
@onready var _chrome: WindowHostAdapter = %Chrome


func _ready() -> void:
	_mono_font = SystemFont.new()
	_mono_font.font_names = PackedStringArray(["Cascadia Mono", "Consolas", "Noto Sans Mono CJK SC", "monospace"])
	UiMotion.bind_interactive_cursors(self)
	_configure_table_columns()
	_bind_diagnostic_controls()
	if _logger != null:
		_apply_window_title()
		_initialize()
	if _ui_style != null:
		_apply_log_theme()


func _exit_tree() -> void:
	files.cancel()
	_disconnect_ui_style()


func setup(logger: ClientLog, runtime: RuntimeEnvironment = null) -> void:
	_logger = logger
	_runtime = runtime
	if is_node_ready():
		_apply_window_title()
		_initialize()


func set_ui_style(style: UiStyleController) -> void:
	_disconnect_ui_style()
	_ui_style = style
	if _ui_style != null:
		if not _ui_style.style_changed.is_connected(_apply_log_theme):
			_ui_style.style_changed.connect(_apply_log_theme)
		if not _ui_style.appearance_transition_starting.is_connected(_on_theme_transition_starting):
			_ui_style.appearance_transition_starting.connect(_on_theme_transition_starting)
	if is_node_ready():
		_apply_log_theme()


func _disconnect_ui_style() -> void:
	if _ui_style == null:
		return
	if _ui_style.style_changed.is_connected(_apply_log_theme):
		_ui_style.style_changed.disconnect(_apply_log_theme)
	if _ui_style.appearance_transition_starting.is_connected(_on_theme_transition_starting):
		_ui_style.appearance_transition_starting.disconnect(_on_theme_transition_starting)


func _on_theme_transition_starting(
	expand_new: bool, _origin_viewport: Viewport, _origin_pos: Vector2
) -> void:
	if visible and _ui_style != null:
		_ui_style.begin_appearance_transition(self, expand_new)


func set_logger(logger: ClientLog) -> void:
	_logger = logger


func configure_chrome(geometry: WindowGeometryStore, logger: ClientLog) -> void:
	_chrome.configure(geometry, "logs")
	_chrome.set_logger(logger)


func reset_layout(size: Vector2i, minimum: Vector2i) -> void:
	_chrome.reset_layout(size, minimum)


func reset_layout_preserving_position(size: Vector2i, minimum: Vector2i) -> void:
	_chrome.reset_layout_preserving_position(size, minimum)


func open() -> void:
	if _logger == null:
		return
	var _unused_drain_count: int = _logger.drain()
	var options: Array[Dictionary] = []
	_selected = _logger.get_run_id() if _selected.is_empty() else _selected
	var runs: Array[Dictionary] = _logger.list_runs()
	if not runs.any(func(run: Dictionary) -> bool: return str(run.get("id", "")) == _logger.get_run_id()):
		runs.push_front({"id": _logger.get_run_id(), "started": "本次启动", "closed": false, "active": true, "complete": false})
	for run: Dictionary in runs:
		options.append({"id": str(run.get("id", "")), "label": _format_run_label(run)})
	var items_error: Error = _runs.set_items(options)
	if items_error != OK:
		push_error("无法更新日志运行列表：%s" % error_string(items_error))
		return
	if not _runs.set_selected_id(_selected):
		if options.is_empty():
			push_error("日志运行列表为空，无法选择当前运行。")
			return
		_selected = str(options[0].get("id", ""))
		if not _runs.set_selected_id(_selected):
			push_error("无法选择日志运行：%s" % _selected)
			return
	_selected = _runs.get_selected_id()
	_sync_debug_toggle()
	_refresh()
	_chrome.open_window()


func _apply_window_title() -> void:
	var release_title := str(_runtime.get_release_title()) if _runtime != null else ""
	title = "客户端日志" if release_title.is_empty() else "客户端日志 · " + release_title


func _configure_table_columns() -> void:
	%ColTime.custom_minimum_size.x = LogRow.TIME_COLUMN_WIDTH
	%ColLevel.custom_minimum_size.x = LogRow.LEVEL_COLUMN_WIDTH
	%ColCategory.custom_minimum_size.x = LogRow.CATEGORY_COLUMN_WIDTH
	%ColModule.custom_minimum_size.x = LogRow.MODULE_COLUMN_WIDTH


func _initialize() -> void:
	if _is_initialized:
		return
	_is_initialized = true
	for level in Schema.LEVELS:
		_level_counts[level] = 0
		_level_enabled[level] = true
	_runs.activated.connect(func(id: String) -> void:
		_selected = id
		_refresh())
	_populate_dropdowns()
	_bind_level_chips()
	_bind_search_and_actions()
	_sync_debug_toggle()
	close_requested.connect(hide)
	_logger.entry_added.connect(_on_entry_added)
	_logger.write_failed.connect(func(_error: int) -> void:
		_present_toast("归档可能不完整，当前窗口仍可查看本次记录。", ToastOverlay.KIND_WARNING))


func _populate_dropdowns() -> void:
	var categories: Array[Dictionary] = [{"id": FILTER_ALL, "label": "类别：全部"}]
	for category in Schema.CATEGORIES:
		categories.append({"id": category, "label": "类别：%s" % Schema.CATEGORY_LABELS.get(category, category)})
	var modules: Array[Dictionary] = [{"id": FILTER_ALL, "label": "模块：全部"}]
	for module in _logger.MODULES:
		modules.append({"id": module, "label": "模块：%s" % module})
	var origins: Array[Dictionary] = [{"id": FILTER_ALL, "label": "归属：全部"}]
	for origin in Schema.ORIGINS:
		origins.append({"id": origin, "label": "归属：%s" % Schema.ORIGIN_LABELS.get(origin, origin)})
	_set_dropdown_items(_category, categories, "类别")
	_set_dropdown_items(_module, modules, "模块")
	_set_dropdown_items(_origin, origins, "归属")
	_category.activated.connect(func(_id: String) -> void: _refresh())
	_module.activated.connect(func(_id: String) -> void: _refresh())
	_origin.activated.connect(func(_id: String) -> void: _refresh())


func _set_dropdown_items(dropdown: UnifiedDropdown, items: Array[Dictionary], label: String) -> void:
	var error: Error = dropdown.set_items(items)
	if error != OK:
		push_error("无法更新日志%s筛选：%s" % [label, error_string(error)])


func _bind_level_chips() -> void:
	_bind_level_chip("INFO", %ChipInfo)
	_bind_level_chip("WARN", %ChipWarn)
	_bind_level_chip("ERROR", %ChipError)
	_bind_level_chip("DEBUG", %ChipDebug)


func _bind_level_chip(level: String, chip: Button) -> void:
	chip.set_pressed_no_signal(true)
	chip.toggled.connect(func(is_enabled: bool) -> void:
		_level_enabled[level] = is_enabled
		chip.modulate.a = 1.0 if is_enabled else DISABLED_CHIP_ALPHA
		_refresh())


func _bind_search_and_actions() -> void:
	_search_timer = Timer.new()
	_search_timer.wait_time = SEARCH_DEBOUNCE_SECONDS
	_search_timer.one_shot = true
	_search_timer.timeout.connect(_refresh)
	add_child(_search_timer)
	_search.text_changed.connect(func(_text: String) -> void: _search_timer.start())
	_search.focus_entered.connect(func() -> void: _style_search_frame(true))
	_search.focus_exited.connect(func() -> void: _style_search_frame(false))
	_follow.toggled.connect(func(is_following: bool) -> void:
		if is_following:
			_scroll_to_bottom.call_deferred())
	_copy.pressed.connect(_copy_visible)
	files.bind(_picker)
	_export.pressed.connect(func() -> void:
		_export_id = _selected
		files.select_export(EXPORT_FILE_PREFIX + _selected + ".zip"))
	files.export_selected.connect(_on_export_selected)
	files.export_failed.connect(_on_export_failed)


func _style_search_frame(is_focused: bool) -> void:
	var palette := _accent_palette()
	var accent := _theme_accent_color(palette)
	var border := _theme_border_color(palette, Color("dbe7f0"))
	var box := StyleBoxFlat.new()
	box.bg_color = DesignTokens.NIGHT_RAISED if _is_dark else Color.WHITE
	box.set_corner_radius_all(6)
	box.set_border_width_all(2 if is_focused else (0 if _is_dark else 1))
	box.border_color = accent if is_focused else border
	box.content_margin_left = 12.0
	box.content_margin_right = 12.0
	%SearchFrame.add_theme_stylebox_override("panel", box)
	_style_search_icon(palette, accent, is_focused)


func _style_search_icon(palette: Dictionary, accent: Color, is_focused: bool) -> void:
	var search_icon := get_node("Panel/Column/Toolbar/SearchFrame/SearchRow/SearchIcon") as TextureRect
	if is_focused:
		search_icon.modulate = accent
		return
	var default_muted := DesignTokens.SETTINGS_MUTED_DARK if _is_dark else DesignTokens.SETTINGS_MUTED
	search_icon.modulate = palette.get("muted_ink", default_muted)


func _theme_accent_color(palette: Dictionary) -> Color:
	return palette.get("accent", DesignTokens.ACCENT) if _is_dark else palette.get("deep", DesignTokens.ACCENT_DEEP)


func _theme_border_color(palette: Dictionary, light_default: Color) -> Color:
	if _is_dark:
		return Color(0, 0, 0, 0)
	if _ui_style != null and _ui_style.is_yellow_accent():
		return palette.get("deep", DesignTokens.ACCENT_DEEP)
	return light_default


func _apply_log_theme() -> void:
	if _ui_style == null or not is_node_ready():
		return
	_is_dark = _ui_style.is_dark()
	var ink := DesignTokens.SETTINGS_INK_DARK if _is_dark else DesignTokens.SETTINGS_INK
	var muted := DesignTokens.SETTINGS_MUTED_DARK if _is_dark else DesignTokens.SETTINGS_MUTED
	var palette := _accent_palette()
	var accent := _theme_accent_color(palette)
	var panel_bg := DesignTokens.NIGHT_SURFACE if _is_dark else DesignTokens.SURFACE_WHITE
	var border := _theme_border_color(palette, DesignTokens.BORDER_FLAT)
	_apply_log_header_and_toolbar(ink, muted, accent, panel_bg, border)
	_apply_log_table_and_footer(palette, ink, muted, accent, panel_bg, border)


func _apply_log_header_and_toolbar(
	ink: Color, muted: Color, accent: Color, panel_bg: Color, border: Color
) -> void:
	var shell := get_node("Panel").get_theme_stylebox("panel").duplicate() as StyleBoxFlat
	if shell != null:
		shell.bg_color = DesignTokens.NIGHT_CANVAS if _is_dark else Color("f2f8fc")
		get_node("Panel").add_theme_stylebox_override("panel", shell)
	get_node("Panel/Column/TitleRow/Title").add_theme_color_override("font_color", ink)
	_set_dropdown_theme(%RunsDropdown, ink, panel_bg, border)
	_apply_chip_theme(%ChipInfo, "INFO", _is_dark)
	_apply_chip_theme(%ChipWarn, "WARN", _is_dark)
	_apply_chip_theme(%ChipError, "ERROR", _is_dark)
	_apply_chip_theme(%ChipDebug, "DEBUG", _is_dark)
	_debug_label.add_theme_color_override("font_color", muted)
	_apply_secondary_button_colors(_clear_history_btn, ink, accent)
	_style_search_frame(_search.has_focus())
	var search_icon := get_node("Panel/Column/Toolbar/SearchFrame/SearchRow/SearchIcon") as TextureRect
	search_icon.modulate = accent if _search.has_focus() else muted
	search_icon.texture = load(DesignTokens.build_icon_path("ui_search", _is_dark)) as Texture2D
	_search.add_theme_color_override("font_color", ink)
	_search.add_theme_color_override("font_placeholder_color", muted)
	_set_dropdown_theme(%CategoryDropdown, ink, panel_bg, border)
	_set_dropdown_theme(%ModuleDropdown, ink, panel_bg, border)
	_set_dropdown_theme(%OriginDropdown, ink, panel_bg, border)


func _apply_log_table_and_footer(
	palette: Dictionary, ink: Color, muted: Color, accent: Color, panel_bg: Color, border: Color
) -> void:
	var sub_bg := DesignTokens.NIGHT_CHAT if _is_dark else Color("f4f9fc")
	_apply_box(get_node("Panel/Column/TableCard"), panel_bg, border)
	_apply_box(get_node("Panel/Column/TableCard/TableColumn/TableHeader"), sub_bg, border)
	for label: Label in [
		%ColTime, %ColLevel, %ColCategory, %ColModule,
		get_node("Panel/Column/TableCard/TableColumn/TableHeader/HeaderRow/ColEvent") as Label
	]:
		label.add_theme_color_override("font_color", muted)
	%Status.add_theme_color_override("font_color", muted)
	%Dropped.add_theme_color_override("font_color", muted)
	get_node("Panel/Column/BottomBar/FollowLabel").add_theme_color_override("font_color", muted)
	_apply_secondary_button_colors(%CopyButton, ink, accent)
	var primary_ink := UiStyleController.get_contrast_ink(palette.get("accent", DesignTokens.ACCENT))
	%ExportButton.add_theme_color_override("font_color", primary_ink)
	%ExportButton.add_theme_color_override("font_hover_color", primary_ink)
	%ExportButton.add_theme_color_override("font_pressed_color", primary_ink)
	_ui_style.apply_primary_button(%ExportButton, palette)
	for child in _log_rows.get_children():
		if child.has_method("set_dark"):
			child.call("set_dark", _is_dark)


func _apply_secondary_button_colors(button: Button, ink: Color, accent: Color) -> void:
	button.add_theme_color_override("font_color", ink)
	button.add_theme_color_override("font_hover_color", accent)
	button.add_theme_color_override("font_pressed_color", ink)


func _accent_palette() -> Dictionary[String, Color]:
	if _ui_style != null:
		return _ui_style.get_accent_palette()
	return {
		"accent": DesignTokens.ACCENT,
		"deep": DesignTokens.ACCENT_DEEP,
		"soft": DesignTokens.ACCENT_SOFT,
		"muted_ink": DesignTokens.SETTINGS_MUTED,
	}


func _set_dropdown_theme(dropdown: UnifiedDropdown, ink: Color, background: Color, border: Color) -> void:
	var palette := _accent_palette()
	var accent: Color = palette.get("accent", DesignTokens.ACCENT) if _is_dark else palette.get("deep", DesignTokens.ACCENT_DEEP)
	var yellow := _ui_style != null and _ui_style.is_yellow_accent()
	dropdown.add_theme_color_override("font_color", ink)
	dropdown.add_theme_color_override("font_hover_color", ink)
	dropdown.add_theme_color_override("font_pressed_color", ink)
	var normal := _tinted_box(dropdown.get_theme_stylebox("normal"), background)
	if normal != null:
		normal.border_color = border
		normal.set_border_width_all(0 if _is_dark else 1)
	dropdown.add_theme_stylebox_override("normal", normal)
	var hover := _tinted_box(dropdown.get_theme_stylebox("hover"), DesignTokens.NIGHT_RAISED if _is_dark else Color("f0f7fc"))
	if hover != null:
		hover.border_color = accent if _is_dark else (palette.get("deep", DesignTokens.ACCENT_DEEP) if yellow else accent)
		hover.set_border_width_all(2 if _is_dark else 1)
	dropdown.add_theme_stylebox_override("hover", hover)
	dropdown.add_theme_stylebox_override("pressed", hover)


func _apply_chip_theme(chip: Button, level: String, dark: bool) -> void:
	var colors := {
		"INFO": [Color("173647"), Color("8cd8ff")],
		"WARN": [Color("3b321b"), Color("f0c674")],
		"ERROR": [Color("3b2326"), Color("ff9a9a")],
		"DEBUG": [Color("29343b"), Color("b8c6cf")],
	} if dark else {
		"INFO": [Color("e3f3fc"), Color("126091")],
		"WARN": [Color("fff1d9"), Color("8f4f00")],
		"ERROR": [Color("fde6e6"), Color("b42f2f")],
		"DEBUG": [Color("eef1f3"), Color("526069")],
	}
	var pair: Array = colors.get(level, colors["INFO"])
	var background: Color = pair[0]
	var foreground: Color = pair[1]
	var style := _tinted_box(chip.get_theme_stylebox("normal"), background)
	for state: String in ["normal", "hover", "pressed", "hover_pressed"]:
		chip.add_theme_stylebox_override(state, style)
	for color_name: String in ["font_color", "font_hover_color", "font_pressed_color", "font_hover_pressed_color"]:
		chip.add_theme_color_override(color_name, foreground)


func _apply_box(panel: Control, background: Color, border: Color) -> void:
	var box := panel.get_theme_stylebox("panel").duplicate() as StyleBoxFlat
	if box == null:
		return
	box.bg_color = background
	box.border_color = border
	box.set_border_width_all(1 if border.a > 0.0 else 0)
	panel.add_theme_stylebox_override("panel", box)


func _tinted_box(source: StyleBox, background: Color) -> StyleBoxFlat:
	var box: StyleBoxFlat = null
	if source != null:
		box = source.duplicate() as StyleBoxFlat
	if box == null:
		box = StyleBoxFlat.new()
	box.bg_color = background
	return box


func _copy_visible() -> void:
	if input_service.copy_text(_format_copy_text()) == OK:
		_present_toast("已复制当前显示的日志。", ToastOverlay.KIND_SUCCESS)
	else:
		ErrorDialog.present(self, "复制失败，请检查系统剪贴板。")


func _present_toast(message: String, kind: String, seconds: float = ToastOverlay.DEFAULT_SECONDS) -> void:
	var _unused_toast: Control = ToastOverlay.present_in(self, message, kind, seconds, _ui_style)


func _format_copy_text() -> String:
	var lines: Array[String] = []
	for entry in _visible_entries:
		var category := str(entry.get("category", DEFAULT_CATEGORY))
		var cat := str(Schema.CATEGORY_LABELS.get(category, category))
		lines.append("%s [%s] [%s] [%s] %s · %s %s" % [
			entry.get("time", ""), entry.get("level", ""), cat,
			entry.get("module", ""), entry.get("message", ""), entry.get("event", ""),
			JSON.stringify(entry)
		])
	return "\n".join(lines)


func _on_export_selected(target: LogExportTarget) -> void:
	if target == null:
		ErrorDialog.present(self, "文件选择器没有返回有效的导出目标。")
		return
	var error: Error = target.export_log(_logger, _export_id)
	if error == OK:
		_present_toast("完整诊断包已导出。", ToastOverlay.KIND_SUCCESS)
	else:
		ErrorDialog.present(self, "导出失败：目标文件已存在或不可写，请换一个路径。")


func _on_export_failed(_code: String) -> void:
	ErrorDialog.present(self, "文件选择器暂时不可用，无法选择导出路径。")


func _bind_diagnostic_controls() -> void:
	_debug_label = %DebugLabel
	_debug_toggle = %DebugToggle
	_clear_history_btn = %ClearHistoryButton
	_clear_history_dialog = %ClearHistoryDialog
	_debug_toggle.toggled.connect(_on_debug_toggled)
	_clear_history_btn.pressed.connect(_on_clear_history_pressed)
	if not _clear_history_dialog.confirmed.is_connected(_on_clear_history_confirmed):
		_clear_history_dialog.confirmed.connect(_on_clear_history_confirmed)
	_sync_debug_toggle()


func _on_clear_history_pressed() -> void:
	_clear_history_dialog.popup_centered()


func _sync_debug_toggle() -> void:
	if _debug_toggle == null or _logger == null:
		return
	_debug_toggle.set_pressed_no_signal(_logger.is_debug_enabled())


func _on_debug_toggled(is_enabled: bool) -> void:
	if _logger == null:
		return
	_logger.set_debug_enabled(is_enabled)
	_present_toast(
		"已开启调试日志。" if is_enabled else "已关闭调试日志。",
		ToastOverlay.KIND_INFO,
	)


func _on_clear_history_confirmed() -> void:
	if _logger == null:
		return
	var outcome: Dictionary = _logger.clear_history_runs()
	if bool(outcome.get("ok", false)):
		_present_toast(
			"已清理 %d 次历史日志。" % int(outcome.get("removed_runs", 0)),
			ToastOverlay.KIND_SUCCESS,
		)
		open()
	else:
		ErrorDialog.present(self, "部分历史日志清理失败，请稍后重试。")


func _format_run_label(run: Dictionary) -> String:
	var stamp := str(run.get("started", "")).replace("T", " ").trim_suffix("Z")
	if str(run.get("id", "")) == _logger.get_run_id():
		return "本次启动 · " + stamp
	if not bool(run.get("closed", true)):
		return ("%s · 运行中" if bool(run.get("active", false)) else "%s · 未正常结束") % stamp
	return stamp


func _refresh() -> void:
	_clear_rows()
	var entries: Array[Dictionary] = _logger.read_entries(_selected)
	_total_count = entries.size()
	_count_levels(entries)
	var matching: Array[Dictionary] = []
	for entry: Dictionary in entries:
		if _matches(entry):
			matching.append(entry)
	_matched_count = matching.size()
	_is_truncated = _matched_count > MAX_RENDER_ENTRIES
	var first_index := _matched_count - MAX_RENDER_ENTRIES if _is_truncated else 0
	for index in range(first_index, _matched_count):
		_visible_entries.append(matching[index])
	for entry: Dictionary in _visible_entries:
		_add_row(entry)
	_rendered_count = _log_rows.get_child_count()
	_update_summary()
	_announce_incomplete()
	if _follow.button_pressed:
		_scroll_to_bottom.call_deferred()


func _clear_rows() -> void:
	_visible_entries.clear()
	for child in _log_rows.get_children():
		_log_rows.remove_child(child)
		child.queue_free()


func _count_levels(entries: Array[Dictionary]) -> void:
	_level_counts.clear()
	for level in Schema.LEVELS:
		_level_counts[level] = 0
	for entry: Dictionary in entries:
		var lvl := str(entry.get("level", "INFO"))
		_level_counts[lvl] = int(_level_counts.get(lvl, 0)) + 1
	_sync_level_chips()


func _sync_level_chips() -> void:
	%ChipInfo.text = "INFO %d" % int(_level_counts.get("INFO", 0))
	%ChipWarn.text = "WARN %d" % int(_level_counts.get("WARN", 0))
	%ChipError.text = "ERROR %d" % int(_level_counts.get("ERROR", 0))
	%ChipDebug.text = "DEBUG %d" % int(_level_counts.get("DEBUG", 0))


func _on_entry_added(entry: Dictionary) -> void:
	if not visible or _selected != _logger.get_run_id():
		return
	_total_count += 1
	var lvl := str(entry.get("level", "INFO"))
	_level_counts[lvl] = int(_level_counts.get(lvl, 0)) + 1
	_sync_level_chips()
	if _matches(entry):
		_matched_count += 1
		if _log_rows.get_child_count() >= MAX_RENDER_ENTRIES:
			var first := _log_rows.get_child(0)
			_log_rows.remove_child(first)
			first.queue_free()
			if not _visible_entries.is_empty():
				_visible_entries.remove_at(0)
			_is_truncated = true
		_visible_entries.append(entry)
		_add_row(entry)
		_rendered_count = _log_rows.get_child_count()
		_is_truncated = _matched_count > MAX_RENDER_ENTRIES
		if _follow.button_pressed:
			_scroll_to_bottom.call_deferred()
	_update_summary()


func _add_row(entry: Dictionary) -> void:
	var row := LOG_ROW_SCENE.instantiate() as LogRow
	row.set_dark(_is_dark)
	row.setup(entry, _mono_font)
	_log_rows.add_child(row)


func _scroll_to_bottom() -> void:
	if not is_inside_tree():
		return
	var bar := _log_scroll.get_v_scroll_bar()
	_log_scroll.scroll_vertical = maxi(0, int(bar.max_value))


func _update_summary() -> void:
	var text := "共 %d 条 · 匹配 %d 条 · 显示 %d 条" % [_total_count, _matched_count, _rendered_count]
	if _is_truncated:
		text += "（仅显示最新 %d 条）" % MAX_RENDER_ENTRIES
	_status.text = text
	var dropped := _drop_counts()
	var d_limit := int(dropped.get("limit", 0))
	var d_fallback := int(dropped.get("fallback", 0))
	var d_debug := int(dropped.get("debug", 0))
	var d_total := d_limit + d_fallback + d_debug
	_dropped.text = "有 %d 条日志未能保留" % d_total
	_dropped.tooltip_text = "容量限制 %d / 磁盘回退 %d / 调试级别 %d" % [d_limit, d_fallback, d_debug]


func _drop_counts() -> Dictionary:
	if _selected == _logger.get_run_id():
		var stats: Dictionary = _logger.get_stats()
		return {
			"limit": int(stats.get("dropped_limit", 0)),
			"debug": int(stats.get("dropped_debug", 0)),
			"fallback": int(stats.get("dropped_fallback", 0)),
		}
	for run: Dictionary in _logger.list_runs():
		if str(run.get("id", "")) == _selected:
			return {
				"limit": int(run.get("dropped_limit", 0)),
				"debug": int(run.get("dropped_debug", 0)),
				"fallback": int(run.get("dropped_fallback", 0)),
			}
	return {}


func _announce_incomplete() -> void:
	if bool(_incomplete_announced_run_ids.get(_selected, false)):
		return
	for run: Dictionary in _logger.list_runs():
		if str(run.get("id", "")) == _selected and not bool(run.get("complete", true)):
			_incomplete_announced_run_ids[_selected] = true
			ErrorDialog.present(self, "归档可能不完整，当前窗口仍可查看本次记录。")
			return


func _matches(entry: Dictionary) -> bool:
	var lvl := str(entry.get("level", "INFO"))
	if not bool(_level_enabled.get(lvl, true)):
		return false
	return _filters_match(entry) and _search_matches(entry)


func _filters_match(entry: Dictionary) -> bool:
	return _selected_matches(_category, entry.get("category", DEFAULT_CATEGORY)) \
		and _selected_matches(_module, entry.get("module", "")) \
		and _selected_matches(_origin, entry.get("origin", "unknown"))


func _selected_matches(control: UnifiedDropdown, value: Variant) -> bool:
	var selected := control.get_selected_id()
	return selected == FILTER_ALL or value == selected


func _search_matches(entry: Dictionary) -> bool:
	var needle := _search.text.strip_edges().to_lower()
	if needle.is_empty():
		return true
	var haystack := "%s %s %s %s %s %s %s" % [
		entry.get("event", ""), entry.get("message", ""), entry.get("detail", ""),
		entry.get("code", ""), entry.get("module", ""), entry.get("category", ""), entry.get("trace_id", ""),
	]
	var data: Variant = entry.get("data", {})
	if data is Dictionary:
		haystack += " " + JSON.stringify(data)
	return haystack.to_lower().contains(needle)
