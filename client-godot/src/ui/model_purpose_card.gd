extends PanelContainer
## 单个模型用途的配置草稿、能力角标、复制来源与测试入口。

signal edited(id: String, draft: Dictionary)
signal commit_requested(id: String)
signal copy_requested(id: String, source_id: String)
signal test_requested(id: String, draft: Dictionary)

const SettingsUiFactory = preload("res://src/ui/settings_ui_factory.gd")
const UnifiedDropdown = preload("res://src/ui/unified_dropdown.gd")
const DARK_TEXT_LUMINANCE_THRESHOLD := 0.5

var _purpose: Dictionary
var _draft: Dictionary
var _purposes: Array[Dictionary]
var _can_test := false
var _has_copy_sources := false
var _is_refreshing := false
var _is_dark := false
var _fields: Dictionary[String, LineEdit]

@onready var _purpose_title: Label = %PurposeTitle
@onready var _chips_row: HBoxContainer = %ChipsRow
@onready var _enabled: BaseButton = %Enabled
@onready var _description: Label = %Description
@onready var _fields_box: VBoxContainer = %Fields
@onready var _provider_input: LineEdit = %ProviderInput
@onready var _base_url_input: LineEdit = %BaseUrlInput
@onready var _api_key_input: LineEdit = %ApiKeyInput
@onready var _model_input: LineEdit = %ModelInput
@onready var _json_toggle: BaseButton = %JsonToggle
@onready var _thinking_toggle: BaseButton = %ThinkingToggle
@onready var _params_edit: TextEdit = %ParamsEdit
@onready var _copy_slot: UnifiedDropdown = %CopySlot
@onready var _copy_button: Button = %CopyButton
@onready var _test_button: Button = %TestButton
@onready var _card_status: Label = %CardStatus


func _ready() -> void:
	_fields = {
		"provider": _provider_input, "base_url": _base_url_input,
		"api_key": _api_key_input, "model": _model_input,
	}
	_purpose_title.text = str(_purpose.get("name", "模型用途"))
	_populate_chips()
	var description := str(_purpose.get("description", ""))
	_description.text = description if not description.is_empty() else "未开启时使用服务器默认模型"
	_populate_copy_sources()
	set_draft(_draft)
	for field: LineEdit in _fields.values():
		field.text_changed.connect(_on_line_edit_text_changed)
		field.focus_exited.connect(_on_field_focus_exited)
		field.text_submitted.connect(func(_text: String) -> void: _on_field_focus_exited())
	_enabled.toggled.connect(_on_enabled_toggled)
	_json_toggle.toggled.connect(_on_capability_toggled)
	_thinking_toggle.toggled.connect(_on_capability_toggled)
	_params_edit.text_changed.connect(_on_params_edit_text_changed)
	_params_edit.focus_exited.connect(_on_field_focus_exited)
	_copy_button.pressed.connect(_on_copy_button_pressed)
	_test_button.visible = _can_test
	_test_button.pressed.connect(_on_test_button_pressed)
	theme_changed.connect(_on_theme_changed)
	_on_theme_changed()


## 加入场景树前配置；draft 保留宿主的完整配置，并以 params_text 承载未解析 JSON。
func setup(purpose: Dictionary, draft: Dictionary, purposes: Array[Dictionary], can_test: bool = false) -> void:
	_purpose = purpose.duplicate(true)
	_draft = draft.duplicate(true)
	_purposes = purposes.duplicate(true)
	_can_test = can_test


func set_draft(draft: Dictionary) -> void:
	_draft = draft.duplicate(true)
	if not is_node_ready():
		return
	_is_refreshing = true
	for key: String in _fields:
		_fields[key].text = str(_draft.get(key, ""))
	_enabled.set_pressed_no_signal(bool(_draft.get("enabled", false)))
	_enabled.queue_redraw()
	var capabilities := _get_capabilities()
	_json_toggle.set_pressed_no_signal(bool(capabilities.get("can_use_json", false)))
	_json_toggle.queue_redraw()
	_thinking_toggle.set_pressed_no_signal(bool(capabilities.get("can_enable_thinking", false)))
	_thinking_toggle.queue_redraw()
	_params_edit.text = str(_draft.get("params_text", "{}"))
	_sync_fields_visibility()
	_is_refreshing = false


func set_editable(is_editable: bool) -> void:
	_enabled.disabled = not is_editable
	for field: LineEdit in _fields.values():
		field.editable = is_editable
	_params_edit.editable = is_editable
	for control: BaseButton in [_json_toggle, _thinking_toggle, _test_button]:
		control.disabled = not is_editable
	_copy_slot.disabled = not is_editable or not _has_copy_sources
	_copy_button.disabled = not is_editable or not _has_copy_sources


func show_error(text: String) -> void:
	_set_card_status(text)


func _populate_chips() -> void:
	for child in _chips_row.get_children():
		_chips_row.remove_child(child)
		child.queue_free()
	_chips_row.add_child(SettingsUiFactory.make_badge(str(_purpose.get("model_kind", "llm")).to_upper()))
	if bool(_purpose.get("requires_json", false)):
		_chips_row.add_child(SettingsUiFactory.make_badge("需要 JSON"))
	if bool(_purpose.get("requires_thinking", false)):
		_chips_row.add_child(SettingsUiFactory.make_badge("需要思考功能"))


func _populate_copy_sources() -> void:
	var options: Array[Dictionary] = []
	var own_id := str(_purpose.get("id", ""))
	for purpose: Dictionary in _purposes:
		var source_id := str(purpose.get("id", ""))
		if source_id.is_empty() or source_id == own_id:
			continue
		options.append({"id": source_id, "label": str(purpose.get("name", source_id))})
	var error := _copy_slot.set_items(options)
	_has_copy_sources = error == OK and not options.is_empty()
	_copy_slot.disabled = not _has_copy_sources
	_copy_button.disabled = not _has_copy_sources
	if error != OK:
		_set_card_status("复制来源加载失败。")


func _get_capabilities() -> Dictionary:
	var capabilities: Variant = _draft.get("model_capabilities")
	return capabilities if capabilities is Dictionary else {}


func _on_line_edit_text_changed(_text: String) -> void:
	_emit_draft_edited()


func _on_enabled_toggled(_is_pressed: bool) -> void:
	_emit_draft_edited()
	commit_requested.emit(str(_purpose.get("id", "")))


func _on_capability_toggled(_is_pressed: bool) -> void:
	_emit_draft_edited()
	commit_requested.emit(str(_purpose.get("id", "")))


func _on_params_edit_text_changed() -> void:
	_emit_draft_edited()


func _on_field_focus_exited() -> void:
	_emit_draft_edited()
	commit_requested.emit(str(_purpose.get("id", "")))


func _on_copy_button_pressed() -> void:
	var source_id := _copy_slot.get_selected_id()
	var own_id := str(_purpose.get("id", ""))
	if _copy_button.disabled or not _has_copy_sources or source_id.is_empty() or source_id == own_id:
		return
	copy_requested.emit(own_id, source_id)


func _on_test_button_pressed() -> void:
	if _can_test and not _test_button.disabled:
		test_requested.emit(str(_purpose.get("id", "")), _draft.duplicate(true))


func _on_theme_changed() -> void:
	if not is_node_ready():
		return
	var is_dark := (
		get_theme_color("font_color", "SettingsFieldLabel").get_luminance() > DARK_TEXT_LUMINANCE_THRESHOLD
	)
	if _is_dark == is_dark:
		return
	_is_dark = is_dark
	SettingsUiFactory.apply_dark_surfaces(_chips_row, is_dark)


func _emit_draft_edited() -> void:
	if _is_refreshing:
		return
	for key: String in _fields:
		_draft[key] = _fields[key].text
	_draft["enabled"] = _enabled.button_pressed
	var capabilities := _get_capabilities()
	capabilities["can_use_json"] = _json_toggle.button_pressed
	capabilities["can_enable_thinking"] = _thinking_toggle.button_pressed
	_draft["model_capabilities"] = capabilities
	_draft["params_text"] = _params_edit.text
	_set_card_status("")
	edited.emit(str(_purpose.get("id", "")), _draft.duplicate(true))


func _set_card_status(text: String) -> void:
	_card_status.text = text
	_card_status.visible = not text.is_empty()
	_sync_fields_visibility()


func _sync_fields_visibility() -> void:
	_fields_box.visible = _enabled.button_pressed or not _card_status.text.is_empty()
