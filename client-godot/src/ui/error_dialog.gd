extends Window
## 按宿主窗口复用的错误队列；依次呈现、去重、等待同宿主模态结束并恢复焦点。

const ClientLog = preload("res://src/logging/client_log.gd")
const LogEvents = preload("res://src/logging/log_events.gd")
const LoginStyle = preload("res://src/ui/login_style.gd")
const ModalExclusivePolicy = preload("res://src/ui/modal_exclusive_policy.gd")
const ModalWindowLayout = preload("res://src/ui/modal_window_layout.gd")
const UiMotion = preload("res://src/ui/ui_motion.gd")

# 场景以 ext_resource 引用本脚本，故实例化时用 load，避免 preload 循环。
const SCENE_PATH := "res://scenes/ui/components/error_dialog.tscn"
const GROUP_NAME := &"error_dialog"
const DEFAULT_TITLE := "提示"
const MAX_QUEUE := 8
const DEDUPE_MS := 3000
const COMPACT_MIN_HEIGHT := 128

static var _logger_ref: WeakRef

var _queue: Array[Dictionary] = []
var _current_text := ""
var _last_text := ""
var _last_at := 0
var _return_focus: WeakRef
var _blocker: Window
var _refine_nonce := 0

@onready var _panel: PanelContainer = %Panel
@onready var _title_label: Label = %ErrorTitle
@onready var _text_label: Label = %ErrorText
@onready var _confirm_button: Button = %ErrorConfirm


func _ready() -> void:
	add_to_group(GROUP_NAME)
	_confirm_button.pressed.connect(_on_confirm_pressed)
	close_requested.connect(_on_window_close_requested)
	UiMotion.bind_interactive_cursors(self)


func _exit_tree() -> void:
	_refine_nonce += 1
	_stop_waiting_for_blocker()


func _input(event: InputEvent) -> void:
	ModalWindowLayout.handle_cancel(self, event, _dismiss)


static func present(
	source: Node,
	text: String,
	dialog_title: String = DEFAULT_TITLE,
	is_login_style: bool = false,
	is_crystal: bool = false
) -> void:
	var clean := text.strip_edges()
	if not is_instance_valid(source) or clean.is_empty() or not source.is_inside_tree():
		return
	var window: Window = source if source is Window else source.get_window()
	if window == null:
		return
	var dialog := _find_host_dialog(window)
	if dialog == null:
		dialog = (load(SCENE_PATH) as PackedScene).instantiate() as Window
		window.add_child(dialog)
	# 自身场景不能静态 preload；发现时校验这两个公共方法构成的软接口。
	dialog.call("apply_login_style", is_login_style, is_crystal)
	dialog.call("show_error", clean, dialog_title)


static func set_logger(logger: ClientLog) -> void:
	_logger_ref = weakref(logger) if logger != null else null


func apply_login_style(is_enabled: bool, is_crystal: bool = false) -> void:
	if is_enabled:
		LoginStyle.apply_dialog(_panel, [_confirm_button], is_crystal)
	else:
		LoginStyle.clear_dialog(_panel, [_confirm_button])


func show_error(text: String, dialog_title: String = DEFAULT_TITLE) -> void:
	var clean := text.strip_edges()
	if clean.is_empty() or _is_duplicate(clean):
		return
	var logger: ClientLog = _logger_ref.get_ref() as ClientLog if _logger_ref != null else null
	LogEvents.record_ui_error(logger, clean)
	_queue.append({"text": clean, "title": dialog_title})
	if _queue.size() > MAX_QUEUE:
		_queue.pop_front()
	if not visible:
		_show_next()


## 只在当前打开代次内精修高度；等待后的有效性由布局器检查。
func refine_modal_height_async() -> void:
	var token := _refine_nonce
	var is_current: Callable = func() -> bool: return token == _refine_nonce
	await ModalWindowLayout.refine_after_layout_async(self, _panel, _text_label, is_current, COMPACT_MIN_HEIGHT)


static func _find_host_dialog(window: Window) -> Window:
	for child in window.get_children():
		if (
			child is Window
			and child.is_in_group(GROUP_NAME)
			and not child.is_queued_for_deletion()
			and child.has_method("show_error")
			and child.has_method("apply_login_style")
		):
			return child
	return null


func _is_duplicate(text: String) -> bool:
	if visible and text == _current_text:
		return true
	if text == _last_text and Time.get_ticks_msec() - _last_at < DEDUPE_MS:
		return true
	return not _queue.is_empty() and str(_queue.back().get("text", "")) == text


func _show_next() -> void:
	# 隐藏与离树可在同帧触发；后到的延迟重试不能覆盖正在阅读的错误。
	if not is_inside_tree() or is_queued_for_deletion() or visible or _queue.is_empty():
		return
	var host := get_parent().get_window() if get_parent() != null else null
	var blocker := ModalExclusivePolicy.find_exclusive_child(host, self) if host != null else null
	if blocker != null:
		_wait_for_blocker(blocker)
		return
	_stop_waiting_for_blocker()
	var item: Dictionary = _queue.pop_front()
	_current_text = str(item.get("text", ""))
	_last_text = _current_text
	_last_at = Time.get_ticks_msec()
	_title_label.text = str(item.get("title", DEFAULT_TITLE))
	_text_label.text = _current_text
	var focus_owner: Control = host.gui_get_focus_owner() if host != null else null
	if focus_owner != null and (_return_focus == null or _return_focus.get_ref() == null):
		_return_focus = weakref(focus_owner)
	_refine_nonce += 1
	ModalWindowLayout.present(self, _panel, _text_label, COMPACT_MIN_HEIGHT)
	ModalExclusivePolicy.activate(self)
	_focus_confirm.call_deferred()


func _wait_for_blocker(blocker: Window) -> void:
	if _blocker == blocker:
		return
	_stop_waiting_for_blocker()
	_blocker = blocker
	_blocker.visibility_changed.connect(_on_blocker_visibility_changed)
	_blocker.tree_exited.connect(_on_blocker_tree_exited)


func _stop_waiting_for_blocker() -> void:
	if is_instance_valid(_blocker):
		if _blocker.visibility_changed.is_connected(_on_blocker_visibility_changed):
			_blocker.visibility_changed.disconnect(_on_blocker_visibility_changed)
		if _blocker.tree_exited.is_connected(_on_blocker_tree_exited):
			_blocker.tree_exited.disconnect(_on_blocker_tree_exited)
	_blocker = null


func _on_blocker_visibility_changed() -> void:
	if is_instance_valid(_blocker) and _blocker.visible:
		return
	_stop_waiting_for_blocker()
	_show_next.call_deferred()


func _on_blocker_tree_exited() -> void:
	_stop_waiting_for_blocker()
	_show_next.call_deferred()


func _on_confirm_pressed() -> void:
	_dismiss()


func _on_window_close_requested() -> void:
	_dismiss()


func _dismiss() -> void:
	hide()
	_refine_nonce += 1
	_current_text = ""
	if not _queue.is_empty():
		_show_next.call_deferred()
	else:
		_restore_focus.call_deferred()


func _focus_confirm() -> void:
	if is_inside_tree() and visible:
		_confirm_button.grab_focus()


func _restore_focus() -> void:
	if not is_inside_tree() or visible or not _queue.is_empty() or _return_focus == null:
		return
	var target: Object = _return_focus.get_ref()
	_return_focus = null
	if target is Control and target.is_inside_tree() and target.is_visible_in_tree():
		target.grab_focus()
