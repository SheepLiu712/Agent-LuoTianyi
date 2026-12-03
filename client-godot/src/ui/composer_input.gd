extends TextEdit
## 聊天输入：提交快捷键、组合输入保护、焦点移动与剪贴板图片粘贴。

signal send_requested
signal image_pasted(image: Image)

enum SendShortcut { ENTER, CTRL_ENTER }

const InputService = preload("res://src/platform/input_service.gd")

@export var input_service: InputService = InputService.new()

var _send_shortcut: SendShortcut = SendShortcut.ENTER


func _gui_input(event: InputEvent) -> void:
	var key := event as InputEventKey
	if key == null or not key.pressed or key.echo:
		return
	if _is_submit_key(key.keycode):
		_submit_key(key)
	elif key.keycode == KEY_TAB:
		_move_focus(key)
	elif _is_paste_image(key):
		var image := input_service.get_clipboard_image()
		if image == null or image.is_empty():
			return
		accept_event()
		image_pasted.emit(image)


func set_send_shortcut(mode: SendShortcut) -> void:
	_send_shortcut = SendShortcut.CTRL_ENTER if mode == SendShortcut.CTRL_ENTER else SendShortcut.ENTER


func _is_submit_key(code: int) -> bool:
	return code == KEY_ENTER or code == KEY_KP_ENTER


# TextEdit 默认把 Tab 插入正文，会让键盘用户困在输入框里。
func _move_focus(key: InputEventKey) -> void:
	accept_event()
	var next := find_prev_valid_focus() if key.shift_pressed else find_next_valid_focus()
	if next != null:
		next.grab_focus()


func _is_paste_image(key: InputEventKey) -> bool:
	return key.keycode == KEY_V and key.ctrl_pressed and input_service.has_clipboard_image()


func _submit_key(event: InputEventKey) -> void:
	var is_composing: bool = has_ime_text() or input_service.is_composing()
	if is_composing:
		return
	var should_send := event.ctrl_pressed if _send_shortcut == SendShortcut.CTRL_ENTER else not event.shift_pressed
	if should_send:
		accept_event()
		send_requested.emit()
