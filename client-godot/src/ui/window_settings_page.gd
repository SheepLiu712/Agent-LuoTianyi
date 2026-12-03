extends "res://src/ui/settings_page_base.gd"
## 窗口与布局设置页：工作区布局（角色左/右/专注）、窗口置顶、关闭行为、重置窗口布局、界面缩放。

signal layout_reset_completed

const SegmentedControl = preload("res://src/ui/segmented_control.gd")
const WorkspaceLayoutGroup = preload("res://src/ui/workspace_layout_group.gd")
const ToggleSwitch = preload("res://src/ui/toggle_switch.gd")
const PREF_KEYS: Array[String] = [
	ClientPreferences.KEY_WORKSPACE_LAYOUT, "always_on_top", "close_action", "ui_scale",
]

var _reset_layout: Callable
var _layout_cards: WorkspaceLayoutGroup
var _top_toggle: ToggleSwitch
var _close_seg: SegmentedControl
var _scale_seg: SegmentedControl
var _reset_btn: Button


func setup(preferences: ClientPreferences, reset_layout: Callable = Callable()) -> void:
	_reset_layout = reset_layout
	configure_preferences(preferences)
	if _reset_btn != null:
		_reset_btn.disabled = not _reset_layout.is_valid()


func apply_theme_palette(palette: Dictionary, is_dark: bool) -> void:
	var accent: Color = _get_palette_color(palette, "accent")
	var deep: Color = _get_palette_color(palette, "deep")
	var soft: Color = _get_palette_color(palette, "soft")
	SettingsUiFactory.apply_dark_surfaces(self, is_dark, palette)
	_layout_cards.apply_palette(accent, deep, soft, is_dark)
	_close_seg.apply_palette(deep, is_dark)
	_scale_seg.apply_palette(deep, is_dark)


func get_page_section() -> String:
	return "window"


func get_page_title() -> String:
	return "窗口与布局"


func get_preference_keys() -> Array[String]:
	return PREF_KEYS


func _build_ui() -> void:
	add_child(SettingsUiFactory.make_header("窗口与布局", "", SettingsUiFactory.BADGE_LOCAL, "工作区排布、窗口行为和缩放。"))
	_build_layout_card()
	_build_window_card()
	_build_scale_card()


func _build_layout_card() -> void:
	var card: SettingsUiFactory.CardParts = SettingsUiFactory.make_card("工作区布局")
	add_child(card.card)
	_layout_cards = WorkspaceLayoutGroup.new()
	_layout_cards.layout_selected.connect(func(id: String) -> void: _set_draft(ClientPreferences.KEY_WORKSPACE_LAYOUT, id))
	var wrap := MarginContainer.new()
	wrap.add_theme_constant_override("margin_left", 18)
	wrap.add_theme_constant_override("margin_right", 18)
	wrap.add_theme_constant_override("margin_top", 8)
	wrap.add_theme_constant_override("margin_bottom", 14)
	wrap.add_child(_layout_cards)
	card.body.add_child(wrap)


func _build_window_card() -> void:
	var card: SettingsUiFactory.CardParts = SettingsUiFactory.make_card("窗口")
	add_child(card.card)
	_top_toggle = ToggleSwitch.new()
	_top_toggle.toggled.connect(func(is_on: bool) -> void: _set_draft("always_on_top", is_on))
	SettingsUiFactory.add_row(card.body, "窗口置顶", "边工作边聊天时保持窗口在最上层", [_top_toggle])
	_close_seg = SegmentedControl.new()
	_close_seg.set_items(_make_options("close_action", {"exit": "退出应用", "tray": "最小化到系统托盘"}))
	_close_seg.segment_selected.connect(func(id: Variant) -> void: _set_draft("close_action", id))
	SettingsUiFactory.add_row(card.body, "关闭主窗口时", "", [_close_seg])
	_reset_btn = Button.new()
	_reset_btn.text = "重置窗口布局"
	_reset_btn.custom_minimum_size = Vector2(110, 32)
	_reset_btn.theme_type_variation = &"SettingsButton"
	_reset_btn.disabled = not _reset_layout.is_valid()
	_reset_btn.pressed.connect(_on_reset_layout)
	SettingsUiFactory.add_row(card.body, "窗口尺寸与分栏比例", "会自动记住。主界面和动态的分栏、输入框高度也会一起重置", [_reset_btn])


func _build_scale_card() -> void:
	var card: SettingsUiFactory.CardParts = SettingsUiFactory.make_card("缩放")
	add_child(card.card)
	_scale_seg = SegmentedControl.new()
	_scale_seg.set_items(_scale_options())
	_scale_seg.segment_selected.connect(func(v: Variant) -> void: _set_draft("ui_scale", float(v)))
	SettingsUiFactory.add_row(card.body, "界面缩放", "多显示器 DPI 不同时可以手动调整", [_scale_seg])


func _sync_controls() -> void:
	_layout_cards.set_selected_id(str(_get_draft_value(ClientPreferences.KEY_WORKSPACE_LAYOUT)))
	_top_toggle.set_pressed_no_signal(bool(_get_draft_value("always_on_top")))
	_close_seg.set_selected_id(str(_get_draft_value("close_action")))
	_scale_seg.set_selected_id(float(_get_draft_value("ui_scale")))


func _on_reset_layout() -> void:
	if _reset_layout.is_valid():
		_reset_layout.call()
		layout_reset_completed.emit()


func _scale_options() -> Array[Dictionary]:
	var options: Array[Dictionary] = []
	for scale: Variant in ClientPreferences.OPTIONS.get("ui_scale", []):
		var label := "跟随系统" if is_zero_approx(float(scale)) else "%d%%" % roundi(float(scale) * 100.0)
		options.append({"id": scale, "label": label})
	return options
