extends Window
## 确认、取消与可选保存操作的通用模态；每次显示时同步文案与危险操作层级。

signal confirmed
signal canceled
signal custom_action_requested(action: String)

const ModalExclusivePolicy = preload("res://src/ui/modal_exclusive_policy.gd")
const ModalWindowLayout = preload("res://src/ui/modal_window_layout.gd")
const UiMotion = preload("res://src/ui/ui_motion.gd")

const ACTION_SAVE := "save"

@export_multiline var dialog_text := ""
@export var ok_button_text := "确认"
@export var cancel_button_text := "取消"
@export var should_show_save := false
@export var is_destructive := false

var _is_fitting := false
var _refine_nonce := 0

@onready var _panel: PanelContainer = %Panel
@onready var _title_label: Label = %DecisionTitle
@onready var _message: Label = %Message
@onready var _cancel_button: Button = %Cancel
@onready var _save_button: Button = %SaveAndClose
@onready var _confirm_button: Button = %Confirm


func _ready() -> void:
	_confirm_button.pressed.connect(_on_confirm_pressed)
	_cancel_button.pressed.connect(_on_cancel_pressed)
	_save_button.pressed.connect(_on_save_pressed)
	close_requested.connect(_on_window_close_requested)
	visibility_changed.connect(_on_visibility_changed)
	UiMotion.bind_interactive_cursors(self)
	_on_visibility_changed()


func _input(event: InputEvent) -> void:
	ModalWindowLayout.handle_cancel(self, event, _cancel)


## 等待布局稳定后只精修当前显示代次；布局器负责检查离树、隐藏与代次失效。
func refine_modal_height_async() -> void:
	var token := _refine_nonce
	var is_current: Callable = func() -> bool: return token == _refine_nonce
	await ModalWindowLayout.refine_after_layout_async(self, _panel, _message, is_current)


func get_cancel_button() -> Button:
	return _cancel_button


func _on_visibility_changed() -> void:
	_refine_nonce += 1
	if not visible:
		return
	_message.text = dialog_text
	_title_label.text = title
	_confirm_button.text = ok_button_text
	_cancel_button.text = cancel_button_text
	_save_button.visible = should_show_save
	_apply_action_hierarchy()
	ModalExclusivePolicy.activate(self)
	if not _is_fitting:
		_is_fitting = true
		ModalWindowLayout.present(self, _panel, _message)
		_is_fitting = false
	_focus_cancel.call_deferred()


func _apply_action_hierarchy() -> void:
	_confirm_button.theme_type_variation = &"SettingsDangerButton" if is_destructive else &"SettingsPrimaryButton"
	_cancel_button.theme_type_variation = &"SettingsPrimaryButton" if is_destructive else &"SettingsButton"


func _on_confirm_pressed() -> void:
	hide()
	confirmed.emit()


func _on_save_pressed() -> void:
	hide()
	custom_action_requested.emit(ACTION_SAVE)


func _on_cancel_pressed() -> void:
	_cancel()


func _on_window_close_requested() -> void:
	_cancel()


func _cancel() -> void:
	hide()
	canceled.emit()


func _focus_cancel() -> void:
	if is_inside_tree() and visible:
		_cancel_button.grab_focus()
