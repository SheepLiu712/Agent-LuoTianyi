extends Window
const Document = preload("res://src/domain/agreement_document.gd")
const SigningGate = preload("res://src/domain/signing_gate.gd")
const Renderer = preload("res://src/ui/agreement_renderer.gd")
const ModalLayout = preload("res://src/ui/modal_window_layout.gd")
const ModalStack = preload("res://src/ui/modal_stack.gd")
signal submit_requested(version: String)
signal closed(accepted: bool)
var gate := SigningGate.new()
var version := ""
var signing := false
var _loader: Callable
var _loading := false
var _generation := 0
var _application_active := true
var _layout_pending := false
var _notice := ""
var reject_text := "不同意，返回"
var user_closed := false

func setup(loader: Callable, require_signature: bool = false) -> void:
	_loader = loader
	signing = require_signature

func set_reject_text(text: String) -> void:
	reject_text = text
	if is_node_ready(): _refresh()

func _ready() -> void:
	%Close.pressed.connect(func(): request_close(true))
	%Retry.pressed.connect(reload_document)
	%Confirm.pressed.connect(_confirm)
	close_requested.connect(func(): request_close(true))
	focus_exited.connect(func(): gate.pause())
	visibility_changed.connect(func():
		if not visible: gate.pause())
	%Body.get_v_scroll_bar().value_changed.connect(func(_value): _observe_scroll())
	%Body.resized.connect(_queue_layout)
	_refresh()

func open() -> void:
	ModalLayout.present(self, %Panel, null, 320, Vector2i(620, 560))
	ModalStack.activate(self)
	reload_document()

func reload_document(notice: String = "") -> void:
	if _loading or gate.status == "submitting": return
	_generation += 1
	var generation := _generation
	_loading = true
	_notice = notice
	version = ""
	gate.begin_loading()
	%Body.clear()
	%Version.text = ""
	%Notice.text = notice if not notice.is_empty() else "正在加载用户协议…"
	_refresh()
	var response: Dictionary = await _loader.call()
	if generation != _generation or not is_inside_tree(): return
	_loading = false
	if response.get("ok", false) and set_document(response.get("data", {})):
		return
	gate.mark_load_failed()
	%Notice.text = "用户协议加载失败，请检查网络后重试。"
	_refresh()

func set_document(payload: Dictionary) -> bool:
	var document := Document.validate(payload)
	if document.is_empty(): return false
	gate.begin_loading()
	version = document.version
	title = document.title
	%AgreementTitle.text = document.title
	%Version.text = "版本：" + version
	%Notice.text = _notice
	Renderer.render(%Body, document)
	%Body.scroll_to_line(0)
	gate.mark_loaded()
	_queue_layout()
	_refresh()
	return true

func _queue_layout() -> void:
	if _layout_pending or not is_inside_tree(): return
	_layout_pending = true
	_finish_layout.call_deferred()

func _finish_layout() -> void:
	# 富文本换行与滚动条范围需要等布局完成；中间瞬态不能算“到过底部”。
	await get_tree().process_frame
	await get_tree().process_frame
	if not is_inside_tree(): return
	_layout_pending = false
	_observe_scroll()

func _observe_scroll() -> void:
	if _layout_pending or not visible: return
	var bar: VScrollBar = %Body.get_v_scroll_bar()
	gate.observe_scroll(bar.value, maxf(0.0, bar.max_value - bar.page))
	_refresh()

func _foreground() -> bool:
	# Window.has_focus() is false for some native child windows even while the
	# modal is the active UI. Application activation plus visibility is the
	# actual foreground contract the reading gate needs.
	return visible and _application_active and not _layout_pending

func _process(_delta: float) -> void:
	if not signing or not is_node_ready(): return
	var now := Time.get_ticks_usec() / 1000000.0
	if _foreground(): gate.resume(now)
	else: gate.pause()
	gate.tick(now)
	_refresh()

func _notification(what: int) -> void:
	if what == NOTIFICATION_APPLICATION_FOCUS_OUT or what == NOTIFICATION_APPLICATION_PAUSED:
		_application_active = false
		gate.pause()
	elif what == NOTIFICATION_APPLICATION_FOCUS_IN or what == NOTIFICATION_APPLICATION_RESUMED:
		_application_active = true

func _refresh() -> void:
	%Confirm.visible = signing
	%Confirm.disabled = not gate.can_confirm()
	%Confirm.text = gate.confirm_text()
	%Close.disabled = gate.status == "submitting"
	%Close.text = reject_text if signing else "关闭"
	%Retry.visible = gate.status == "load_failed"
	%Retry.disabled = _loading or gate.status == "submitting"
	%Hint.visible = signing
	%Hint.text = gate.hint_text() if signing else ""
	%Notice.visible = not %Notice.text.is_empty()

func _confirm() -> void:
	if not signing or not gate.begin_submit(): return
	%Notice.text = ""
	_refresh()
	submit_requested.emit(version)

func finish_submit(success: bool, message: String = "") -> void:
	if success:
		hide()
		closed.emit(true)
		return
	gate.end_submit()
	%Notice.text = message
	_refresh()

func request_close(user_initiated: bool = false) -> void:
	if gate.status == "submitting": return
	user_closed = user_initiated
	_generation += 1
	_loading = false
	gate.pause()
	hide()
	closed.emit(false)

func _input(event: InputEvent) -> void:
	if visible and event.is_action_pressed("ui_cancel"):
		get_viewport().set_input_as_handled()
		request_close(true)
