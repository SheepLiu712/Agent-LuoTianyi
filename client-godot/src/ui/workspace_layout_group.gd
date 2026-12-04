extends HBoxContainer
## Visual workspace layout selector cards matching mockup (.lays): avatar left / avatar right / focus chat.

const ClientPreferences = preload("res://src/application/client_preferences.gd")
const Tokens = preload("res://src/ui/design_tokens.gd")
const DEFAULT_LAYOUT_ID := ClientPreferences.WORKSPACE_AVATAR_LEFT
const LAYOUT_IDS: PackedStringArray = [
	ClientPreferences.WORKSPACE_AVATAR_LEFT,
	ClientPreferences.WORKSPACE_AVATAR_RIGHT,
	ClientPreferences.WORKSPACE_FOCUS_CHAT,
]
const LAYOUT_DEFS: Array[Dictionary] = [
	{
		"id": ClientPreferences.WORKSPACE_AVATAR_LEFT,
		"label": "角色在左（默认）",
		"order": ["nav", "avatar", "chat"],
	},
	{
		"id": ClientPreferences.WORKSPACE_AVATAR_RIGHT,
		"label": "角色在右",
		"order": ["nav", "chat", "avatar"],
	},
	{
		"id": ClientPreferences.WORKSPACE_FOCUS_CHAT,
		"label": "专注聊天",
		"order": ["nav", "chat"],
	},
]
const CARD_HEIGHT := 102.0
const CARD_PADDING := 8
const CARD_GAP := 6
const WIREFRAME_HEIGHT := 62.0
const WIREFRAME_PADDING := 5
const WIREFRAME_GAP := 4
const WIREFRAME_RADIUS := 6
const BLOCK_RADIUS := 3
const AVATAR_STRETCH_RATIO := 0.52
const CARD_RADIUS := 8
const HOVER_ALPHA := 0.0

signal layout_selected(layout_id: String)

class LayoutCardEntry:
	var id: String
	var button: Button
	var label: Label

	func _init(entry_id: String, entry_button: Button, entry_label: Label) -> void:
		id = entry_id
		button = entry_button
		label = entry_label

var _cards: Array[LayoutCardEntry] = []
var _selected_id := DEFAULT_LAYOUT_ID
var _accent := Tokens.ACCENT
var _accent_deep := Tokens.ACCENT_DEEP
var _accent_soft := Tokens.ACCENT_SOFT
var _is_dark := false


func _init() -> void:
	add_theme_constant_override("separation", 12)
	size_flags_horizontal = Control.SIZE_EXPAND_FILL
	_build_cards()
	_refresh()


func _build_cards() -> void:
	for item: Dictionary in LAYOUT_DEFS:
		_add_layout_card(item)


func _add_layout_card(item: Dictionary) -> void:
	var id: String = str(item.get("id", ""))
	var btn := Button.new()
	btn.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	btn.custom_minimum_size = Vector2(0, CARD_HEIGHT)
	btn.mouse_default_cursor_shape = Control.CURSOR_POINTING_HAND
	btn.pressed.connect(func() -> void: _on_card_pressed(id))
	var pad := MarginContainer.new()
	pad.mouse_filter = Control.MOUSE_FILTER_IGNORE
	pad.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	pad.add_theme_constant_override("margin_left", CARD_PADDING)
	pad.add_theme_constant_override("margin_right", CARD_PADDING)
	pad.add_theme_constant_override("margin_top", CARD_PADDING)
	pad.add_theme_constant_override("margin_bottom", CARD_PADDING)
	btn.add_child(pad)
	var col := VBoxContainer.new()
	col.mouse_filter = Control.MOUSE_FILTER_IGNORE
	col.add_theme_constant_override("separation", CARD_GAP)
	pad.add_child(col)
	var order: Array[String] = []
	for part: Variant in item.get("order", []):
		order.append(str(part))
	var preview := _build_wireframe(order)
	col.add_child(preview)
	var lbl := Label.new()
	lbl.text = str(item.get("label", ""))
	lbl.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	lbl.add_theme_font_size_override("font_size", 12)
	col.add_child(lbl)
	add_child(btn)
	_cards.append(LayoutCardEntry.new(id, btn, lbl))


func _build_wireframe(order: Array[String]) -> PanelContainer:
	var frame := PanelContainer.new()
	frame.custom_minimum_size = Vector2(0, WIREFRAME_HEIGHT)
	frame.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	frame.mouse_filter = Control.MOUSE_FILTER_IGNORE
	var fbox := StyleBoxFlat.new()
	fbox.bg_color = Tokens.NIGHT_CHAT if _is_dark else Tokens.WINDOW_BG_FLAT
	var yellow := not _is_dark and _accent_deep.is_equal_approx(Color("6e5c00"))
	fbox.set_border_width_all(0 if _is_dark else 1)
	fbox.border_color = Color(0, 0, 0, 0) if _is_dark else (_accent_deep if yellow else Tokens.BORDER_FLAT)
	fbox.set_corner_radius_all(WIREFRAME_RADIUS)
	fbox.set_content_margin_all(WIREFRAME_PADDING)
	frame.add_theme_stylebox_override("panel", fbox)
	var row := HBoxContainer.new()
	row.mouse_filter = Control.MOUSE_FILTER_IGNORE
	row.add_theme_constant_override("separation", WIREFRAME_GAP)
	frame.add_child(row)
	for part in order:
		row.add_child(_wireframe_block(str(part)))
	return frame


func _wireframe_block(part: String) -> Panel:
	var panel := Panel.new()
	panel.mouse_filter = Control.MOUSE_FILTER_IGNORE
	panel.size_flags_vertical = Control.SIZE_EXPAND_FILL
	var style := StyleBoxFlat.new()
	style.set_corner_radius_all(BLOCK_RADIUS)
	if part == "nav":
		panel.custom_minimum_size.x = 10
		style.bg_color = Tokens.NIGHT_BORDER if _is_dark else Tokens.BORDER_FLAT
	elif part == "avatar":
		panel.size_flags_horizontal = Control.SIZE_EXPAND_FILL
		panel.size_flags_stretch_ratio = AVATAR_STRETCH_RATIO
		style.bg_color = Tokens.ACCENT
	else:
		panel.size_flags_horizontal = Control.SIZE_EXPAND_FILL
		panel.size_flags_stretch_ratio = 1.0
		style.bg_color = Tokens.NIGHT_SURFACE if _is_dark else Tokens.SURFACE_WHITE
		style.set_border_width_all(0 if _is_dark else 1)
		style.border_color = (
			Color(0, 0, 0, 0) if _is_dark
			else (_accent_deep if not _is_dark and _accent_deep.is_equal_approx(Color("6e5c00")) else Tokens.BORDER_FLAT)
		)
	panel.add_theme_stylebox_override("panel", style)
	return panel


func set_selected_id(id: String) -> void:
	_selected_id = id
	_refresh()


func get_selected_id() -> String:
	return _selected_id


func apply_palette(accent: Color, deep: Color, soft: Color, is_dark: bool) -> void:
	_accent = accent
	_accent_deep = deep
	_accent_soft = soft
	_is_dark = is_dark
	_refresh()


func _on_card_pressed(id: String) -> void:
	if _selected_id == id:
		return
	_selected_id = id
	_refresh()
	layout_selected.emit(id)


func _refresh() -> void:
	for entry in _cards:
		var is_active: bool = entry.id == _selected_id
		var normal := _card_style(is_active, false)
		var hover := _card_style(is_active, true)
		var btn: Button = entry.button
		btn.add_theme_stylebox_override("normal", normal)
		btn.add_theme_stylebox_override("hover", hover)
		btn.add_theme_stylebox_override("pressed", normal)
		var ink := (_accent.lightened(0.2) if _is_dark else _accent_deep) if is_active else (
			Tokens.CONTROL_INK_DARK if _is_dark else Tokens.CONTROL_INK
		)
		entry.label.add_theme_color_override("font_color", ink)


func _card_style(is_active: bool, is_hovered: bool) -> StyleBoxFlat:
	var box := StyleBoxFlat.new()
	box.set_corner_radius_all(CARD_RADIUS)
	var yellow := not _is_dark and _accent_deep.is_equal_approx(Color("6e5c00"))
	box.set_border_width_all(0 if _is_dark else 1)
	if is_active:
		box.bg_color = Color(_accent_deep.r, _accent_deep.g, _accent_deep.b, 0.22) if _is_dark else _accent_soft
		box.border_color = Color(0, 0, 0, 0) if _is_dark else (_accent_deep if yellow else _accent)
	else:
		box.bg_color = (
			Tokens.CONTROL_ACTIVE_BG_DARK if is_hovered else Color(0, 0, 0, HOVER_ALPHA)
		) if _is_dark else (
			Tokens.WINDOW_BG_FLAT if is_hovered else Color(0, 0, 0, HOVER_ALPHA)
		)
		box.border_color = Tokens.CONTROL_BORDER_DARK if (_is_dark and is_hovered) else Color(0, 0, 0, HOVER_ALPHA)
	return box
