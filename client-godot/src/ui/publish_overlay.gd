extends Control

signal close_requested
signal published(id: String)

const DynamicsController = preload("res://src/session/dynamics_controller.gd")
const DraftStore = preload("res://src/storage/draft_store.gd")
const DraftAutosave = preload("res://src/ui/draft_autosave.gd")
const ErrorDialog = preload("res://src/ui/error_dialog.gd")
const UiMotion = preload("res://src/ui/ui_motion.gd")
const UiStyleController = preload("res://src/application/ui_style_controller.gd")

const DRAFT_KEY := "dynamics.publish"
const REVEAL_TRAVEL_Y := -6.0
const REVEAL_DURATION := 0.20
const PANEL_MAX_SIZE := Vector2(560.0, 400.0)
const PANEL_MIN_SIZE := Vector2(300.0, 240.0)
const PANEL_MARGIN := 48.0
const CODE_TIMEOUT := "TIMEOUT"
const CODE_NETWORK_ERROR := "NETWORK_ERROR"

var _controller: DynamicsController
var _drafts: DraftStore
var _scope := ""
var _text_draft: DraftAutosave
var _ui_style: UiStyleController
var _generation := 0
var _is_writing := false
var _is_discarding := false
var _has_published := false
var _discard_requested := false

@onready var _panel: PanelContainer = %Panel
@onready var _draft: TextEdit = %PublishDraft
@onready var _cancel: Button = %CancelPublish
@onready var _send: Button = %PublishButton
@onready var _status: Label = %PublishStatus
@onready var _discard_dialog: Window = %DiscardDialog


func _ready() -> void:
	close_requested.connect(_on_close_requested)
	_cancel.pressed.connect(_on_cancel_publish_pressed)
	_discard_dialog.confirmed.connect(_on_discard_confirmed)
	_send.pressed.connect(_on_publish_pressed)
	if _drafts != null and not _scope.is_empty():
		_text_draft = DraftAutosave.new()
		_text_draft.bind(_draft, _drafts, _scope, DRAFT_KEY)
	_cancel.mouse_default_cursor_shape = Control.CURSOR_POINTING_HAND
	_send.mouse_default_cursor_shape = Control.CURSOR_POINTING_HAND
	UiMotion.bind_tactile_press(_send, _get_ui_style)
	resized.connect(_layout_panel)
	_layout_panel()


func _exit_tree() -> void:
	_generation += 1
	_discard_requested = true
	if not _is_discarding and not _has_published:
		flush_drafts()
	if _text_draft != null:
		_text_draft.dispose()


func _input(event: InputEvent) -> void:
	if is_visible_in_tree() and event is InputEventKey and event.pressed and not event.echo:
		if event.keycode == KEY_TAB:
			get_viewport().set_input_as_handled()
			_cycle_focus(event.shift_pressed)
			return
	if (
		is_visible_in_tree()
		and not _discard_dialog.visible
		and event.is_action_pressed("ui_cancel")
	):
		get_viewport().set_input_as_handled()
		close_requested.emit()


func set_ui_style(style: UiStyleController) -> void:
	_ui_style = style


func setup(controller: DynamicsController, drafts: DraftStore = null, scope: String = "") -> void:
	_controller = controller
	_drafts = drafts
	_scope = scope


func open() -> void:
	show()
	_layout_panel()
	UiMotion.reveal_overlay(_panel, Vector2(0.5, 0.5), REVEAL_TRAVEL_Y, REVEAL_DURATION, _ui_style)
	_draft.grab_focus()


func is_dirty() -> bool:
	return _is_writing or not _draft.text.is_empty()


func flush_drafts() -> bool:
	if _text_draft == null:
		return true
	return bool(_text_draft.flush())


func loss_warnings() -> Array[String]:
	var warnings: Array[String] = []
	if _drafts == null or _scope.is_empty():
		if is_dirty():
			warnings.append("动态发布草稿")
		return warnings
	if _is_writing:
		warnings.append("动态正在发布，退出后结果可能未确认")
	if (
		not _draft.text.strip_edges().is_empty()
		and _text_draft != null
		and _text_draft.has_failure()
	):
		warnings.append("动态发布草稿保存失败")
	return warnings


func clear_drafts() -> void:
	_generation += 1
	_discard_requested = true
	_is_discarding = true
	_draft.clear()
	if _text_draft != null:
		_text_draft.clear()


func _on_cancel_publish_pressed() -> void:
	close_requested.emit()


func _on_close_requested() -> void:
	if _is_writing:
		_set_status("正在发布，请稍候…")
		return
	flush_drafts()
	if is_dirty():
		_discard_dialog.popup_centered()
		_discard_dialog.get_cancel_button().grab_focus()
		return
	queue_free()


func _on_discard_confirmed() -> void:
	clear_drafts()
	queue_free()


func _on_publish_pressed() -> void:
	_publish_async()


func _publish_async() -> void:
	if _is_writing:
		return
	_is_writing = true
	_send.disabled = true
	_cancel.disabled = true
	_draft.editable = false
	_set_status("正在发布…")
	var generation := _generation
	var content := _draft.text
	var result: Dictionary = await _controller.publish_async(content)
	if (
		_discard_requested
		or generation != _generation
		or not is_instance_valid(self)
		or not is_inside_tree()
	):
		return
	_is_writing = false
	_send.disabled = false
	_cancel.disabled = false
	_draft.editable = true
	if bool(result.get("ok", false)):
		_draft.clear()
		if _text_draft != null:
			_text_draft.clear()
		_has_published = true
		var data: Variant = result.get("data", {})
		var item_id := str(data.get("item_id", "")) if data is Dictionary else ""
		published.emit(item_id)
		queue_free()
		return
	_set_status("")
	var code := str(result.get("code", ""))
	if code in [CODE_TIMEOUT, CODE_NETWORK_ERROR]:
		ErrorDialog.present(self, "发布结果不确定，请先刷新核实；草稿已保留。")
	elif code == DynamicsController.CODE_INVALID_INPUT:
		ErrorDialog.present(self, "发布内容不能为空。")
	else:
		ErrorDialog.present(self, "发布失败，草稿已保留。")


func _layout_panel() -> void:
	if not is_node_ready() or size.x <= 0.0 or size.y <= 0.0:
		return
	_panel.custom_minimum_size = Vector2(
		minf(PANEL_MAX_SIZE.x, maxf(PANEL_MIN_SIZE.x, size.x - PANEL_MARGIN)),
		minf(PANEL_MAX_SIZE.y, maxf(PANEL_MIN_SIZE.y, size.y - PANEL_MARGIN))
	)


func _set_status(text: String) -> void:
	_status.text = text
	_status.visible = not text.is_empty()


func _get_ui_style() -> UiStyleController:
	return _ui_style


## 浮层内循环焦点，避免 Tab 走到被遮罩的动态列表。
func _cycle_focus(reverse: bool) -> void:
	var controls: Array[Control] = [_draft, _cancel, _send]
	var current := get_viewport().gui_get_focus_owner()
	var index := controls.find(current)
	if reverse:
		index = controls.size() - 1 if index <= 0 else index - 1
	else:
		index = 0 if index < 0 or index >= controls.size() - 1 else index + 1
	controls[index].grab_focus()
