extends HBoxContainer
## Circular color swatch selector matching the desktop personalization mockup (.sws).

signal selected(id: String)

class SwatchButton extends BaseButton:
	var swatch_id := ""
	var fill_color := Color.WHITE
	var active := false
	var dark := false
	var _outer := StyleBoxFlat.new()
	var _inner := StyleBoxFlat.new()

	func _init() -> void:
		custom_minimum_size = Vector2(26, 26)
		mouse_default_cursor_shape = Control.CURSOR_POINTING_HAND
		focus_mode = Control.FOCUS_ALL
		_outer.set_corner_radius_all(13)
		_outer.anti_aliasing = true
		_inner.set_corner_radius_all(10)
		_inner.anti_aliasing = true

	func _draw() -> void:
		var center := size * 0.5
		var ring_r := 13.0 if is_hovered() else 12.0
		_outer.bg_color = Color("e3edf3") if (active and dark) else (Color("1f3340") if active else (Color("485c6b") if dark else Color("c6d3dd")))
		draw_style_box(_outer, Rect2(center - Vector2(ring_r, ring_r), Vector2(ring_r * 2.0, ring_r * 2.0)))
		var white_r := ring_r - (2.0 if active else 1.5)
		_inner.bg_color = Color("1f2c36") if dark else Color.WHITE
		draw_style_box(_inner, Rect2(center - Vector2(white_r, white_r), Vector2(white_r * 2.0, white_r * 2.0)))
		var fill_r := white_r - 2.0
		_inner.bg_color = fill_color
		draw_style_box(_inner, Rect2(center - Vector2(fill_r, fill_r), Vector2(fill_r * 2.0, fill_r * 2.0)))


var _buttons: Array[SwatchButton] = []
var _selected_id := ""
var _dark := false


func _init() -> void:
	add_theme_constant_override("separation", 10)
	size_flags_vertical = Control.SIZE_SHRINK_CENTER


func set_swatches(items: Array) -> void:
	for btn in _buttons:
		btn.queue_free()
	_buttons.clear()
	for raw in items:
		if not raw is Dictionary:
			continue
		var btn := SwatchButton.new()
		btn.swatch_id = str(raw.get("id", ""))
		btn.fill_color = Color(str(raw.get("color", "#66ccff")))
		btn.tooltip_text = str(raw.get("label", btn.swatch_id))
		btn.dark = _dark
		var target_id := btn.swatch_id
		btn.pressed.connect(func(): _on_swatch_pressed(target_id))
		btn.mouse_entered.connect(btn.queue_redraw)
		btn.mouse_exited.connect(btn.queue_redraw)
		add_child(btn)
		_buttons.append(btn)
	_refresh()


func set_selected_id(id: String) -> void:
	_selected_id = id
	_refresh()


func get_selected_id() -> String:
	return _selected_id


func set_dark(value: bool) -> void:
	_dark = value
	_refresh()


func _on_swatch_pressed(id: String) -> void:
	if _selected_id == id:
		return
	_selected_id = id
	_refresh()
	selected.emit(id)


func _refresh() -> void:
	for btn in _buttons:
		btn.active = btn.swatch_id == _selected_id
		btn.dark = _dark
		btn.queue_redraw()
