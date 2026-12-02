extends PanelContainer
## Pill segmented control matching the desktop personalization mockup (.opt).

signal selected(id: Variant)

var _row: HBoxContainer
var _items: Array[Dictionary] = []
var _buttons: Array[Button] = []
var _selected_id: Variant = null
var _disabled := false
var _accent_deep := Color("1278ad")
var _dark := false
var _track_style := StyleBoxFlat.new()
var _normal_style := StyleBoxFlat.new()
var _hover_style := StyleBoxFlat.new()
var _active_style := StyleBoxFlat.new()


func _init() -> void:
	size_flags_horizontal = Control.SIZE_SHRINK_END
	size_flags_vertical = Control.SIZE_SHRINK_CENTER
	_init_styles()
	add_theme_stylebox_override("panel", _track_style)
	_row = HBoxContainer.new()
	_row.add_theme_constant_override("separation", 2)
	add_child(_row)


func _init_styles() -> void:
	_track_style.set_corner_radius_all(6)
	_track_style.content_margin_left = 2.0
	_track_style.content_margin_right = 2.0
	_track_style.content_margin_top = 2.0
	_track_style.content_margin_bottom = 2.0
	for box in [_normal_style, _hover_style, _active_style]:
		box.set_corner_radius_all(4)
		box.content_margin_left = 11.0
		box.content_margin_right = 11.0
		box.content_margin_top = 5.0
		box.content_margin_bottom = 5.0
	_apply_palette_colors()


func set_items(items: Array) -> void:
	_items.clear()
	for btn in _buttons:
		btn.queue_free()
	_buttons.clear()
	for raw in items:
		if not raw is Dictionary:
			continue
		var item := {"id": raw.get("id"), "label": str(raw.get("label", ""))}
		_items.append(item)
		_add_button(item)
	_refresh_buttons()


func _add_button(item: Dictionary) -> void:
	var btn := Button.new()
	btn.text = str(item.label)
	btn.flat = false
	btn.toggle_mode = true
	btn.mouse_default_cursor_shape = Control.CURSOR_POINTING_HAND
	btn.custom_minimum_size = Vector2(0, 28)
	btn.add_theme_font_size_override("font_size", 12)
	var item_id: Variant = item.id
	btn.pressed.connect(func(): _on_button_pressed(item_id))
	_row.add_child(btn)
	_buttons.append(btn)


func set_selected_id(id: Variant) -> void:
	_selected_id = id
	_refresh_buttons()


func get_selected_id() -> Variant:
	return _selected_id


func set_disabled(value: bool) -> void:
	_disabled = value
	for btn in _buttons:
		btn.disabled = value


func apply_palette(accent_deep: Color, dark: bool) -> void:
	_accent_deep = accent_deep
	_dark = dark
	_apply_palette_colors()
	_refresh_buttons()


func _on_button_pressed(id: Variant) -> void:
	if _disabled:
		return
	if _selected_id == id:
		_refresh_buttons()
		return
	_selected_id = id
	_refresh_buttons()
	selected.emit(id)


func _apply_palette_colors() -> void:
	_track_style.bg_color = Color("22313d") if _dark else Color("eef4f8")
	_normal_style.bg_color = Color(0, 0, 0, 0)
	_hover_style.bg_color = Color(1, 1, 1, 0.08) if _dark else Color(1, 1, 1, 0.45)
	_active_style.bg_color = Color("2f4150") if _dark else Color.WHITE
	_active_style.set_border_width_all(1)
	_active_style.border_color = Color("43596b") if _dark else Color("d4e3ee")


func _refresh_buttons() -> void:
	var ink_normal := Color("a8bcc9") if _dark else Color("3f5563")
	var ink_hover := Color("e3edf3") if _dark else Color("1f3340")
	var ink_active := Color("8cd8ff") if _dark else _accent_deep
	for index in _buttons.size():
		var btn := _buttons[index]
		var active: bool = _items[index].id == _selected_id
		btn.set_pressed_no_signal(active)
		btn.disabled = _disabled
		btn.add_theme_stylebox_override("normal", _active_style if active else _normal_style)
		btn.add_theme_stylebox_override("hover", _active_style if active else _hover_style)
		btn.add_theme_stylebox_override("pressed", _active_style)
		btn.add_theme_stylebox_override("hover_pressed", _active_style)
		btn.add_theme_stylebox_override("disabled", _active_style if active else _normal_style)
		btn.add_theme_color_override("font_color", ink_active if active else ink_normal)
		btn.add_theme_color_override("font_hover_color", ink_active if active else ink_hover)
		btn.add_theme_color_override("font_pressed_color", ink_active)
		btn.add_theme_color_override("font_hover_pressed_color", ink_active)
