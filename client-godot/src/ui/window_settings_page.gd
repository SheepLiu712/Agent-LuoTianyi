extends VBoxContainer
## 窗口与布局设置页：工作区布局（角色左/右/专注）、窗口置顶、关闭行为、重置窗口布局、界面缩放。

signal dirty_changed
signal layout_reset_done

const Builder = preload("res://src/ui/setting_row_builder.gd")
const SegmentedControl = preload("res://src/ui/segmented_control.gd")
const LayoutCardGroup = preload("res://src/ui/layout_card_group.gd")
const ToggleSwitch = preload("res://src/ui/toggle_switch.gd")
const UiMotion = preload("res://src/ui/ui_motion.gd")

const KEYS := ["workspace_layout", "always_on_top", "close_action", "ui_scale"]

var _prefs: RefCounted
var _reset_layout: Callable
var _ui_style: RefCounted
var _draft := {}
var _layout_cards: LayoutCardGroup
var _top_toggle: ToggleSwitch
var _close_seg: SegmentedControl
var _scale_seg: SegmentedControl
var _reset_btn: Button
var _reset_hint: Label


func _ready() -> void:
	size_flags_horizontal = Control.SIZE_EXPAND_FILL
	add_theme_constant_override("separation", 12)
	_build_ui()
	UiMotion.bind_interactive_cursors(self)
	if _prefs != null:
		refresh_from_preferences()


func setup(preferences: RefCounted, reset_layout: Callable = Callable()) -> void:
	_prefs = preferences
	_reset_layout = reset_layout
	if is_node_ready():
		if _reset_btn != null:
			_reset_btn.disabled = not _reset_layout.is_valid()
		if _prefs != null:
			refresh_from_preferences()


func set_ui_style(style: RefCounted) -> void:
	_ui_style = style
	if is_node_ready() and _ui_style != null and _ui_style.has_method("accent_palette"):
		apply_theme_palette(_ui_style.accent_palette(), _ui_style.is_dark())


func _build_ui() -> void:
	add_child(Builder.make_header("窗口与布局", "本机", "local", "工作区排布、窗口行为和缩放。"))
	_build_layout_card()
	_build_window_card()
	_build_scale_card()


func _build_layout_card() -> void:
	var card := Builder.make_card("工作区布局")
	add_child(card.card)
	_layout_cards = LayoutCardGroup.new()
	_layout_cards.selected.connect(func(id): _set_draft("workspace_layout", id))
	var wrap := MarginContainer.new()
	wrap.add_theme_constant_override("margin_left", 18)
	wrap.add_theme_constant_override("margin_right", 18)
	wrap.add_theme_constant_override("margin_top", 8)
	wrap.add_theme_constant_override("margin_bottom", 14)
	wrap.add_child(_layout_cards)
	card.body.add_child(wrap)


func _build_window_card() -> void:
	var card := Builder.make_card("窗口")
	add_child(card.card)
	_top_toggle = ToggleSwitch.new()
	_top_toggle.toggled.connect(func(on): _set_draft("always_on_top", on))
	Builder.add_row(card.body, "窗口置顶", "边工作边聊天时保持窗口在最上层", [_top_toggle])
	_close_seg = SegmentedControl.new()
	_close_seg.set_items([{"id": "exit", "label": "退出应用"}, {"id": "tray", "label": "最小化到系统托盘"}])
	_close_seg.selected.connect(func(id): _set_draft("close_action", id))
	Builder.add_row(card.body, "关闭主窗口时", "", [_close_seg])
	_reset_btn = Button.new()
	_reset_btn.text = "重置窗口布局"
	_reset_btn.custom_minimum_size = Vector2(110, 32)
	_reset_btn.theme_type_variation = &"SettingsButton"
	_reset_btn.disabled = not _reset_layout.is_valid()
	_reset_btn.pressed.connect(_on_reset_layout)
	var row := Builder.add_row(card.body, "窗口尺寸与分栏比例", "会自动记住。主界面和动态的分栏、输入框高度也会一起重置", [_reset_btn])
	_reset_hint = _find_sub_label(row)


func _build_scale_card() -> void:
	var card := Builder.make_card("缩放")
	add_child(card.card)
	_scale_seg = SegmentedControl.new()
	_scale_seg.set_items([
		{"id": 0.0, "label": "跟随系统"},
		{"id": 0.85, "label": "85%"},
		{"id": 1.0, "label": "100%"},
		{"id": 1.25, "label": "125%"},
		{"id": 1.5, "label": "150%"},
	])
	_scale_seg.selected.connect(func(v): _set_draft("ui_scale", float(v)))
	Builder.add_row(card.body, "界面缩放", "多显示器 DPI 不同时可以手动调整", [_scale_seg])


func refresh_from_preferences() -> void:
	if _prefs == null:
		return
	_draft.clear()
	for key in KEYS:
		_draft[key] = _prefs.get_value(key)
	_sync_controls()


func _sync_controls() -> void:
	_layout_cards.set_selected_id(str(_draft.get("workspace_layout", "avatar_left")))
	_top_toggle.set_pressed_no_signal(bool(_draft.get("always_on_top", false)))
	_close_seg.set_selected_id(str(_draft.get("close_action", "exit")))
	_scale_seg.set_selected_id(float(_draft.get("ui_scale", 0.0)))


func _on_reset_layout() -> void:
	if _reset_layout.is_valid():
		_reset_layout.call()
		if _reset_hint != null:
			_reset_hint.text = "已恢复默认窗口尺寸、分栏比例与输入框高度。"
		layout_reset_done.emit()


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
	var res := {"section": "window", "id": "窗口与布局", "ok": err == OK, "code": "OK" if err == OK else "LOCAL_SAVE_FAILED"}
	if err != OK:
		res["message"] = "窗口与布局设置保存失败，请重试。"
	return {"ok": err == OK, "results": [res]}


func apply_theme_palette(palette: Dictionary, dark: bool) -> void:
	var accent: Color = palette.get("accent", Color("66ccff"))
	var deep: Color = palette.get("deep", Color("1278ad"))
	var soft: Color = palette.get("soft", Color("e6f6ff"))
	Builder.apply_dark_surfaces(self, dark)
	_layout_cards.apply_palette(accent, deep, soft, dark)
	_close_seg.apply_palette(deep, dark)
	_scale_seg.apply_palette(deep, dark)


static func _find_sub_label(node: Node) -> Label:
	for child in node.find_children("*", "Label", true, false):
		if child.has_meta("ps_muted_label"):
			return child as Label
	return null
