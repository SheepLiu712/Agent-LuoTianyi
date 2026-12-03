extends VBoxContainer
## Interactive quick-prompt chip list with inline add & delete, matching mockup (.qp).

const Tokens = preload("res://src/ui/design_tokens.gd")
const ClientPreferences = preload("res://src/application/client_preferences.gd")
const CHIP_RADIUS := 14
const CHIP_PADDING_LEFT := 10.0
const CHIP_PADDING_RIGHT := 8.0
const CHIP_PADDING_VERTICAL := 4.0
const CHIP_GAP := 6
const CHIP_FONT_SIZE := 12
const DELETE_BUTTON_SIZE := Vector2(18, 18)

signal prompts_changed(prompts: Array[String])

const MAX_ITEMS := ClientPreferences.MAX_QUICK_PROMPT_COUNT
const MAX_LENGTH := ClientPreferences.MAX_QUICK_PROMPT_CHARS

var _prompts: Array[String] = []
var _flow: HFlowContainer
var _add_row: HBoxContainer
var _add_input: LineEdit
var _add_confirm: Button
var _add_cancel: Button
var _accent_soft := Color("e6f6ff")
var _accent_deep := Color("1278ad")
var _is_dark := false


func _init() -> void:
	size_flags_horizontal = Control.SIZE_EXPAND_FILL
	add_theme_constant_override("separation", 8)
	_flow = HFlowContainer.new()
	_flow.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	_flow.add_theme_constant_override("h_separation", 8)
	_flow.add_theme_constant_override("v_separation", 8)
	add_child(_flow)
	_build_add_row()


func _build_add_row() -> void:
	_add_row = HBoxContainer.new()
	_add_row.visible = false
	_add_row.add_theme_constant_override("separation", 8)
	_add_input = LineEdit.new()
	_add_input.placeholder_text = "输入快捷语（最多 %d 字），回车添加…" % MAX_LENGTH
	_add_input.max_length = MAX_LENGTH
	_add_input.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	_add_input.custom_minimum_size = Vector2(0, 34)
	_add_input.theme_type_variation = &"SettingsLineEdit"
	_add_input.text_submitted.connect(func(_text: String) -> void: _commit_add())
	_add_row.add_child(_add_input)
	_add_confirm = Button.new()
	_add_confirm.text = "添加"
	_add_confirm.custom_minimum_size = Vector2(64, 34)
	_add_confirm.theme_type_variation = &"SettingsPrimaryButton"
	_add_confirm.pressed.connect(_commit_add)
	_add_row.add_child(_add_confirm)
	_add_cancel = Button.new()
	_add_cancel.text = "取消"
	_add_cancel.custom_minimum_size = Vector2(56, 34)
	_add_cancel.theme_type_variation = &"SettingsButton"
	_add_cancel.pressed.connect(_cancel_add)
	_add_row.add_child(_add_cancel)
	add_child(_add_row)



func set_prompts(items: Array[String]) -> void:
	_cancel_add()
	_prompts = ClientPreferences.normalize_quick_prompts(items)
	_rebuild()


func get_prompts() -> Array[String]:
	return _prompts.duplicate()


func apply_palette(deep: Color, soft: Color, is_dark: bool) -> void:
	_accent_deep = deep
	_accent_soft = soft
	_is_dark = is_dark
	_rebuild()


func _rebuild() -> void:
	for child: Node in _flow.get_children():
		_flow.remove_child(child)
		child.queue_free()
	for index in _prompts.size():
		_flow.add_child(_make_chip(index, _prompts[index]))
	if _prompts.size() < MAX_ITEMS:
		_flow.add_child(_make_add_chip())


func _make_chip(index: int, text: String) -> PanelContainer:
	var panel := PanelContainer.new()
	var style := StyleBoxFlat.new()
	style.set_corner_radius_all(CHIP_RADIUS)
	style.content_margin_left = CHIP_PADDING_LEFT
	style.content_margin_right = CHIP_PADDING_RIGHT
	style.content_margin_top = CHIP_PADDING_VERTICAL
	style.content_margin_bottom = CHIP_PADDING_VERTICAL
	style.bg_color = Color(_accent_deep.r, _accent_deep.g, _accent_deep.b, 0.25) if _is_dark else _accent_soft
	panel.add_theme_stylebox_override("panel", style)
	var row := HBoxContainer.new()
	row.add_theme_constant_override("separation", CHIP_GAP)
	panel.add_child(row)
	var lbl := Label.new()
	lbl.text = text
	lbl.add_theme_font_size_override("font_size", CHIP_FONT_SIZE)
	lbl.add_theme_color_override("font_color", Color("a8ddff") if _is_dark else _accent_deep)
	row.add_child(lbl)
	var del := Button.new()
	del.text = "×"
	del.flat = true
	del.custom_minimum_size = DELETE_BUTTON_SIZE
	del.mouse_default_cursor_shape = Control.CURSOR_POINTING_HAND
	del.add_theme_font_size_override("font_size", 13)
	del.add_theme_color_override("font_color", Color("8cb8d6") if _is_dark else _accent_deep)
	del.pressed.connect(func() -> void: _remove_at(index))
	row.add_child(del)
	return panel


func _make_add_chip() -> Button:
	var btn := Button.new()
	btn.text = "+ 添加快捷语"
	btn.mouse_default_cursor_shape = Control.CURSOR_POINTING_HAND
	btn.add_theme_font_size_override("font_size", CHIP_FONT_SIZE)
	var style := StyleBoxFlat.new()
	style.bg_color = Color(0, 0, 0, 0)
	style.set_border_width_all(1)
	style.border_color = Tokens.CONTROL_BORDER_DARK if _is_dark else Tokens.CONTROL_BORDER
	style.set_corner_radius_all(CHIP_RADIUS)
	style.content_margin_left = CHIP_PADDING_LEFT
	style.content_margin_right = CHIP_PADDING_LEFT
	style.content_margin_top = CHIP_PADDING_VERTICAL
	style.content_margin_bottom = CHIP_PADDING_VERTICAL
	btn.add_theme_stylebox_override("normal", style)
	btn.add_theme_stylebox_override("hover", style)
	btn.add_theme_color_override("font_color", Tokens.CONTROL_INK_DARK if _is_dark else Tokens.CONTROL_INK)
	btn.pressed.connect(_open_add)
	return btn


func _open_add() -> void:
	_add_row.visible = true
	_add_input.text = ""
	_add_input.grab_focus()


func _cancel_add() -> void:
	_add_row.visible = false
	_add_input.text = ""


func _commit_add() -> void:
	var text := _add_input.text.strip_edges().left(MAX_LENGTH)
	if text.is_empty() or _prompts.has(text) or _prompts.size() >= MAX_ITEMS:
		_cancel_add()
		return
	_prompts.append(text)
	_cancel_add()
	_rebuild()
	prompts_changed.emit(_prompts.duplicate())


func _remove_at(index: int) -> void:
	if index < 0 or index >= _prompts.size():
		return
	_prompts.remove_at(index)
	_rebuild()
	prompts_changed.emit(_prompts.duplicate())
