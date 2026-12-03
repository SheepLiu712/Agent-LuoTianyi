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
const DECISION_DIALOG_SCENE = preload("res://scenes/ui/components/decision_dialog.tscn")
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


func setup(preferences: ClientPreferences, log_service: ClientLog = null) -> void:
	_log = log_service
	configure_preferences(preferences)
	if is_node_ready():
		refresh_log_stats()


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


func apply_theme_palette(palette: Dictionary, is_dark: bool) -> void:
	var deep: Color = _get_palette_color(palette, "deep")
	SettingsUiFactory.apply_dark_surfaces(self, is_dark, palette)
	for seg: SegmentedControl in [_timeout_seg, _page_size_seg, _retention_seg]:
		seg.apply_palette(deep, is_dark)


func get_page_section() -> String:
	return "advanced"


func get_page_title() -> String:
	return "高级"


func get_preference_keys() -> Array[String]:
	return PREF_KEYS


func _build_ui() -> void:
	add_child(SettingsUiFactory.make_header("高级", "", SettingsUiFactory.BADGE_LOCAL, ""))
	_build_diag_card()
	_build_experimental_card()
	_build_network_card()
	_build_retention_card()
	_build_reset_card()


func _build_diag_card() -> void:
	var card: SettingsUiFactory.CardParts = SettingsUiFactory.make_card("诊断")
	add_child(card.card)
	_debug_toggle = ToggleSwitch.new()
	_debug_toggle.toggled.connect(func(is_on: bool) -> void: _set_draft("debug_log_enabled", is_on))
	SettingsUiFactory.add_row(card.body, "调试日志", "运行时即可开启，不再需要 --debug-log。日志可能包含请求摘要，分享前请先检查", [_debug_toggle])
	var open_logs_btn := Button.new()
	open_logs_btn.text = "打开日志窗口"
	open_logs_btn.custom_minimum_size = Vector2(104, 32)
	open_logs_btn.theme_type_variation = &"SettingsButton"
	open_logs_btn.pressed.connect(func() -> void: open_logs_requested.emit())
	var clear_logs_btn := Button.new()
	clear_logs_btn.text = "清理历史日志"
	clear_logs_btn.custom_minimum_size = Vector2(104, 32)
	clear_logs_btn.theme_type_variation = &"SettingsButton"
	clear_logs_btn.pressed.connect(func() -> void: _clear_logs_dialog.popup_centered())
	var row := SettingsUiFactory.add_row(card.body, "历史日志", "正在统计历史日志…", [open_logs_btn, clear_logs_btn])
	_log_stats_label = SettingsUiFactory.find_muted_label(row)


func _build_experimental_card() -> void:
	var card: SettingsUiFactory.CardParts = SettingsUiFactory.make_card("实验性")
	add_child(card.card)
	_bounce_toggle = ToggleSwitch.new()
	_bounce_toggle.toggled.connect(func(is_on: bool) -> void: _set_draft("avatar_mouse_bounce", is_on))
	SettingsUiFactory.add_row(
		card.body,
		"Q弹模式",
		"",
		[_bounce_toggle]
	)


func _build_network_card() -> void:
	var card: SettingsUiFactory.CardParts = SettingsUiFactory.make_card("网络")
	add_child(card.card)
	_timeout_seg = SegmentedControl.new()
	_timeout_seg.set_items(
		_make_options("network_timeout_profile", {Defaults.PROFILE_STANDARD: "标准", Defaults.PROFILE_WEAK: "弱网宽容"})
	)
	_timeout_seg.segment_selected.connect(func(id: Variant) -> void: _set_draft("network_timeout_profile", id))
	SettingsUiFactory.add_row(card.body, "超时策略", "「弱网宽容」会延长请求和流式回复的等待时间", [_timeout_seg])


func _build_retention_card() -> void:
	var card: SettingsUiFactory.CardParts = SettingsUiFactory.make_card("数据保留")
	add_child(card.card)
	_page_size_seg = SegmentedControl.new()
	_page_size_seg.set_items(_make_options("history_page_size", {}, " 条"))
	_page_size_seg.segment_selected.connect(func(v: Variant) -> void: _set_draft("history_page_size", int(v)))
	SettingsUiFactory.add_row(card.body, "每次加载的历史消息", "", [_page_size_seg])
	_retention_seg = SegmentedControl.new()
	_retention_seg.set_items(_make_options("dynamics_retention_days", {}, " 天"))
	_retention_seg.segment_selected.connect(func(v: Variant) -> void: _set_draft("dynamics_retention_days", int(v)))
	SettingsUiFactory.add_row(card.body, "本地动态保留", "", [_retention_seg])


func _build_reset_card() -> void:
	var card: SettingsUiFactory.CardParts = SettingsUiFactory.make_card("", true)
	add_child(card.card)
	var reset_all_btn := Button.new()
	reset_all_btn.text = "恢复默认"
	reset_all_btn.custom_minimum_size = Vector2(92, 34)
	reset_all_btn.theme_type_variation = &"SettingsDangerButton"
	reset_all_btn.pressed.connect(func() -> void: _reset_all_dialog.popup_centered())
	SettingsUiFactory.add_row(card.body, "恢复全部默认设置", "不影响账号、聊天记录和缓存文件", [reset_all_btn])


func _build_dialogs() -> void:
	_clear_logs_dialog = DECISION_DIALOG_SCENE.instantiate() as DecisionDialog
	_clear_logs_dialog.title = "清理历史日志"
	_clear_logs_dialog.dialog_text = "删除过去已结束启动留下的历史日志？本次运行的日志会保留。"
	_clear_logs_dialog.ok_button_text = "清理"
	_clear_logs_dialog.cancel_button_text = "取消"
	_clear_logs_dialog.should_show_save = false
	_clear_logs_dialog.is_destructive = true
	_clear_logs_dialog.confirmed.connect(_on_clear_logs_confirmed)
	add_child(_clear_logs_dialog)
	_reset_all_dialog = DECISION_DIALOG_SCENE.instantiate() as DecisionDialog
	_reset_all_dialog.title = "恢复全部默认设置"
	_reset_all_dialog.dialog_text = "将所有本机个性化与高级设置恢复为默认值？\n\n账号信息、聊天记录与媒体缓存不会被删除。"
	_reset_all_dialog.ok_button_text = "恢复默认"
	_reset_all_dialog.cancel_button_text = "取消"
	_reset_all_dialog.should_show_save = false
	_reset_all_dialog.is_destructive = true
	_reset_all_dialog.confirmed.connect(func() -> void: reset_all_requested.emit())
	add_child(_reset_all_dialog)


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
	_build_dialogs()
	refresh_log_stats()
