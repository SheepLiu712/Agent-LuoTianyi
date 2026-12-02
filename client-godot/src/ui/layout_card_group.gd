extends HBoxContainer
## Visual workspace layout selector cards matching mockup (.lays): avatar left / avatar right / focus chat.

signal selected(id: String)

var _cards: Array[Dictionary] = []
var _selected_id := "avatar_left"
var _accent := Color("66ccff")
var _accent_deep := Color("1278ad")
var _accent_soft := Color("e6f6ff")
var _dark := false


func _init() -> void:
	add_theme_constant_override("separation", 12)
	size_flags_horizontal = Control.SIZE_EXPAND_FILL
	_build_cards()
	_refresh()


func _build_cards() -> void:
	var defs := [
		{"id": "avatar_left", "label": "角色在左（默认）", "order": ["nav", "avatar", "chat"]},
		{"id": "avatar_right", "label": "角色在右", "order": ["nav", "chat", "avatar"]},
		{"id": "focus_chat", "label": "专注聊天", "order": ["nav", "chat"]},
	]
	for item in defs:
		_add_layout_card(item)


func _add_layout_card(item: Dictionary) -> void:
	var id: String = item.id
	var btn := Button.new()
	btn.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	btn.custom_minimum_size = Vector2(0, 102)
	btn.mouse_default_cursor_shape = Control.CURSOR_POINTING_HAND
	btn.pressed.connect(func(): _on_card_pressed(id))
	var pad := MarginContainer.new()
	pad.mouse_filter = Control.MOUSE_FILTER_IGNORE
	pad.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	pad.add_theme_constant_override("margin_left", 8)
	pad.add_theme_constant_override("margin_right", 8)
	pad.add_theme_constant_override("margin_top", 8)
	pad.add_theme_constant_override("margin_bottom", 8)
	btn.add_child(pad)
	var col := VBoxContainer.new()
	col.mouse_filter = Control.MOUSE_FILTER_IGNORE
	col.add_theme_constant_override("separation", 6)
	pad.add_child(col)
	var preview := _build_wireframe(item.order)
	col.add_child(preview)
	var lbl := Label.new()
	lbl.text = item.label
	lbl.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	lbl.add_theme_font_size_override("font_size", 12)
	col.add_child(lbl)
	add_child(btn)
	_cards.append({"id": id, "button": btn, "label": lbl, "preview": preview})


func _build_wireframe(order: Array) -> PanelContainer:
	var frame := PanelContainer.new()
	frame.custom_minimum_size = Vector2(0, 62)
	frame.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	frame.mouse_filter = Control.MOUSE_FILTER_IGNORE
	var fbox := StyleBoxFlat.new()
	fbox.bg_color = Color("f2f8fc")
	fbox.set_border_width_all(1)
	fbox.border_color = Color("dbe7f0")
	fbox.set_corner_radius_all(6)
	fbox.set_content_margin_all(5)
	frame.add_theme_stylebox_override("panel", fbox)
	var row := HBoxContainer.new()
	row.mouse_filter = Control.MOUSE_FILTER_IGNORE
	row.add_theme_constant_override("separation", 4)
	frame.add_child(row)
	for part in order:
		row.add_child(_wireframe_block(str(part)))
	return frame


func _wireframe_block(part: String) -> Panel:
	var panel := Panel.new()
	panel.mouse_filter = Control.MOUSE_FILTER_IGNORE
	panel.size_flags_vertical = Control.SIZE_EXPAND_FILL
	var style := StyleBoxFlat.new()
	style.set_corner_radius_all(3)
	if part == "nav":
		panel.custom_minimum_size.x = 10
		style.bg_color = Color("d6e6f0")
	elif part == "avatar":
		panel.size_flags_horizontal = Control.SIZE_EXPAND_FILL
		panel.size_flags_stretch_ratio = 0.52
		style.bg_color = Color("a2dbfc")
	else:
		panel.size_flags_horizontal = Control.SIZE_EXPAND_FILL
		panel.size_flags_stretch_ratio = 1.0
		style.bg_color = Color.WHITE
		style.set_border_width_all(1)
		style.border_color = Color("dbe7f0")
	panel.add_theme_stylebox_override("panel", style)
	return panel


func set_selected_id(id: String) -> void:
	_selected_id = id
	_refresh()


func get_selected_id() -> String:
	return _selected_id


func apply_palette(accent: Color, deep: Color, soft: Color, dark: bool) -> void:
	_accent = accent
	_accent_deep = deep
	_accent_soft = soft
	_dark = dark
	_refresh()


func _on_card_pressed(id: String) -> void:
	if _selected_id == id:
		return
	_selected_id = id
	_refresh()
	selected.emit(id)


func _refresh() -> void:
	for entry in _cards:
		var active: bool = entry.id == _selected_id
		var normal := _card_style(active, false)
		var hover := _card_style(active, true)
		var btn: Button = entry.button
		btn.add_theme_stylebox_override("normal", normal)
		btn.add_theme_stylebox_override("hover", hover)
		btn.add_theme_stylebox_override("pressed", normal)
		var ink := (Color("8cd8ff") if _dark else _accent_deep) if active else (Color("a8bcc9") if _dark else Color("3f5563"))
		entry.label.add_theme_color_override("font_color", ink)


func _card_style(active: bool, hovered: bool) -> StyleBoxFlat:
	var box := StyleBoxFlat.new()
	box.set_corner_radius_all(8)
	box.set_border_width_all(1)
	if active:
		box.bg_color = Color(_accent_deep.r, _accent_deep.g, _accent_deep.b, 0.22) if _dark else _accent_soft
		box.border_color = _accent
	else:
		box.bg_color = (Color("243442") if hovered else Color(0, 0, 0, 0)) if _dark else (Color("f3f9fd") if hovered else Color(0, 0, 0, 0))
		box.border_color = Color("3a4d5c") if (_dark and hovered) else Color(0, 0, 0, 0)
	return box
