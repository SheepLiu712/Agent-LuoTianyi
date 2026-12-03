extends Control
## 相处偏好页：编辑关系预设与自定义内容，显示加载错误，并保留保存失败的草稿。

signal dirty_changed

const PreferencesController = preload("res://src/session/preferences_controller.gd")
const UiStyleController = preload("res://src/application/ui_style_controller.gd")
const UnifiedDropdown = preload("res://src/ui/unified_dropdown.gd")
const ToggleSwitch = preload("res://src/ui/toggle_switch.gd")
const ToastOverlay = preload("res://src/ui/toast_overlay.gd")
const StatusBanner = preload("res://src/ui/status_banner.gd")
const ErrorDialog = preload("res://src/ui/error_dialog.gd")
const SettingsUiFactory = preload("res://src/ui/settings_ui_factory.gd")
const SECTION_ID := "preferences"
const RESULT_ID := "相处模式"
const CODE_CANCELLED := "CANCELLED"
const CODE_BUSY := "BUSY"
const PRESET_VALUES := {
	"relationship": {"friend": "朋友", "confidant": "知己", "idol": "偶像", "partner": "搭档", "family": "家人"},
	"speaking_style": {"lively": "活泼可爱", "gentle": "温柔可人", "quiet": "文静恬淡"},
}
const DEFAULT_PRESET_ID := {"relationship": "friend", "speaking_style": "lively"}

var _controller: PreferencesController
var _ui_style: UiStyleController
var _line_fields: Dictionary[String, LineEdit] = {}
var _text_fields: Dictionary[String, TextEdit] = {}
var _selectors: Dictionary[String, UnifiedDropdown] = {}
var _custom_toggles: Dictionary[String, ToggleSwitch] = {}
var _custom_mode: Dictionary[String, bool] = {"relationship": false, "speaking_style": false}
var _is_refreshing := false
var _is_saving := false
var _autosave_running := false
var _autosave_pending := false
var _generation := 0
var _last_error_code := ""
var _last_phase: int = PreferencesController.Phase.IDLE
var _was_dirty := false

@onready var _toast: ToastOverlay = %Toast
@onready var _load_banner: StatusBanner = %LoadErrorBanner


func _ready() -> void:
	_build_field_bindings()
	_apply_ui_style()
	_bind_controller()
	_on_controller_state_changed(_controller.get_state() if _controller != null else {})


func _exit_tree() -> void:
	_generation += 1
	_disconnect_controller()


func setup(controller: PreferencesController) -> void:
	if controller == _controller:
		return
	_generation += 1
	_is_saving = false
	_disconnect_controller()
	if is_instance_valid(_controller) and _controller.get_parent() == self:
		remove_child(_controller)
		_controller.queue_free()
	_controller = controller
	_last_phase = PreferencesController.Phase.IDLE
	_was_dirty = false
	_last_error_code = ""
	_custom_mode = {"relationship": false, "speaking_style": false}
	if is_node_ready():
		_bind_controller()
		_on_controller_state_changed(_controller.get_state() if _controller != null else {})


func set_ui_style(ui_style: UiStyleController) -> void:
	_ui_style = ui_style
	if is_node_ready():
		_apply_ui_style()


func is_dirty() -> bool:
	return _controller != null and bool(_controller.get_state().get("dirty", false))


func discard_changes() -> void:
	if _controller != null and not _is_saving:
		_controller.discard()


func is_data_settled() -> bool:
	if _controller == null:
		return false
	var phase := int(_controller.get_state().get("phase", PreferencesController.Phase.IDLE))
	return phase not in [PreferencesController.Phase.IDLE, PreferencesController.Phase.LOADING]


## 再次显示页面时可重试加载；控制器自行管理即发即忘请求的代际与退出取消。
func retry_if_failed() -> void:
	if _controller != null and _controller.get_state().get("phase") == PreferencesController.Phase.ERROR:
		_controller.reload_async()


func save_changes_async() -> Dictionary:
	if _is_saving:
		return _save_result(false, CODE_BUSY)
	if not is_dirty():
		return {"ok": true, "results": []}
	var controller := _controller
	var generation := _generation
	_is_saving = true
	await controller.save_async()
	if (
		not is_inside_tree()
		or is_queued_for_deletion()
		or generation != _generation
		or not is_instance_valid(controller)
		or controller != _controller
	):
		return _save_result(false, CODE_CANCELLED)
	_is_saving = false
	var state := controller.get_state()
	if state.get("phase") != PreferencesController.Phase.READY:
		return _save_result(false, CODE_CANCELLED)
	return _save_result(not bool(state.get("dirty", false)), str(state.get("code", "")))


func flush_pending_changes_async() -> bool:
	var guard := 0
	while _autosave_running and guard < 600:
		await get_tree().process_frame
		guard += 1
	if _controller == null or not is_dirty():
		return true
	var result := await save_changes_async()
	return bool(result.get("ok", false))


func _build_field_bindings() -> void:
	_line_fields = {"relationship": %RelationshipField, "speaking_style": %SpeakingStyleField}
	_text_fields = {"personality_text": %PersonalityField, "custom_context": %CustomContextField}
	_selectors = {"relationship": %RelationshipPresets, "speaking_style": %SpeakingStylePresets}
	_custom_toggles = {"relationship": %RelationshipCustomToggle, "speaking_style": %SpeakingStyleCustomToggle}
	for field: LineEdit in _line_fields.values():
		field.text_changed.connect(_on_field_text_changed)
		field.focus_exited.connect(_on_field_focus_exited)
		field.text_submitted.connect(func(_text: String) -> void: _on_field_focus_exited())
	for field: TextEdit in _text_fields.values():
		field.text_changed.connect(_on_field_text_changed)
		field.focus_exited.connect(_on_field_focus_exited)
	for field: String in _custom_toggles:
		_custom_toggles[field].toggled.connect(_on_custom_toggled.bind(field))
	for field: String in _selectors:
		var presets := _selectors[field]
		var values: Dictionary = PRESET_VALUES.get(field, {})
		var options: Array[Dictionary] = []
		for id: String in values:
			options.append({"id": id, "label": values.get(id, "")})
		presets.set_items(options)
		presets.activated.connect(_on_preset_selected.bind(field))
	_load_banner.action_pressed.connect(_on_load_banner_action_pressed)


func _bind_controller() -> void:
	if _controller == null:
		return
	if _controller.get_parent() == null:
		add_child(_controller)
	if not _controller.state_changed.is_connected(_on_controller_state_changed):
		_controller.state_changed.connect(_on_controller_state_changed)


func _disconnect_controller() -> void:
	if is_instance_valid(_controller) and _controller.state_changed.is_connected(_on_controller_state_changed):
		_controller.state_changed.disconnect(_on_controller_state_changed)


func _apply_ui_style() -> void:
	_toast.set_ui_style(_ui_style)
	_load_banner.set_ui_style(_ui_style)


func _on_field_text_changed(_text: String = "") -> void:
	if _is_refreshing or _controller == null:
		return
	var fields: Dictionary = {}
	for key: String in _line_fields:
		fields[key] = _line_fields[key].text
	for key: String in _text_fields:
		fields[key] = _text_fields[key].text
	_controller.edit(fields)


func _on_field_focus_exited() -> void:
	_on_field_text_changed()
	_request_autosave()


func _request_autosave() -> void:
	if _controller == null or not is_dirty():
		return
	if _autosave_running:
		_autosave_pending = true
		return
	_run_autosave()


func _run_autosave() -> void:
	_autosave_running = true
	var controller := _controller
	await controller.save_async()
	_autosave_running = false
	if not is_inside_tree() or _controller != controller:
		return
	if _autosave_pending:
		_autosave_pending = false
		_request_autosave()


func _on_controller_state_changed(state: Dictionary) -> void:
	if not is_inside_tree():
		return
	var phase := int(state.get("phase", PreferencesController.Phase.IDLE))
	if phase == PreferencesController.Phase.IDLE and _is_saving:
		_generation += 1
		_is_saving = false
	var is_ready := phase == PreferencesController.Phase.READY
	var is_dirty_state := bool(state.get("dirty", false))
	var should_sync_mode := (
		is_ready and (_last_phase != PreferencesController.Phase.READY or (not is_dirty_state and _was_dirty))
	)
	_is_refreshing = true
	_sync_fields(state.get("fields", {}), is_ready)
	for field: String in _custom_toggles:
		var value := _line_fields[field].text
		var is_custom := not value.is_empty() and not _is_preset_value(field, value)
		if should_sync_mode or is_custom:
			_custom_mode[field] = is_custom
		_apply_custom_mode_ui(field, is_ready)
	_update_presets(is_ready)
	_is_refreshing = false
	_update_notice(state)
	_last_phase = phase
	_was_dirty = is_dirty_state
	dirty_changed.emit()


func _sync_fields(fields: Dictionary, is_ready: bool) -> void:
	for key: String in _line_fields:
		var field := _line_fields[key]
		var value := str(fields.get(key, ""))
		if field.text != value:
			field.text = value
		field.editable = is_ready
	for key: String in _text_fields:
		var field := _text_fields[key]
		var value := str(fields.get(key, ""))
		if field.text != value:
			field.text = value
		field.editable = is_ready


func _is_preset_value(field: String, value: String) -> bool:
	var values: Dictionary = PRESET_VALUES.get(field, {})
	return values.values().has(value)


func _apply_custom_mode_ui(field: String, is_ready: bool) -> void:
	var is_custom := bool(_custom_mode.get(field, false))
	var toggle := _custom_toggles[field]
	toggle.disabled = not is_ready
	toggle.set_pressed_no_signal(is_custom)
	_selectors[field].visible = not is_custom
	_selectors[field].disabled = not is_ready
	_line_fields[field].visible = is_custom
	_line_fields[field].editable = is_ready


func _on_custom_toggled(is_enabled: bool, field: String) -> void:
	if not _can_edit():
		return
	_custom_mode[field] = is_enabled
	_apply_custom_mode_ui(field, true)
	if is_enabled:
		if _line_fields[field].is_visible_in_tree():
			_line_fields[field].grab_focus()
			_line_fields[field].select_all()
		return
	var values: Dictionary = PRESET_VALUES.get(field, {})
	var current_text := _line_fields[field].text
	for id: String in values:
		if values.get(id) == current_text:
			_selectors[field].set_selected_id(id)
			return
	_on_preset_selected(str(DEFAULT_PRESET_ID.get(field, "")), field)


func _can_edit() -> bool:
	return (
		not _is_refreshing
		and _controller != null
		and _controller.get_state().get("phase") == PreferencesController.Phase.READY
	)


func _update_notice(state: Dictionary) -> void:
	var phase := int(state.get("phase", PreferencesController.Phase.IDLE))
	var code := str(state.get("code", ""))
	_toast.clear()
	if phase == PreferencesController.Phase.ERROR:
		_load_banner.set_status("相处偏好加载失败，可点击重试或重新打开设置。", StatusBanner.StatusKind.ERROR, "重试加载")
		_toast.show_kind(
			"相处偏好加载失败，请重新打开设置重试。", ToastOverlay.KIND_ERROR, ToastOverlay.DEFAULT_SECONDS
		)
		return
	_load_banner.clear_status()
	if phase == PreferencesController.Phase.READY and code not in [PreferencesController.CODE_OK, ""]:
		if code != _last_error_code:
			_last_error_code = code
			ErrorDialog.present(self, "偏好保存失败，修改已保留。")
	else:
		_last_error_code = ""


func _update_presets(is_ready: bool) -> void:
	for field: String in _selectors:
		var presets := _selectors[field]
		presets.disabled = not is_ready
		presets.clear_selection()
		var values: Dictionary = PRESET_VALUES.get(field, {})
		for id: String in values:
			if values.get(id) == _line_fields[field].text:
				presets.set_selected_id(id)
				break


func _on_preset_selected(id: String, field: String) -> void:
	if not _can_edit():
		return
	var values: Dictionary = PRESET_VALUES.get(field, {})
	_custom_mode[field] = false
	_selectors[field].set_selected_id(id)
	_is_refreshing = true
	_line_fields[field].text = str(values.get(id, ""))
	_is_refreshing = false
	_on_field_text_changed()
	_request_autosave()


func _on_load_banner_action_pressed() -> void:
	# 不等待；控制器在 reload_async 内管理请求代际和退出取消。
	if _controller != null:
		_controller.reload_async()


func _save_result(is_ok: bool, code: String) -> Dictionary:
	return {"ok": is_ok, "results": [{"section": SECTION_ID, "id": RESULT_ID, "ok": is_ok, "code": code}]}
