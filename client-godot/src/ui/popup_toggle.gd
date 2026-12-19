extends RefCounted
## 仲裁按钮按压与弹层关闭的先后顺序；宿主退出时必须调用 dispose()。

var _trigger: BaseButton
var _popup: Popup
var _has_just_dismissed := false
var _was_dismissed_on_press := false


func _init(trigger: BaseButton, popup: Popup) -> void:
	assert(trigger != null and popup != null, "PopupToggle requires a button and popup.")
	_trigger = trigger
	_popup = popup
	_popup.popup_hide.connect(_on_popup_hidden)
	_trigger.button_down.connect(_on_trigger_button_down)


## 消费本次开合请求；返回 false 时已关闭当前弹层。
func consume_open_request() -> bool:
	if not is_instance_valid(_popup):
		return false
	if _was_dismissed_on_press:
		_was_dismissed_on_press = false
		_popup.hide()
		return false
	if _popup.visible:
		_popup.hide()
		return false
	return true


## 可重复调用；解除外部节点的订阅并使后续请求失效。
func dispose() -> void:
	if is_instance_valid(_popup) and _popup.popup_hide.is_connected(_on_popup_hidden):
		_popup.popup_hide.disconnect(_on_popup_hidden)
	if is_instance_valid(_trigger) and _trigger.button_down.is_connected(_on_trigger_button_down):
		_trigger.button_down.disconnect(_on_trigger_button_down)
	_popup = null
	_trigger = null
	_has_just_dismissed = false
	_was_dismissed_on_press = false


func _on_trigger_button_down() -> void:
	_was_dismissed_on_press = _popup.visible or _has_just_dismissed


func _on_popup_hidden() -> void:
	_has_just_dismissed = true
	_clear_dismissal.call_deferred()


func _clear_dismissal() -> void:
	_has_just_dismissed = false
