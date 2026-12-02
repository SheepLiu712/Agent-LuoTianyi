extends VBoxContainer
## 高级与诊断设置页：运行时调试日志、清理历史日志、弱网超时策略、分页与动态保留、恢复全部默认。

signal dirty_changed
signal open_logs_requested
signal reset_all_requested

const Builder = preload("res://src/ui/setting_row_builder.gd")
const SegmentedControl = preload("res://src/ui/segmented_control.gd")
const ToggleSwitch = preload("res://src/ui/toggle_switch.gd")
const DECISION_SCENE = preload("res://scenes/ui/components/decision_dialog.tscn")
const UiMotion = preload("res://src/ui/ui_motion.gd")

const KEYS := [
	"debug_log_enabled", "network_timeout_profile",
	"history_page_size", "dynamics_retention_days",
]

var _prefs: RefCounted
var _log: RefCounted
var _ui_style: RefCounted
var _draft := {}
var _debug_toggle: ToggleSwitch
var _log_stats_label: Label
var _open_logs_btn: Button
var _clear_logs_btn: Button
var _timeout_seg: SegmentedControl
var _page_size_seg: SegmentedControl
var _retention_seg: SegmentedControl
var _reset_all_btn: Button
var _clear_logs_dialog: Window
var _reset_all_dialog: Window


func _ready() -> void:
	size_flags_horizontal = Control.SIZE_EXPAND_FILL
	add_theme_constant_override("separation", 12)
	_build_ui()
	_build_dialogs()
	UiMotion.bind_interactive_cursors(self)
	if _prefs != null:
		refresh_from_preferences()
	refresh_log_stats()


func setup(preferences: RefCounted, log_service: RefCounted = null) -> void:
	_prefs = preferences
	_log = log_service
	if is_node_ready():
		refresh_from_preferences()
		refresh_log_stats()


func set_ui_style(style: RefCounted) -> void:
	_ui_style = style
	if is_node_ready() and _ui_style != null and _ui_style.has_method("accent_palette"):
		apply_theme_palette(_ui_style.accent_palette(), _ui_style.is_dark())


func _build_ui() -> void:
	add_child(Builder.make_header("高级", "本机", "local", ""))
	add_child(Builder.make_warning_banner("这些选项用于排查问题，默认值适合大多数用户。"))
	_build_diag_card()
	_build_network_card()
	_build_retention_card()
	_build_reset_card()


func _build_diag_card() -> void:
	var card := Builder.make_card("诊断")
	add_child(card.card)
	_debug_toggle = ToggleSwitch.new()
	_debug_toggle.toggled.connect(func(on): _set_draft("debug_log_enabled", on))
	Builder.add_row(card.body, "调试日志", "运行时即可开启，不再需要 --debug-log。日志可能包含请求摘要，分享前请先检查", [_debug_toggle])
	_open_logs_btn = Button.new()
	_open_logs_btn.text = "打开日志窗口"
	_open_logs_btn.custom_minimum_size = Vector2(104, 32)
	_open_logs_btn.theme_type_variation = &"SettingsButton"
	_open_logs_btn.pressed.connect(func(): open_logs_requested.emit())
	_clear_logs_btn = Button.new()
	_clear_logs_btn.text = "清理历史日志"
	_clear_logs_btn.custom_minimum_size = Vector2(104, 32)
	_clear_logs_btn.theme_type_variation = &"SettingsButton"
	_clear_logs_btn.pressed.connect(func(): _clear_logs_dialog.popup_centered())
	var row := Builder.add_row(card.body, "历史日志", "上限 8 MiB / 50000 条 / 50 次启动", [_open_logs_btn, _clear_logs_btn])
	_log_stats_label = _find_sub_label(row)


func _build_network_card() -> void:
	var card := Builder.make_card("网络")
	add_child(card.card)
	_timeout_seg = SegmentedControl.new()
	_timeout_seg.set_items([{"id": "standard", "label": "标准"}, {"id": "weak", "label": "弱网宽容"}])
	_timeout_seg.selected.connect(func(id): _set_draft("network_timeout_profile", id))
	Builder.add_row(card.body, "超时策略", "「弱网宽容」会延长请求和流式回复的等待时间", [_timeout_seg])


func _build_retention_card() -> void:
	var card := Builder.make_card("数据保留")
	add_child(card.card)
	_page_size_seg = SegmentedControl.new()
	_page_size_seg.set_items([{"id": 30, "label": "30 条"}, {"id": 50, "label": "50 条"}])
	_page_size_seg.selected.connect(func(v): _set_draft("history_page_size", int(v)))
	Builder.add_row(card.body, "每次加载的历史消息", "", [_page_size_seg])
	_retention_seg = SegmentedControl.new()
	_retention_seg.set_items([{"id": 30, "label": "30 天"}, {"id": 90, "label": "90 天"}, {"id": 365, "label": "365 天"}])
	_retention_seg.selected.connect(func(v): _set_draft("dynamics_retention_days", int(v)))
	Builder.add_row(card.body, "本地动态保留", "", [_retention_seg])


func _build_reset_card() -> void:
	var card := Builder.make_card("", true)
	add_child(card.card)
	_reset_all_btn = Button.new()
	_reset_all_btn.text = "恢复默认"
	_reset_all_btn.custom_minimum_size = Vector2(92, 34)
	_reset_all_btn.theme_type_variation = &"SettingsDangerButton"
	_reset_all_btn.pressed.connect(func(): _reset_all_dialog.popup_centered())
	Builder.add_row(card.body, "恢复全部默认设置", "不影响账号、聊天记录和缓存文件", [_reset_all_btn])


func _build_dialogs() -> void:
	_clear_logs_dialog = DECISION_SCENE.instantiate()
	_clear_logs_dialog.title = "清理历史日志"
	_clear_logs_dialog.dialog_text = "删除过去已结束启动留下的历史日志？本次运行的日志会保留。"
	_clear_logs_dialog.ok_button_text = "清理"
	_clear_logs_dialog.cancel_button_text = "取消"
	_clear_logs_dialog.destructive_action = true
	_clear_logs_dialog.confirmed.connect(_on_clear_logs_confirmed)
	add_child(_clear_logs_dialog)
	_reset_all_dialog = DECISION_SCENE.instantiate()
	_reset_all_dialog.title = "恢复全部默认设置"
	_reset_all_dialog.dialog_text = "将所有本机个性化与高级设置恢复为默认值？\n\n账号信息、聊天记录与媒体缓存不会被删除。"
	_reset_all_dialog.ok_button_text = "恢复默认"
	_reset_all_dialog.cancel_button_text = "取消"
	_reset_all_dialog.destructive_action = true
	_reset_all_dialog.confirmed.connect(func(): reset_all_requested.emit())
	add_child(_reset_all_dialog)


func refresh_from_preferences() -> void:
	if _prefs == null:
		return
	_draft.clear()
	for key in KEYS:
		_draft[key] = _prefs.get_value(key)
	_sync_controls()


func refresh_log_stats() -> void:
	if _log_stats_label == null:
		return
	if _log == null or not _log.has_method("get_storage_stats"):
		_log_stats_label.text = "上限 8 MiB / 50000 条 / 50 次启动"
		return
	var stats: Dictionary = _log.get_storage_stats()
	var used_str := _format_bytes(int(stats.get("bytes", 0)))
	var runs := int(stats.get("run_count", 0))
	_log_stats_label.text = "已用 %s（%d 次启动）· 上限 8 MiB / 50000 条 / 50 次启动" % [used_str, runs]


func _sync_controls() -> void:
	_debug_toggle.set_pressed_no_signal(bool(_draft.get("debug_log_enabled", false)))
	_timeout_seg.set_selected_id(str(_draft.get("network_timeout_profile", "standard")))
	_page_size_seg.set_selected_id(int(_draft.get("history_page_size", 30)))
	_retention_seg.set_selected_id(int(_draft.get("dynamics_retention_days", 90)))


func _on_clear_logs_confirmed() -> void:
	if _log == null or not _log.has_method("clear_history_runs"):
		return
	var outcome: Dictionary = _log.clear_history_runs()
	refresh_log_stats()
	if _log_stats_label != null and bool(outcome.get("ok", false)):
		var removed := int(outcome.get("removed_runs", 0))
		if removed > 0:
			_log_stats_label.text = "已清理 %d 次历史启动日志 · %s" % [removed, _log_stats_label.text]


func _set_draft(key: String, value: Variant) -> void:
	_draft[key] = value
	dirty_changed.emit()


func is_dirty() -> bool:
	if _prefs == null or _draft.is_empty():
		return false
	for key in KEYS:
		if _draft.get(key) != _prefs.get_value(key):
			return true
	return false


func discard_changes() -> void:
	refresh_from_preferences()
	dirty_changed.emit()


func save_changes() -> Dictionary:
	if _prefs == null or not is_dirty():
		return {"ok": true, "results": []}
	var err: Error = _prefs.save_values(_draft)
	if err == OK:
		dirty_changed.emit()
	var res := {"section": "advanced", "id": "高级", "ok": err == OK, "code": "OK" if err == OK else "LOCAL_SAVE_FAILED"}
	if err != OK:
		res["message"] = "高级设置保存失败，请重试。"
	return {"ok": err == OK, "results": [res]}


func apply_theme_palette(palette: Dictionary, dark: bool) -> void:
	var deep: Color = palette.get("deep", Color("1278ad"))
	Builder.apply_dark_surfaces(self, dark)
	for seg in [_timeout_seg, _page_size_seg, _retention_seg]:
		seg.apply_palette(deep, dark)


static func _format_bytes(bytes: int) -> String:
	if bytes < 1024:
		return "%d B" % maxi(0, bytes)
	var kb := float(bytes) / 1024.0
	if kb < 1024.0:
		return "%.1f KiB" % kb
	return "%.2f MiB" % (kb / 1024.0)


static func _find_sub_label(node: Node) -> Label:
	for child in node.find_children("*", "Label", true, false):
		if child.has_meta("ps_muted_label"):
			return child as Label
	return null
