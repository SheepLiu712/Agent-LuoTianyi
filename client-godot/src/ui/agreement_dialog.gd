extends Window
const Document = preload("res://src/domain/agreement_document.gd")
const SigningGate = preload("res://src/domain/signing_gate.gd")
const Renderer = preload("res://src/ui/agreement_renderer.gd")
const ModalStack = preload("res://src/ui/modal_stack.gd")
const DEFAULT_WINDOW_SIZE := Vector2i(720, 620)
const MIN_WINDOW_SIZE := Vector2i(520, 440)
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
var _ui_style: RefCounted

func set_ui_style(style: RefCounted) -> void:
	if _ui_style != null and _ui_style.style_changed.is_connected(_apply_ui_style):
		_ui_style.style_changed.disconnect(_apply_ui_style)
	_ui_style = style
	if _ui_style != null and not _ui_style.style_changed.is_connected(_apply_ui_style):
		_ui_style.style_changed.connect(_apply_ui_style)
	if is_node_ready():
		_apply_ui_style()

func setup(loader: Callable, require_signature: bool = false) -> void:
	_loader = loader
	signing = require_signature
	transient = signing
	exclusive = signing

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
	_apply_ui_style()
	_refresh()

func _exit_tree() -> void:
	if _ui_style != null and _ui_style.style_changed.is_connected(_apply_ui_style):
		_ui_style.style_changed.disconnect(_apply_ui_style)

func _apply_ui_style() -> void:
	if not is_node_ready():
		return
	var dark: bool = _ui_style != null and _ui_style.has_method("is_dark") and _ui_style.is_dark()
	var panel_box := %Panel.get_theme_stylebox("panel").duplicate() as StyleBoxFlat
	if panel_box != null:
		panel_box.bg_color = Color("131d25") if dark else Color("f2f8fc")
		%Panel.add_theme_stylebox_override("panel", panel_box)
	%AgreementTitle.add_theme_color_override("font_color", Color("e6eef5") if dark else Color("1f3340"))
	%Version.add_theme_color_override("font_color", Color("9fb2bf") if dark else Color("526470"))
	%Body.add_theme_color_override("default_color", Color("dde8f0") if dark else Color("1f3340"))
	%Hint.add_theme_color_override("font_color", Color("9fb2bf") if dark else Color("526470"))
	%Notice.add_theme_color_override("font_color", Color("ff8f85") if dark else Color(0.65, 0.16, 0.12, 1))

func open() -> void:
	transient = signing
	exclusive = signing
	%Panel.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	if DisplayServer.get_name() != "headless":
		borderless = false
		unresizable = false
		transparent_bg = false
		transparent = false
	if mode == Window.MODE_MINIMIZED:
		mode = Window.MODE_WINDOWED
	_apply_window_geometry()
	_apply_ui_style()
	show()
	grab_focus()
	if signing:
		ModalStack.activate(self)
	reload_document()

func _apply_window_geometry() -> void:
	var target_min := MIN_WINDOW_SIZE
	var target_size := DEFAULT_WINDOW_SIZE
	var usable := Rect2i()
	if DisplayServer.get_name() != "headless" and DisplayServer.get_screen_count() > 0:
		var screen_idx := clampi(current_screen, 0, DisplayServer.get_screen_count() - 1)
		usable = DisplayServer.screen_get_usable_rect(screen_idx)
		if usable.size.x > 0 and usable.size.y > 0:
			target_min = Vector2i(mini(MIN_WINDOW_SIZE.x, usable.size.x), mini(MIN_WINDOW_SIZE.y, usable.size.y))
			target_size = Vector2i(
				clampi(DEFAULT_WINDOW_SIZE.x, target_min.x, usable.size.x),
				clampi(DEFAULT_WINDOW_SIZE.y, target_min.y, usable.size.y),
			)
	min_size = target_min
	size = target_size
	if DisplayServer.get_name() == "headless":
		return
	var anchor_rect := usable
	var parent_node := get_parent()
	if parent_node != null:
		var host := parent_node.get_window()
		if host != null and host != self and host.mode != Window.MODE_MINIMIZED and host.size.x > 0 and host.size.y > 0:
			anchor_rect = Rect2i(host.position, host.size)
	if anchor_rect.size.x > 0 and anchor_rect.size.y > 0:
		var target_pos := anchor_rect.position + (anchor_rect.size - target_size) / 2
		if usable.size.x > 0 and usable.size.y > 0:
			target_pos.x = clampi(target_pos.x, usable.position.x, maxi(usable.position.x, usable.end.x - target_size.x))
			target_pos.y = clampi(target_pos.y, usable.position.y, maxi(usable.position.y, usable.end.y - target_size.y))
		position = target_pos

func reload_document(notice: String = "") -> void:
	if _loading or gate.status == SigningGate.GateStatus.SUBMITTING: return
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
	%Confirm.text = gate.get_confirm_text()
	%Close.disabled = gate.status == SigningGate.GateStatus.SUBMITTING
	%Close.text = reject_text if signing else "关闭"
	%Retry.visible = gate.status == SigningGate.GateStatus.LOAD_FAILED
	%Retry.disabled = _loading or gate.status == SigningGate.GateStatus.SUBMITTING
	%Hint.visible = signing
	%Hint.text = gate.get_hint_text() if signing else ""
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
	if gate.status == SigningGate.GateStatus.SUBMITTING: return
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
