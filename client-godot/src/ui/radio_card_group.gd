extends HBoxContainer
## Radio card selector for shortcut options (Enter vs Ctrl+Enter) matching mockup (.rcards).

signal selected(id: String)

var _cards: Array[Dictionary] = []
var _selected_id := ""
var _accent := Color("66ccff")
var _accent_deep := Color("1278ad")
var _accent_soft := Color("e6f6ff")
var _dark := false


func _init() -> void:
	add_theme_constant_override("separation", 8)
	size_flags_vertical = Control.SIZE_SHRINK_CENTER


func set_options(options: Array) -> void:
	for entry in _cards:
		entry.button.queue_free()
	_cards.clear()
	for raw in options:
		if not raw is Dictionary:
			continue
		_add_card(raw)
	_refresh()


func _add_card(raw: Dictionary) -> void:
	var id := str(raw.get("id", ""))
	var btn := Button.new()
	btn.flat = false
	btn.mouse_default_cursor_shape = Control.CURSOR_POINTING_HAND
	btn.custom_minimum_size = Vector2(158, 56)
	btn.pressed.connect(func(): _on_card_pressed(id))
	var pad := MarginContainer.new()
	pad.mouse_filter = Control.MOUSE_FILTER_IGNORE
	pad.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	pad.add_theme_constant_override("margin_left", 12)
	pad.add_theme_constant_override("margin_right", 12)
	pad.add_theme_constant_override("margin_top", 8)
	pad.add_theme_constant_override("margin_bottom", 8)
	btn.add_child(pad)
	var row := HBoxContainer.new()
	row.mouse_filter = Control.MOUSE_FILTER_IGNORE
	row.add_theme_constant_override("separation", 8)
	pad.add_child(row)
	var dot := Panel.new()
	dot.custom_minimum_size = Vector2(14, 14)
	dot.size_flags_vertical = Control.SIZE_SHRINK_BEGIN
	dot.mouse_filter = Control.MOUSE_FILTER_IGNORE
	var dot_wrap := MarginContainer.new()
	dot_wrap.mouse_filter = Control.MOUSE_FILTER_IGNORE
	dot_wrap.add_theme_constant_override("margin_top", 3)
	dot_wrap.add_child(dot)
	row.add_child(dot_wrap)
	var col := VBoxContainer.new()
	col.mouse_filter = Control.MOUSE_FILTER_IGNORE
	col.add_theme_constant_override("separation", 2)
	row.add_child(col)
	var primary := Label.new()
	primary.text = str(raw.get("title", ""))
	primary.add_theme_font_size_override("font_size", 12)
	col.add_child(primary)
	var secondary := Label.new()
	secondary.text = str(raw.get("subtitle", ""))
	secondary.add_theme_font_size_override("font_size", 11)
	col.add_child(secondary)
	add_child(btn)
	_cards.append({"id": id, "button": btn, "dot": dot, "primary": primary, "secondary": secondary})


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
		var style := _card_style(active, false)
		var hover := _card_style(active, true)
		var btn: Button = entry.button
		btn.add_theme_stylebox_override("normal", style)
		btn.add_theme_stylebox_override("hover", hover)
		btn.add_theme_stylebox_override("pressed", style)
		var dot_style := StyleBoxFlat.new()
		dot_style.set_corner_radius_all(7)
		dot_style.bg_color = Color("1f2c36") if _dark else Color.WHITE
		dot_style.set_border_width_all(4 if active else 2)
		dot_style.border_color = _accent_deep if active else (Color("485c6b") if _dark else Color("c6d3dd"))
		entry.dot.add_theme_stylebox_override("panel", dot_style)
		entry.primary.add_theme_color_override("font_color", Color("e3edf3") if _dark else Color("1f3340"))
		entry.secondary.add_theme_color_override("font_color", Color("95aab8") if _dark else Color("526470"))


func _card_style(active: bool, hovered: bool) -> StyleBoxFlat:
	var box := StyleBoxFlat.new()
	box.set_corner_radius_all(8)
	box.set_border_width_all(1)
	if active:
		box.bg_color = Color(_accent_deep.r, _accent_deep.g, _accent_deep.b, 0.22) if _dark else _accent_soft
		box.border_color = _accent
	else:
		box.bg_color = (Color("243442") if hovered else Color("1c2934")) if _dark else (Color("f5fafe") if hovered else Color.WHITE)
		box.border_color = Color("3a4d5c") if _dark else Color("dbe7f0")
	return box
