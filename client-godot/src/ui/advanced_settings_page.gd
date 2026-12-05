extends "res://src/ui/settings_page_base.gd"
## 高级与诊断设置页：运行时调试日志、清理历史日志、弱网超时策略、分页与动态保留、恢复全部默认。

signal open_logs_requested
signal reset_all_requested

const SegmentedControl = preload("res://src/ui/segmented_control.gd")
const ToggleSwitch = preload("res://src/ui/toggle_switch.gd")
const DecisionDialog = preload("res://src/ui/decision_dialog.gd")
const ToastOverlay = preload("res://src/ui/toast_overlay.gd")
const ErrorDialog = preload("res://src/ui/error_dialog.gd")
const ClientLog = preload("res://src/logging/client_log.gd")
const Defaults = preload("res://src/network/network_defaults.gd")
const DataTransferPage = preload("res://src/ui/data_transfer_page.gd")
const DataTransferController = preload("res://src/session/data_transfer_controller.gd")
const PREF_KEYS: Array[String] = [
	"debug_log_enabled", "network_timeout_profile", "history_page_size", "dynamics_retention_days",
	"avatar_mouse_bounce",
]

var _log: ClientLog
var _debug_toggle: ToggleSwitch
var _bounce_toggle: ToggleSwitch
var _log_stats_label: Label
var _timeout_seg: SegmentedControl
var _page_size_seg: SegmentedControl
var _retention_seg: SegmentedControl
var _clear_logs_dialog: DecisionDialog
var _reset_all_dialog: DecisionDialog
var _pending_palette: Dictionary = {}
var _pending_is_dark := false
var _has_pending_palette := false
var _transfer_controller: DataTransferController
var _transfer_session_provider: Callable = Callable()

@onready var _transfer_page: DataTransferPage = %DataTransferPage


func setup(preferences: ClientPreferences, log_service: ClientLog = null) -> void:
	_log = log_service
	configure_preferences(preferences)
	if is_node_ready():
		refresh_log_stats()


func setup_transfer(controller: DataTransferController, session_provider: Callable = Callable()) -> void:
	_transfer_controller = controller
	_transfer_session_provider = session_provider
	if is_node_ready() and _transfer_page != null:
		_transfer_page.setup_transfer(_transfer_controller, _transfer_session_provider)


func refresh_transfer_session() -> void:
	if not is_node_ready() or _transfer_page == null:
		return
	_transfer_page.refresh_session()


func get_transfer_page() -> DataTransferPage:
	if not is_node_ready() or _transfer_page == null:
		return null
	return _transfer_page


func refresh_log_stats() -> void:
	if _log_stats_label == null:
		return
	if _log == null:
		_log_stats_label.text = "日志服务暂不可用"
		return
	var stats := _log.get_storage_stats(false)
	_log_stats_label.text = "已用 %s（%d 次启动）· 上限 %s / %d 条 / %d 次启动" % [
		ClientLog.format_storage_bytes(int(stats.get("bytes", 0))), int(stats.get("run_count", 0)),
		ClientLog.format_storage_bytes(int(stats.get("max_bytes", 0))),
		int(stats.get("max_entries", 0)), int(stats.get("max_runs", 0)),
	]


func set_ui_style(style: UiStyleController) -> void:
	super.set_ui_style(style)
	if _transfer_page != null:
		_transfer_page.set_ui_style(style)


func apply_theme_palette(palette: Dictionary, is_dark: bool) -> void:
	super.apply_theme_palette(palette, is_dark)
	_pending_palette = palette.duplicate(true)
	_pending_is_dark = is_dark
	_has_pending_palette = true
	if not _has_built_ui:
		return
	var deep: Color = _get_palette_color(palette, "deep")
	for seg: SegmentedControl in [_timeout_seg, _page_size_seg, _retention_seg]:
		seg.apply_palette(deep, is_dark)
	if _transfer_page != null:
		_transfer_page.apply_theme_palette(palette, is_dark)


func get_page_section() -> String:
	return "advanced"


func get_page_title() -> String:
	return "高级"


func get_preference_keys() -> Array[String]:
	return PREF_KEYS


func _build_ui() -> void:
	_debug_toggle = %DebugLogToggle
	_log_stats_label = %LogStatsLabel
	_bounce_toggle = %MouseBounceToggle
	_timeout_seg = %TimeoutProfileSegmented
	_page_size_seg = %HistoryPageSizeSegmented
	_retention_seg = %DynamicsRetentionSegmented
	_clear_logs_dialog = %ClearLogsDialog
	_reset_all_dialog = %ResetAllDialog
	var open_logs_btn: Button = %OpenLogsButton
	var clear_logs_btn: Button = %ClearHistoryLogsButton
	var reset_all_btn: Button = %ResetAllButton
	_timeout_seg.set_items(
		_make_options("network_timeout_profile", {Defaults.PROFILE_STANDARD: "标准", Defaults.PROFILE_WEAK: "弱网宽容"})
	)
	_page_size_seg.set_items(_make_options("history_page_size", {}, " 条"))
	_retention_seg.set_items(_make_options("dynamics_retention_days", {}, " 天"))
	_debug_toggle.toggled.connect(func(is_on: bool) -> void: _set_draft("debug_log_enabled", is_on))
	open_logs_btn.pressed.connect(func() -> void: open_logs_requested.emit())
	clear_logs_btn.pressed.connect(func() -> void: _clear_logs_dialog.popup_centered())
	_bounce_toggle.toggled.connect(func(is_on: bool) -> void: _set_draft("avatar_mouse_bounce", is_on))
	_timeout_seg.segment_selected.connect(func(id: Variant) -> void: _set_draft("network_timeout_profile", id))
	_page_size_seg.segment_selected.connect(func(v: Variant) -> void: _set_draft("history_page_size", int(v)))
	_retention_seg.segment_selected.connect(func(v: Variant) -> void: _set_draft("dynamics_retention_days", int(v)))
	reset_all_btn.pressed.connect(func() -> void: _reset_all_dialog.popup_centered())
	_clear_logs_dialog.confirmed.connect(_on_clear_logs_confirmed)
	_reset_all_dialog.confirmed.connect(func() -> void: reset_all_requested.emit())


func _sync_controls() -> void:
	_debug_toggle.set_pressed_no_signal(bool(_get_draft_value("debug_log_enabled")))
	_bounce_toggle.set_pressed_no_signal(bool(_get_draft_value("avatar_mouse_bounce")))
	_timeout_seg.set_selected_id(
		str(_get_draft_value("network_timeout_profile"))
	)
	_page_size_seg.set_selected_id(int(_get_draft_value("history_page_size")))
	_retention_seg.set_selected_id(int(_get_draft_value("dynamics_retention_days")))


func _on_clear_logs_confirmed() -> void:
	if _log == null:
		return
	var outcome := _log.clear_history_runs()
	refresh_log_stats()
	if bool(outcome.get("ok", false)):
		ToastOverlay.present_in(
			self, "已清理 %d 次历史启动日志。" % int(outcome.get("removed_runs", 0)),
			ToastOverlay.KIND_SUCCESS, ToastOverlay.DEFAULT_SECONDS, _ui_style
		)
	else:
		ErrorDialog.present(self, "部分历史日志未能清理，请稍后重试。")


func _after_build_ui() -> void:
	refresh_log_stats()
	if _transfer_controller != null:
		_transfer_page.setup_transfer(_transfer_controller, _transfer_session_provider)
	if _has_pending_palette and _ui_style == null:
		apply_theme_palette(_pending_palette, _pending_is_dark)
