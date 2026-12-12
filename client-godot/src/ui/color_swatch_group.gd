extends HBoxContainer
## Circular color swatch selector matching the desktop personalization mockup (.sws).

const Tokens = preload("res://src/ui/design_tokens.gd")
const AppearanceTheme = preload("res://src/ui/appearance_theme.gd")
const SWATCH_SIZE := 26.0
const SWATCH_RADIUS := 13.0
const SWATCH_HOVER_RADIUS := 13.0
const SWATCH_NORMAL_RADIUS := 12.0
const ACTIVE_RING_INSET := 2.0
const INACTIVE_RING_INSET := 1.5
const COLOR_INSET := 2.0
const SWATCH_GAP := 10

signal swatch_selected(swatch_id: String)
signal swatch_pressed(swatch_id: String, global_center: Vector2)

class SwatchButton extends BaseButton:
	const Tokens = preload("res://src/ui/design_tokens.gd")
	const SWATCH_SIZE := 26.0
	const SWATCH_RADIUS := 13.0
	const COLOR_INSET := 2.0
	const ACTIVE_RING_INSET := 2.0
	const INACTIVE_RING_INSET := 1.5
	const HOVER_RADIUS := 13.0
	const NORMAL_RADIUS := 12.0
	const FOCUS_RING_RADIUS := SWATCH_RADIUS + 3.0

	var _swatch_id := ""
	var _fill_color := Color.WHITE
	var _is_active := false
	var _is_dark := false
	var _outer := StyleBoxFlat.new()
	var _inner := StyleBoxFlat.new()

	func _init() -> void:
		custom_minimum_size = Vector2(SWATCH_SIZE, SWATCH_SIZE)
		mouse_default_cursor_shape = Control.CURSOR_POINTING_HAND
		focus_mode = Control.FOCUS_ALL
		_outer.set_corner_radius_all(SWATCH_RADIUS)
		_outer.anti_aliasing = true
		_inner.set_corner_radius_all(SWATCH_RADIUS - COLOR_INSET * 1.5)
		_inner.anti_aliasing = true
		focus_entered.connect(queue_redraw)
		focus_exited.connect(queue_redraw)

	func configure(swatch_id: String, fill_color: Color, label: String) -> void:
		_swatch_id = swatch_id
		_fill_color = fill_color
		tooltip_text = label

	func set_selected_visual(is_active: bool) -> void:
		_is_active = is_active
		queue_redraw()

	func set_dark(is_dark: bool) -> void:
		_is_dark = is_dark
		queue_redraw()

	func get_swatch_id() -> String:
		return _swatch_id

	func _draw() -> void:
		var center := size * 0.5
		var ring_radius := HOVER_RADIUS if is_hovered() else NORMAL_RADIUS
		var active_ring_color := Tokens.SETTINGS_INK_DARK if _is_dark else Tokens.SETTINGS_INK
		var inactive_ring_color := Tokens.SETTINGS_MUTED_DARK if _is_dark else Tokens.CONTROL_BORDER
		_outer.bg_color = active_ring_color if _is_active else inactive_ring_color
		draw_style_box(
			_outer,
			Rect2(center - Vector2(ring_radius, ring_radius), Vector2(ring_radius * 2.0, ring_radius * 2.0)),
		)
		var ring_inset := ACTIVE_RING_INSET if _is_active else INACTIVE_RING_INSET
		var inner_radius := ring_radius - ring_inset
		var surface := Tokens.NIGHT_RAISED if _is_dark else Tokens.SURFACE_WHITE
		_inner.bg_color = surface
		draw_style_box(
			_inner,
			Rect2(center - Vector2(inner_radius, inner_radius), Vector2(inner_radius * 2.0, inner_radius * 2.0)),
		)
		var fill_radius := inner_radius - COLOR_INSET
		_inner.bg_color = _fill_color
		draw_style_box(
			_inner,
			Rect2(center - Vector2(fill_radius, fill_radius), Vector2(fill_radius * 2.0, fill_radius * 2.0)),
		)
		if AppearanceTheme.needs_outline(_fill_color, surface, 3.0):
			var outline := AppearanceTheme.ensure_contrast(active_ring_color, surface, 3.0)
			draw_arc(center, fill_radius, 0.0, TAU, 48, outline, 1.0, true)
		if has_focus():
			var focus_ink := AppearanceTheme.ensure_contrast(active_ring_color, surface, 3.0)
			draw_arc(center, FOCUS_RING_RADIUS, 0.0, TAU, 48, focus_ink, 2.0, true)


var _buttons: Array[SwatchButton] = []
var _selected_id := ""
var _is_dark := false


func _init() -> void:
	add_theme_constant_override("separation", SWATCH_GAP)
	size_flags_vertical = Control.SIZE_SHRINK_CENTER


func set_swatches(items: Array[Dictionary]) -> void:
	for btn in _buttons:
		remove_child(btn)
		btn.queue_free()
	_buttons.clear()
	var new_ids := PackedStringArray()
	for raw in items:
		var btn := SwatchButton.new()
		var swatch_id := str(raw.get("id", ""))
		var fill_color: Color = Tokens.ACCENT
		if raw.has("color"):
			fill_color = Color(str(raw.get("color")))
		btn.configure(swatch_id, fill_color, str(raw.get("label", swatch_id)))
		btn.set_dark(_is_dark)
		var target_id := swatch_id
		btn.pressed.connect(func() -> void: _on_swatch_pressed(target_id, btn))
		btn.mouse_entered.connect(btn.queue_redraw)
		btn.mouse_exited.connect(btn.queue_redraw)
		add_child(btn)
		_buttons.append(btn)
		new_ids.append(swatch_id)
	if not new_ids.has(_selected_id):
		_selected_id = ""
	_refresh()


func set_selected_id(id: String) -> void:
	_selected_id = id
	_refresh()


func get_selected_id() -> String:
	return _selected_id


func set_dark(is_dark: bool) -> void:
	_is_dark = is_dark
	_refresh()


func _on_swatch_pressed(id: String, button: SwatchButton) -> void:
	if _selected_id == id:
		return
	_selected_id = id
	_refresh()
	if is_instance_valid(button):
		swatch_pressed.emit(id, button.get_global_rect().get_center())
	swatch_selected.emit(id)


func _refresh() -> void:
	for btn in _buttons:
		btn.set_dark(_is_dark)
		btn.set_selected_visual(btn.get_swatch_id() == _selected_id)
