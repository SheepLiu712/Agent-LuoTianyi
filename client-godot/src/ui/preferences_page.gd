extends Control
## 相处偏好页：显式提交本次修改，显示加载错误，并保留保存失败的草稿。

signal dirty_changed

const SECTION_ID := "preferences"

const PreferencesController = preload("res://src/session/preferences_controller.gd")
const UiStyleController = preload("res://src/application/ui_style_controller.gd")
var _controller: PreferencesController
var _inputs: Dictionary[String, LineEdit] = {}


func _ready() -> void:
	for key: String in PreferencesController.FIELDS:
		var row := get_node("Column/" + key + "/Box/Row")
		var field: LineEdit = row.get_node("Input")
		_inputs[key] = field
		field.text_changed.connect(_edit.bind(key))
		row.get_node("Clear").pressed.connect(_submit.bind(key, ""))
		row.get_node("Again").pressed.connect(_submit.bind("", key))
	$Column/Submit.pressed.connect(_submit.bind("", ""))
	$Column/Retry.pressed.connect(retry_if_failed)
	visibility_changed.connect(_visibility)
	_render(_controller.get_state() if _controller else {})


func setup(controller: PreferencesController) -> void:
	if _controller and _controller.state_changed.is_connected(_render):
		_controller.state_changed.disconnect(_render)
	_controller = controller
	if _controller:
		_controller.state_changed.connect(_render)
	if is_node_ready():
		_render(_controller.get_state() if _controller else {})


func set_ui_style(_style: UiStyleController) -> void:
	pass


func _visibility() -> void:
	if not _controller:
		return
	if is_visible_in_tree():
		_controller.reload_async()
	else:
		_controller.discard()


func is_dirty() -> bool:
	return _controller != null and bool(_controller.get_state().get("dirty"))


func discard_changes() -> void:
	if _controller:
		_controller.discard()


func retry_if_failed() -> void:
	if _controller and _controller.get_state().phase == PreferencesController.Phase.ERROR:
		_controller.reload_async()


func flush_pending_changes_async() -> bool:
	# 退出不能替用户提出关系约定。
	discard_changes()
	return not is_dirty()


func _edit(value: String, key: String) -> void:
	var change := {}
	change[key] = value
	_controller.edit(change)


func _submit(clear_key: String, retry_key: String) -> void:
	await _controller.save_async(clear_key, retry_key)


func _render(state: Dictionary) -> void:
	if not is_node_ready():
		return
	var ready_now: bool = state.get("phase") == PreferencesController.Phase.READY
	var feedback: Dictionary = state.get("feedback", {})
	for key: String in _inputs:
		_render_field(key, state, feedback, ready_now)
	$Column/Submit.disabled = not state.get("can_save", false)
	$Column/Retry.visible = state.get("phase") == PreferencesController.Phase.ERROR
	var personal: bool = feedback.get("source") == "tianyi"
	$Column/Bubble.visible = personal
	$Column/Bubble/Card/Reply.text = feedback.get("message", "") if personal else ""
	var notice := ""
	if state.get("phase") in [PreferencesController.Phase.SAVING, PreferencesController.Phase.LOADING]:
		notice = "请稍候…"
	elif feedback.get("agreement_change") == "exited":
		notice = "天依已退出原约定"
	elif not personal and feedback.has("message"):
		notice = "系统 · " + str(feedback.message) + " " + str(feedback.get("trace_id", ""))
	$Column/Notice.text = notice
	$Column/Notice.visible = not notice.is_empty()
	dirty_changed.emit()


func _render_field(key: String, state: Dictionary, feedback: Dictionary, enabled: bool) -> void:
	var input := _inputs[key]
	var row := input.get_parent()
	var draft: String = state.get("fields", {}).get(key, "")
	if input.text != draft:
		input.text = draft
	input.editable = enabled
	var target := "agreement" if key == "proposal" else key
	var value: Variant = state.get("effective", {}).get(target)
	row.get_node("Clear").disabled = not enabled or not value
	var refused: bool = state.get("rejected", {}).get(key) == draft
	row.get_node("Again").visible = enabled and refused
	var prefix := ""
	if feedback.get("fields", []).has(key):
		prefix = "未通过审核 · "
	elif refused:
		prefix = "未接受 · "
	elif feedback.get("decisions", {}).get(key) == "accepted":
		prefix = "已接受 · "
	var title := "当前正式约定" if key == "proposal" else "生效值"
	var fallback := "未约定" if key == "proposal" else ("你" if key == "address" else "默认")
	row.get_parent().get_node("Status").text = prefix + title + "　" + (str(value) if value else fallback)
