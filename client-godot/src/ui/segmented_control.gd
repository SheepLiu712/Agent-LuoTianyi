extends PanelContainer
## 胶囊分段选择器。ID 允许非空 String / StringName 或数值 int / float，由页面解释其含义。

signal segment_selected(id: Variant)

const DesignTokens = preload("res://src/ui/design_tokens.gd")
const AppearanceTheme = preload("res://src/ui/appearance_theme.gd")

const BUTTON_HEIGHT := 28.0
const TRACK_PADDING := 2.0
const TRACK_RADIUS := 6
const BUTTON_RADIUS := 4
const BUTTON_PADDING_X := 11.0
const BUTTON_PADDING_Y := 5.0
const META_ID := &"segment_id"

var _row: HBoxContainer
var _buttons: Array[Button] = []
var _selected_id: Variant = null
var _is_disabled := false
var _accent_deep := DesignTokens.CONTROL_FOCUS_RING
var _is_dark := false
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
	_row.add_theme_constant_override("separation", int(TRACK_PADDING))
	_row.mouse_filter = Control.MOUSE_FILTER_PASS
	# 容器持有内部行，未入树时释放本控件也会一并释放它。
	add_child(_row)


## 每项必需 id（上述允许域），label 可省略；无效或重复 ID 会被过滤。
func set_items(items: Array[Dictionary]) -> void:
	for button in _buttons:
		_row.remove_child(button)
		button.queue_free()
	_buttons.clear()
	var ids: Array[Variant] = []
	for item in items:
		var id: Variant = item.get("id")
		if not _is_valid_id(id) or id in ids:
			continue
		ids.append(id)
		_add_button(id, str(item.get("label", "")))
	if _selected_id not in ids:
		_selected_id = ids[0] if not ids.is_empty() else null
	_refresh_buttons()


func set_selected_id(id: Variant) -> void:
	for button in _buttons:
		if _ids_equal(button.get_meta(META_ID), id):
			_selected_id = id
			_refresh_buttons()
			return


func set_disabled(is_disabled: bool) -> void:
	_is_disabled = is_disabled
	for button in _buttons:
		button.disabled = is_disabled


func apply_palette(accent_deep: Color, is_dark: bool) -> void:
	_accent_deep = accent_deep
	_is_dark = is_dark
	_apply_palette_colors()
	_refresh_buttons()


static func _is_valid_id(id: Variant) -> bool:
	if id is String or id is StringName:
		return not str(id).is_empty()
	return id is int or (id is float and is_finite(id))


static func _ids_equal(left: Variant, right: Variant) -> bool:
	var has_numeric_pair := (left is int or left is float) and (right is int or right is float)
	var has_string_pair := (left is String or left is StringName) and (right is String or right is StringName)
	return (has_numeric_pair or has_string_pair or typeof(left) == typeof(right)) and left == right


func _init_styles() -> void:
	_track_style.set_corner_radius_all(TRACK_RADIUS)
	_track_style.set_content_margin_all(TRACK_PADDING)
	for box: StyleBoxFlat in [_normal_style, _hover_style, _active_style]:
		box.set_corner_radius_all(BUTTON_RADIUS)
		box.content_margin_left = BUTTON_PADDING_X
		box.content_margin_right = BUTTON_PADDING_X
		box.content_margin_top = BUTTON_PADDING_Y
		box.content_margin_bottom = BUTTON_PADDING_Y
	_apply_palette_colors()


func _add_button(id: Variant, label: String) -> void:
	var button := Button.new()
	button.text = label
	button.toggle_mode = true
	button.mouse_default_cursor_shape = Control.CURSOR_POINTING_HAND
	button.custom_minimum_size = Vector2(0, BUTTON_HEIGHT)
	button.add_theme_font_size_override("font_size", DesignTokens.FONT_SETTINGS_HELP)
	button.set_meta(META_ID, id)
	button.pressed.connect(_on_button_pressed.bind(id))
	_row.add_child(button)
	_buttons.append(button)


func _on_button_pressed(id: Variant) -> void:
	if _is_disabled:
		return
	if _ids_equal(_selected_id, id):
		_refresh_buttons()
		return
	_selected_id = id
	_refresh_buttons()
	segment_selected.emit(id)


func _apply_palette_colors() -> void:
	_track_style.bg_color = DesignTokens.CONTROL_TRACK_DARK if _is_dark else DesignTokens.CONTROL_TRACK
	_normal_style.bg_color = Color.TRANSPARENT
	_hover_style.bg_color = DesignTokens.CONTROL_HOVER_DARK if _is_dark else DesignTokens.CONTROL_HOVER
	_active_style.bg_color = DesignTokens.CONTROL_ACTIVE_BG_DARK if _is_dark else DesignTokens.SURFACE_WHITE
	var accent := get_theme_color("accent", "Appearance") if has_theme_color("accent", "Appearance") else _accent_deep
	var needs_outline := AppearanceTheme.needs_outline(accent, _active_style.bg_color, 3.0)
	_active_style.set_border_width_all(0 if _is_dark else 1)
	_active_style.border_color = (
		Color(0, 0, 0, 0) if _is_dark
		else (AppearanceTheme.ensure_contrast(_accent_deep, _active_style.bg_color, 3.0) if needs_outline else DesignTokens.CONTROL_BORDER)
	)


func _refresh_buttons() -> void:
	var ink_normal := DesignTokens.CONTROL_INK_DARK if _is_dark else DesignTokens.CONTROL_INK
	var ink_hover := DesignTokens.SETTINGS_INK_DARK if _is_dark else DesignTokens.SETTINGS_INK
	var ink_active := DesignTokens.CONTROL_ACTIVE_INK_DARK if _is_dark else _accent_deep
	for button in _buttons:
		var is_active := _ids_equal(button.get_meta(META_ID), _selected_id)
		button.set_pressed_no_signal(is_active)
		button.disabled = _is_disabled
		button.add_theme_stylebox_override("normal", _active_style if is_active else _normal_style)
		button.add_theme_stylebox_override("hover", _active_style if is_active else _hover_style)
		button.add_theme_stylebox_override("pressed", _active_style)
		button.add_theme_stylebox_override("hover_pressed", _active_style)
		button.add_theme_stylebox_override("disabled", _active_style if is_active else _normal_style)
		button.add_theme_color_override("font_color", ink_active if is_active else ink_normal)
		button.add_theme_color_override("font_hover_color", ink_active if is_active else ink_hover)
		button.add_theme_color_override("font_pressed_color", ink_active)
		button.add_theme_color_override("font_hover_pressed_color", ink_active)
