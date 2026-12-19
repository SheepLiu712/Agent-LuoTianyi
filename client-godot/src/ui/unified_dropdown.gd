extends Button
## 稳定 String ID 的共享下拉选择器；动作菜单保留触发器文案，弹层使用宿主逻辑坐标。

signal activated(id: String)

const WindowSystem = preload("res://src/platform/window_system.gd")
const PopupToggle = preload("res://src/ui/popup_toggle.gd")
const DropdownItem = preload("res://src/ui/dropdown_item.gd")
const UiMotion = preload("res://src/ui/ui_motion.gd")
const Tokens = preload("res://src/ui/design_tokens.gd")

const KEY_ID := "id"
const KEY_LABEL := "label"
const KEY_SEPARATOR := "separator"
const KEY_DISABLED := "disabled"
const DEFAULT_VARIATION := DropdownItem.DEFAULT_VARIATION
const SELECTED_VARIATION := &"DropdownItemSelected"
const ACTION_TRIGGER_WIDTH := 90.0
const SELECTION_TRIGGER_WIDTH := 140.0
const ACTION_MENU_WIDTH := 148
const SELECTION_MENU_WIDTH := 230
const MENU_PADDING_Y := 24
const MENU_LABEL_PADDING := 32
const MAX_MENU_HEIGHT := 420
const OPEN_DURATION := 0.16
const OPEN_TRAVEL := 4.0
const CAPTION_SUFFIX := "  ▾"
const SELECTED_PREFIX := "✓  "
const UNSELECTED_PREFIX := "    "

@export var window_system: WindowSystem = WindowSystem.new()
@export var should_show_selected_label: bool = true
@export var placeholder: String = ""

var is_action_menu: bool = false:
	set(is_enabled):
		is_action_menu = is_enabled
		custom_minimum_size.x = ACTION_TRIGGER_WIDTH if is_enabled else SELECTION_TRIGGER_WIDTH

var _items: Array[Dictionary] = []
var _selected: String = ""
var _buttons: Array[Button] = []
var _focus_index: int = -1
var _owner_geometry := Rect2i()
var _trigger: PopupToggle
var _is_pointer_interaction: bool = false
var _has_pointer_double_click: bool = false
var _is_focus_visible: bool = true
var _hidden_focus_style: StyleBoxEmpty

@onready var _popup: PopupPanel = %Menu
@onready var _scroll: ScrollContainer = %Scroll
@onready var _rows: VBoxContainer = %Rows


func _enter_tree() -> void:
	get_window().gui_embed_subwindows = true
	if is_instance_valid(_popup):
		_trigger = PopupToggle.new(self, _popup)


func _ready() -> void:
	mouse_default_cursor_shape = Control.CURSOR_POINTING_HAND
	_popup.window_input.connect(_on_menu_input)
	_popup.visibility_changed.connect(_on_popup_visibility_changed)
	if _trigger == null:
		_trigger = PopupToggle.new(self, _popup)
	_hidden_focus_style = StyleBoxEmpty.new()
	_hidden_focus_style.content_margin_left = Tokens.SPACE_MD
	_hidden_focus_style.content_margin_top = Tokens.SPACE_SM
	_hidden_focus_style.content_margin_right = Tokens.SPACE_MD
	_hidden_focus_style.content_margin_bottom = Tokens.SPACE_SM
	gui_input.connect(_on_trigger_input)
	focus_entered.connect(_on_focus_entered)
	focus_exited.connect(_on_focus_exited)
	pressed.connect(_on_trigger_pressed)
	_build_rows()


func _exit_tree() -> void:
	if _trigger != null:
		_trigger.dispose()
		_trigger = null


func _process(_delta: float) -> void:
	if not is_menu_open():
		return
	var host := get_window()
	if (
		not is_visible_in_tree()
		or disabled
		or window_system.is_minimized(host)
		or window_system.get_geometry(host) != _owner_geometry
	):
		close_menu()


## 每项需 String id / label，可选 bool disabled；分隔行只需 separator: true。
func set_items(items: Array[Dictionary]) -> Error:
	if not _are_valid_items(items):
		return ERR_INVALID_PARAMETER
	_items.assign(items.duplicate(true))
	if not _is_available(_selected):
		_selected = ""
		for item in _items:
			if not item.get(KEY_SEPARATOR, false) and not item.get(KEY_DISABLED, false):
				_selected = str(item.get(KEY_ID, ""))
				break
	_update_caption()
	if is_node_ready():
		_build_rows()
	return OK


func set_selected_id(id: String) -> bool:
	if not _is_available(id):
		return false
	_selected = id
	_update_caption()
	if is_menu_open():
		_focus_menu_items()
	return true


func get_selected_id() -> String:
	return _selected


func clear_selection() -> void:
	_selected = ""
	_update_caption()


func open_menu() -> void:
	if disabled or not is_node_ready() or _buttons.is_empty():
		set_pressed_no_signal(false)
		return
	var host := get_window()
	_owner_geometry = window_system.get_geometry(host)
	var rect := _compute_popup_rect(host.get_visible_rect().size)
	_popup.content_scale_mode = Window.CONTENT_SCALE_MODE_CANVAS_ITEMS
	_popup.content_scale_size = Vector2i.ZERO
	_popup.content_scale_factor = 1.0
	_set_focus_visible(false)
	_popup.popup(rect)
	var is_above := rect.position.y < int((get_global_transform_with_canvas() * Vector2.ZERO).y)
	UiMotion.reveal_overlay(
		_scroll, Vector2(0.5, 1.0 if is_above else 0.0), OPEN_TRAVEL if is_above else -OPEN_TRAVEL, OPEN_DURATION
	)
	_focus_menu_items()


func close_menu() -> void:
	if is_instance_valid(_popup) and _popup.visible:
		_popup.hide()
	set_pressed_no_signal(false)
	_sync_focus_visibility()


func is_menu_open() -> bool:
	return is_instance_valid(_popup) and _popup.visible


func _find_item(id: String) -> Dictionary:
	for item in _items:
		if not item.get(KEY_SEPARATOR, false) and item.get(KEY_ID, "") == id:
			return item
	return {}


func _is_available(id: String) -> bool:
	var item := _find_item(id)
	return not item.is_empty() and not bool(item.get(KEY_DISABLED, false))


func _update_caption() -> void:
	if is_action_menu or not should_show_selected_label:
		return
	var label := placeholder if _selected.is_empty() else str(_find_item(_selected).get(KEY_LABEL, ""))
	text = label + CAPTION_SUFFIX if not label.is_empty() else ""


func _build_rows() -> void:
	close_menu()
	for child in _rows.get_children():
		_rows.remove_child(child)
		child.queue_free()
	_buttons.clear()
	for item in _items:
		if item.get(KEY_SEPARATOR, false):
			_rows.add_child(HSeparator.new())
			continue
		var row := DropdownItem.new()
		var row_data: Dictionary[String, Variant] = {}
		row_data.assign(item)
		row.setup(row_data)
		row.mouse_default_cursor_shape = Control.CURSOR_POINTING_HAND
		row.gui_input.connect(_on_menu_input)
		row.pressed.connect(_activate.bind(str(item.get(KEY_ID, ""))))
		_rows.add_child(row)
		_buttons.append(row)


func _compute_popup_rect(available: Vector2) -> Rect2i:
	var transform := get_global_transform_with_canvas()
	var origin := Vector2i(transform * Vector2.ZERO)
	var bottom := Vector2i(transform * Vector2(0, size.y))
	var panel := _popup.get_theme_stylebox("panel") as StyleBoxFlat
	var shadow := panel.shadow_size + ceili(maxf(absf(panel.shadow_offset.x), absf(panel.shadow_offset.y)))
	var width := maxi(int(size.x), ACTION_MENU_WIDTH if is_action_menu else SELECTION_MENU_WIDTH)
	for row in _buttons:
		width = maxi(width, ceili(row.get_combined_minimum_size().x) + MENU_LABEL_PADDING)
	width = mini(width, maxi(1, int(available.x) - shadow * 2))
	var content_height := int(_buttons.size() * DropdownItem.ROW_HEIGHT) + MENU_PADDING_Y
	var height := mini(mini(content_height, MAX_MENU_HEIGHT), maxi(1, int(available.y) - shadow * 2))
	var y := bottom.y
	if y + height + shadow > available.y:
		y = origin.y - height
	y = clampi(y, shadow, maxi(shadow, int(available.y) - height - shadow))
	var x := clampi(origin.x, shadow, maxi(shadow, int(available.x) - width - shadow))
	return Rect2i(Vector2i(x, y), Vector2i(width, height))


func _activate(id: String) -> void:
	if disabled or not _is_available(id):
		return
	_has_pointer_double_click = false
	set_selected_id(id)
	close_menu()
	activated.emit(id)


func _on_menu_input(event: InputEvent) -> void:
	if event is InputEventMouseButton:
		if event.pressed:
			_is_pointer_interaction = true
			_has_pointer_double_click = event.double_click
		return
	if not event is InputEventKey or not event.pressed:
		return
	_is_pointer_interaction = false
	if has_focus() and not is_menu_open():
		_set_focus_visible(true)
	if _handle_menu_key(event):
		_popup.set_input_as_handled()


func _handle_menu_key(event: InputEventKey) -> bool:
	match event.keycode:
		KEY_ESCAPE:
			close_menu()
		KEY_ENTER, KEY_KP_ENTER:
			if _focus_index >= 0:
				_activate(str(_buttons[_focus_index].get_meta(KEY_ID, "")))
		KEY_DOWN, KEY_UP:
			_move_focus(1 if event.keycode == KEY_DOWN else -1)
		_:
			return false
	return true


func _move_focus(direction: int) -> void:
	if _focus_index < 0:
		_focus_index = -1 if direction > 0 else 0
	for _step in _buttons.size():
		_focus_index = posmod(_focus_index + direction, _buttons.size())
		if not _buttons[_focus_index].disabled:
			_buttons[_focus_index].grab_focus()
			_scroll.ensure_control_visible(_buttons[_focus_index])
			break


static func _are_valid_items(items: Array[Dictionary]) -> bool:
	var ids: Dictionary[String, bool] = {}
	for item in items:
		if not item.get(KEY_SEPARATOR, false) is bool or not item.get(KEY_DISABLED, false) is bool:
			return false
		if item.get(KEY_SEPARATOR, false):
			continue
		var id: Variant = item.get(KEY_ID)
		if not id is String or id.is_empty() or not item.get(KEY_LABEL) is String or ids.has(id):
			return false
		ids[id] = true
	return true


func _focus_menu_items() -> void:
	_focus_index = -1
	for index in _buttons.size():
		var row := _buttons[index]
		var id := str(row.get_meta(KEY_ID, ""))
		var is_selected := not is_action_menu and id == _selected
		var label := str(_find_item(id).get(KEY_LABEL, ""))
		row.theme_type_variation = SELECTED_VARIATION if is_selected else DEFAULT_VARIATION
		row.text = label if is_action_menu else (SELECTED_PREFIX if is_selected else UNSELECTED_PREFIX) + label
		if is_selected:
			_focus_index = index
	if _focus_index >= 0:
		_buttons[_focus_index].grab_focus()
	else:
		_move_focus(1)


func _on_popup_visibility_changed() -> void:
	if is_node_ready():
		set_pressed_no_signal(_popup.visible)
		_sync_focus_visibility()


func _on_trigger_pressed() -> void:
	var is_double_click := _has_pointer_double_click
	_has_pointer_double_click = false
	if is_double_click:
		set_pressed_no_signal(false)
		_sync_focus_visibility()
		return
	if _trigger != null and _trigger.consume_open_request():
		open_menu()
	else:
		close_menu()


func _on_trigger_input(event: InputEvent) -> void:
	if event is InputEventMouseButton and event.pressed:
		_is_pointer_interaction = true
		_has_pointer_double_click = event.double_click
		_set_focus_visible(false)
	elif event is InputEventKey and event.pressed:
		_is_pointer_interaction = false
		if not is_menu_open():
			_set_focus_visible(true)


func _on_focus_entered() -> void:
	_sync_focus_visibility()


func _on_focus_exited() -> void:
	if not is_menu_open():
		_is_pointer_interaction = false
	_set_focus_visible(true)


func _sync_focus_visibility() -> void:
	_set_focus_visible(has_focus() and not is_menu_open() and not _is_pointer_interaction)


func _set_focus_visible(is_focus_visible: bool) -> void:
	if is_focus_visible == _is_focus_visible:
		return
	_is_focus_visible = is_focus_visible
	if is_focus_visible:
		remove_theme_stylebox_override("focus")
	elif _hidden_focus_style != null:
		add_theme_stylebox_override("focus", _hidden_focus_style)
