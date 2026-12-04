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
var _pending_palette: Dictionary = {}
var _pending_is_dark := false
var _has_pending_palette := false


func setup(preferences: ClientPreferences, reset_layout: Callable = Callable()) -> void:
	_reset_layout = reset_layout
	configure_preferences(preferences)
	if _reset_btn != null:
		_reset_btn.disabled = not _reset_layout.is_valid()


func apply_theme_palette(palette: Dictionary, is_dark: bool) -> void:
	_pending_palette = palette.duplicate(true)
	_pending_is_dark = is_dark
	_has_pending_palette = true
	if not _has_built_ui:
		return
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
	_layout_cards = %WorkspaceLayoutGroup
	_top_toggle = %AlwaysOnTopToggle
	_close_seg = %CloseActionSegmented
	_reset_btn = %ResetLayoutButton
	_scale_seg = %UiScaleSegmented
	_close_seg.set_items(_make_options("close_action", {"exit": "退出应用", "tray": "最小化到系统托盘"}))
	_scale_seg.set_items(_scale_options())
	_reset_btn.disabled = not _reset_layout.is_valid()
	_layout_cards.layout_selected.connect(
		func(id: String) -> void: _set_draft(ClientPreferences.KEY_WORKSPACE_LAYOUT, id)
	)
	_top_toggle.toggled.connect(func(is_on: bool) -> void: _set_draft("always_on_top", is_on))
	_close_seg.segment_selected.connect(func(id: Variant) -> void: _set_draft("close_action", id))
	_reset_btn.pressed.connect(_on_reset_layout)
	_scale_seg.segment_selected.connect(func(v: Variant) -> void: _set_draft("ui_scale", float(v)))


func _after_build_ui() -> void:
	if _has_pending_palette and _ui_style == null:
		apply_theme_palette(_pending_palette, _pending_is_dark)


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
