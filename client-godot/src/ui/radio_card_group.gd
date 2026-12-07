extends HBoxContainer
## Radio card selector for shortcut options (Enter vs Ctrl+Enter) matching mockup (.rcards).

const Tokens = preload("res://src/ui/design_tokens.gd")
const AppearanceTheme = preload("res://src/ui/appearance_theme.gd")
const CARD_SIZE := Vector2(158, 56)
const CARD_RADIUS := 8
const CARD_GAP := 8
const CARD_PADDING_HORIZONTAL := 12
const CARD_PADDING_VERTICAL := 8
const DOT_SIZE := Vector2(14, 14)
const DOT_RADIUS := 7
const DOT_MARGIN_TOP := 3
const DOT_ACTIVE_BORDER := 4
const DOT_INACTIVE_BORDER := 2
const TEXT_GAP := 2

signal option_selected(option_id: String)

class OptionCardEntry:
	var id: String
	var button: Button
	var dot: Panel
	var primary: Label
	var secondary: Label

	func _init(
		entry_id: String,
		entry_button: Button,
		entry_dot: Panel,
		entry_primary: Label,
		entry_secondary: Label,
	) -> void:
		id = entry_id
		button = entry_button
		dot = entry_dot
		primary = entry_primary
		secondary = entry_secondary


var _cards: Array[OptionCardEntry] = []
var _selected_id := ""
var _accent := Tokens.ACCENT
var _accent_deep := Tokens.ACCENT_DEEP
var _accent_soft := Tokens.ACCENT_SOFT
var _is_dark := false


func _init() -> void:
	add_theme_constant_override("separation", CARD_GAP)
	size_flags_vertical = Control.SIZE_SHRINK_CENTER


func set_options(options: Array[Dictionary]) -> void:
	for entry: OptionCardEntry in _cards:
		remove_child(entry.button)
		entry.button.queue_free()
	_cards.clear()
	var new_ids := PackedStringArray()
	for raw: Dictionary in options:
		_add_card(raw)
		new_ids.append(str(raw.get("id", "")))
	if not new_ids.has(_selected_id):
		_selected_id = ""
	_refresh()


func _add_card(raw: Dictionary) -> void:
	var id := str(raw.get("id", ""))
	var btn := Button.new()
	btn.flat = false
	btn.mouse_default_cursor_shape = Control.CURSOR_POINTING_HAND
	btn.custom_minimum_size = CARD_SIZE
	btn.pressed.connect(func() -> void: _on_card_pressed(id))
	var pad := MarginContainer.new()
	pad.mouse_filter = Control.MOUSE_FILTER_IGNORE
	pad.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	pad.add_theme_constant_override("margin_left", CARD_PADDING_HORIZONTAL)
	pad.add_theme_constant_override("margin_right", CARD_PADDING_HORIZONTAL)
	pad.add_theme_constant_override("margin_top", CARD_PADDING_VERTICAL)
	pad.add_theme_constant_override("margin_bottom", CARD_PADDING_VERTICAL)
	btn.add_child(pad)
	var row := HBoxContainer.new()
	row.mouse_filter = Control.MOUSE_FILTER_IGNORE
	row.add_theme_constant_override("separation", CARD_GAP)
	pad.add_child(row)
	var dot := Panel.new()
	dot.custom_minimum_size = DOT_SIZE
	dot.size_flags_vertical = Control.SIZE_SHRINK_BEGIN
	dot.mouse_filter = Control.MOUSE_FILTER_IGNORE
	var dot_wrap := MarginContainer.new()
	dot_wrap.mouse_filter = Control.MOUSE_FILTER_IGNORE
	dot_wrap.add_theme_constant_override("margin_top", DOT_MARGIN_TOP)
	dot_wrap.add_child(dot)
	row.add_child(dot_wrap)
	var col := VBoxContainer.new()
	col.mouse_filter = Control.MOUSE_FILTER_IGNORE
	col.add_theme_constant_override("separation", TEXT_GAP)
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
	_cards.append(OptionCardEntry.new(id, btn, dot, primary, secondary))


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
	option_selected.emit(id)


func _refresh() -> void:
	for entry: OptionCardEntry in _cards:
		var is_active: bool = entry.id == _selected_id
		var style := _card_style(is_active, false)
		var hover := _card_style(is_active, true)
		var btn: Button = entry.button
		btn.add_theme_stylebox_override("normal", style)
		btn.add_theme_stylebox_override("hover", hover)
		btn.add_theme_stylebox_override("pressed", style)
		var dot_style := StyleBoxFlat.new()
		dot_style.set_corner_radius_all(DOT_RADIUS)
		dot_style.bg_color = Tokens.SETTINGS_CARD_BG_DARK if _is_dark else Tokens.SURFACE_WHITE
		dot_style.set_border_width_all(DOT_ACTIVE_BORDER if is_active else DOT_INACTIVE_BORDER)
		dot_style.border_color = _dot_border(is_active, dot_style.bg_color)
		entry.dot.add_theme_stylebox_override("panel", dot_style)
		entry.primary.add_theme_color_override("font_color", Tokens.SETTINGS_INK_DARK if _is_dark else Tokens.SETTINGS_INK)
		entry.secondary.add_theme_color_override(
			"font_color", Tokens.SETTINGS_MUTED_DARK if _is_dark else Tokens.SETTINGS_MUTED
		)


func _dot_border(is_active: bool, surface: Color) -> Color:
	if is_active:
		return AppearanceTheme.ensure_contrast(_accent_deep, surface, 3.0)
	if _is_dark:
		return Tokens.CONTROL_BORDER_DARK
	if AppearanceTheme.needs_outline(_accent, surface, 3.0):
		return AppearanceTheme.ensure_contrast(_accent_deep, surface, 3.0)
	return Tokens.CONTROL_BORDER


func _card_style(is_active: bool, is_hovered: bool) -> StyleBoxFlat:
	var box := StyleBoxFlat.new()
	box.set_corner_radius_all(CARD_RADIUS)
	box.set_border_width_all(0 if _is_dark else 1)
	if is_active:
		box.bg_color = Color(_accent_deep.r, _accent_deep.g, _accent_deep.b, 0.22) if _is_dark else _accent_soft
	else:
		box.bg_color = (
			Tokens.CONTROL_ACTIVE_BG_DARK if is_hovered else Tokens.SETTINGS_CARD_BG_DARK
		) if _is_dark else (
			Tokens.WINDOW_BG_FLAT if is_hovered else Tokens.SURFACE_WHITE
		)
	box.border_color = _card_border(is_active, box.bg_color)
	return box


func _card_border(is_active: bool, surface: Color) -> Color:
	if _is_dark:
		return Color.TRANSPARENT
	if AppearanceTheme.needs_outline(_accent, surface, 3.0):
		return AppearanceTheme.ensure_contrast(_accent_deep, surface, 3.0)
	return _accent if is_active else Tokens.BORDER_FLAT
