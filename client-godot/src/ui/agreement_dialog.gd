extends Window
## 协议查阅与签署窗口；加载和排版分别以代际隔离，阅读门禁只统计前台稳定布局的时间。

signal submit_requested(version: String)
signal closed(is_accepted: bool)

const Document = preload("res://src/domain/agreement_document.gd")
const SigningGate = preload("res://src/domain/signing_gate.gd")
const WindowSystem = preload("res://src/platform/window_system.gd")
const UiStyleController = preload("res://src/application/ui_style_controller.gd")
const Tokens = preload("res://src/ui/design_tokens.gd")
const Renderer = preload("res://src/ui/agreement_renderer.gd")
const ModalExclusivePolicy = preload("res://src/ui/modal_exclusive_policy.gd")

const DEFAULT_WINDOW_SIZE := Vector2i(720, 620)
const MIN_WINDOW_SIZE := Vector2i(520, 440)
const LAYOUT_SETTLE_FRAMES := 2
const MICROSECONDS_PER_SECOND := 1000000.0
const CANCEL_ACTION := &"ui_cancel"

@export var window_system: WindowSystem = WindowSystem.new()

var gate: SigningGate = SigningGate.new()
var version: String = ""
var is_signature_required: bool = false
var reject_text: String = "不同意，返回"
var is_user_closed: bool = false

var _loader: Callable
var _is_loading: bool = false
var _generation: int = 0
var _layout_epoch: int = 0
var _is_application_active: bool = true
var _is_layout_pending: bool = false
var _notice: String = ""
var _ui_style: UiStyleController

@onready var _panel: PanelContainer = %Panel
@onready var _title_label: Label = %AgreementTitle
@onready var _version_label: Label = %Version
@onready var _notice_label: Label = %Notice
@onready var _body: RichTextLabel = %Body
@onready var _hint: Label = %Hint
@onready var _retry_button: Button = %Retry
@onready var _close_button: Button = %Close
@onready var _confirm_button: Button = %Confirm


func _enter_tree() -> void:
	_connect_style()


func _ready() -> void:
	_close_button.pressed.connect(_on_close_pressed)
	_retry_button.pressed.connect(_on_retry_pressed)
	_confirm_button.pressed.connect(_on_confirm_pressed)
	close_requested.connect(_on_window_close_requested)
	focus_exited.connect(_on_window_focus_exited)
	visibility_changed.connect(_on_visibility_changed)
	_body.get_v_scroll_bar().value_changed.connect(_on_body_scroll_changed)
	_body.resized.connect(_on_body_resized)
	_apply_ui_style()
	_refresh()


func _exit_tree() -> void:
	_cancel_pending_work()
	_disconnect_style()


func _process(_delta: float) -> void:
	if not is_signature_required or not is_node_ready():
		return
	var now := Time.get_ticks_usec() / MICROSECONDS_PER_SECOND
	if _is_foreground():
		gate.resume(now)
	else:
		gate.pause()
	gate.tick(now)
	_refresh()


func _notification(what: int) -> void:
	if what == NOTIFICATION_APPLICATION_FOCUS_OUT or what == NOTIFICATION_APPLICATION_PAUSED:
		_is_application_active = false
		gate.pause()
	elif what == NOTIFICATION_APPLICATION_FOCUS_IN or what == NOTIFICATION_APPLICATION_RESUMED:
		_is_application_active = true


func _input(event: InputEvent) -> void:
	if visible and event.is_action_pressed(CANCEL_ACTION):
		get_viewport().set_input_as_handled()
		request_close(true)


func set_ui_style(style: UiStyleController) -> void:
	_disconnect_style()
	_ui_style = style
	_connect_style()
	_apply_ui_style()


func setup(loader: Callable, should_require_signature: bool = false) -> void:
	_loader = loader
	is_signature_required = should_require_signature
	_sync_modal_flags()


func set_reject_text(text: String) -> void:
	reject_text = text
	if is_node_ready():
		_refresh()


func open() -> void:
	is_user_closed = false
	_sync_modal_flags()
	_panel.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	if not window_system.is_headless():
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
	if is_signature_required:
		ModalExclusivePolicy.activate(self)
	reload_document_async()


func reload_document_async(notice: String = "") -> void:
	if _is_loading or gate.status == SigningGate.GateStatus.SUBMITTING:
		return
	_generation += 1
	var generation := _generation
	_is_loading = true
	_invalidate_layout()
	_notice = notice
	version = ""
	gate.begin_loading()
	_body.clear()
	_version_label.text = ""
	_notice_label.text = notice if not notice.is_empty() else "正在加载用户协议…"
	_refresh()
	var raw: Variant = await _loader.call() if _loader.is_valid() else {}
	if not is_instance_valid(self) or not is_inside_tree():
		return
	if generation != _generation or not visible:
		return
	_is_loading = false
	var response: Dictionary = raw if raw is Dictionary else {}
	var payload: Variant = response.get("data", {})
	if response.get("ok", false) and payload is Dictionary and _set_document(payload):
		return
	gate.mark_load_failed()
	_notice_label.text = "用户协议加载失败，请检查网络后重试。"
	_refresh()


func finish_submit(is_success: bool, message: String = "") -> void:
	if is_success:
		gate.end_submit()
		hide()
		closed.emit(true)
		return
	gate.end_submit()
	_notice_label.text = message
	_refresh()


func request_close(is_user_initiated: bool = false) -> void:
	if gate.status == SigningGate.GateStatus.SUBMITTING:
		return
	is_user_closed = is_user_initiated
	_cancel_pending_work()
	hide()
	closed.emit(false)


func _connect_style() -> void:
	if _ui_style != null and not _ui_style.style_changed.is_connected(_on_style_changed):
		_ui_style.style_changed.connect(_on_style_changed)


func _disconnect_style() -> void:
	if _ui_style != null and _ui_style.style_changed.is_connected(_on_style_changed):
		_ui_style.style_changed.disconnect(_on_style_changed)


func _on_style_changed() -> void:
	_apply_ui_style()


func _apply_ui_style() -> void:
	if not is_node_ready():
		return
	var is_dark_mode := _ui_style != null and _ui_style.is_dark()
	var panel_box := _panel.get_theme_stylebox("panel").duplicate() as StyleBoxFlat
	if panel_box != null:
		panel_box.bg_color = Tokens.AGREEMENT_SURFACE_DARK if is_dark_mode else Tokens.WINDOW_BG_FLAT
		_panel.add_theme_stylebox_override("panel", panel_box)
	_title_label.add_theme_color_override(
		"font_color", Tokens.AGREEMENT_TITLE_DARK if is_dark_mode else Tokens.SETTINGS_INK
	)
	var muted := Tokens.AGREEMENT_MUTED_DARK if is_dark_mode else Tokens.SETTINGS_MUTED
	_version_label.add_theme_color_override("font_color", muted)
	_hint.add_theme_color_override("font_color", muted)
	_body.add_theme_color_override("default_color", Tokens.AGREEMENT_BODY_DARK if is_dark_mode else Tokens.SETTINGS_INK)
	_notice_label.add_theme_color_override(
		"font_color", Tokens.AGREEMENT_ERROR_DARK if is_dark_mode else Tokens.AGREEMENT_ERROR
	)


func _sync_modal_flags() -> void:
	transient = is_signature_required
	exclusive = is_signature_required


func _apply_window_geometry() -> void:
	var usable := _get_usable_screen_rect()
	var target_min := MIN_WINDOW_SIZE
	var target_size := DEFAULT_WINDOW_SIZE
	if usable.size.x > 0 and usable.size.y > 0:
		target_min = Vector2i(mini(MIN_WINDOW_SIZE.x, usable.size.x), mini(MIN_WINDOW_SIZE.y, usable.size.y))
		target_size = Vector2i(
			clampi(DEFAULT_WINDOW_SIZE.x, target_min.x, usable.size.x),
			clampi(DEFAULT_WINDOW_SIZE.y, target_min.y, usable.size.y)
		)
	min_size = target_min
	size = target_size
	if window_system.is_headless():
		return
	var anchor := usable
	var host := get_parent().get_window() if get_parent() != null else null
	if host != null and host != self and not window_system.is_minimized(host) and host.size.x > 0 and host.size.y > 0:
		anchor = Rect2i(host.position, host.size)
	if anchor.size.x > 0 and anchor.size.y > 0:
		var target_pos := anchor.position + Vector2i(Vector2(anchor.size - target_size) / 2.0)
		if usable.size.x > 0 and usable.size.y > 0:
			target_pos.x = clampi(
				target_pos.x, usable.position.x, maxi(usable.position.x, usable.end.x - target_size.x)
			)
			target_pos.y = clampi(
				target_pos.y, usable.position.y, maxi(usable.position.y, usable.end.y - target_size.y)
			)
		position = target_pos


func _get_usable_screen_rect() -> Rect2i:
	if window_system.is_headless() or DisplayServer.get_screen_count() <= 0:
		return Rect2i()
	var screen_index := clampi(current_screen, 0, DisplayServer.get_screen_count() - 1)
	return DisplayServer.screen_get_usable_rect(screen_index)


func _set_document(payload: Dictionary) -> bool:
	var document: Dictionary = Document.validate(payload)
	if document.is_empty():
		return false
	_invalidate_layout()
	gate.begin_loading()
	version = str(document.get("version", ""))
	title = str(document.get("title", ""))
	_title_label.text = title
	_version_label.text = "版本：" + version
	_notice_label.text = _notice
	Renderer.render(_body, document)
	_body.scroll_to_line(0)
	gate.mark_loaded()
	_queue_layout()
	_refresh()
	return true


func _invalidate_layout() -> void:
	_layout_epoch += 1
	_is_layout_pending = false
	gate.pause()


func _cancel_pending_work() -> void:
	_generation += 1
	_is_loading = false
	_invalidate_layout()


func _queue_layout() -> void:
	if _is_layout_pending or not is_inside_tree() or not visible:
		return
	_layout_epoch += 1
	_is_layout_pending = true
	gate.pause()
	_finish_layout_async.call_deferred(_layout_epoch)


func _finish_layout_async(epoch: int) -> void:
	# 排版中间态不得标记到达底部；旧协程也不得清除新布局的 pending 状态。
	if not is_inside_tree() or epoch != _layout_epoch or not visible:
		return
	for _pass in LAYOUT_SETTLE_FRAMES:
		await get_tree().process_frame
		if not is_instance_valid(self) or not is_inside_tree():
			return
		if epoch != _layout_epoch or not visible:
			return
	_is_layout_pending = false
	_observe_scroll()


func _observe_scroll() -> void:
	if _is_layout_pending or not visible:
		return
	var bar := _body.get_v_scroll_bar()
	gate.observe_scroll(bar.value, maxf(0.0, bar.max_value - bar.page))
	_refresh()


func _is_foreground() -> bool:
	# 原生子窗口的 has_focus 不稳定，沿用应用激活加窗口可见性的阅读契约。
	return visible and _is_application_active and not _is_layout_pending and not _is_loading


func _refresh() -> void:
	_confirm_button.visible = is_signature_required
	_confirm_button.disabled = not gate.can_confirm()
	_confirm_button.text = gate.get_confirm_text()
	_close_button.disabled = gate.status == SigningGate.GateStatus.SUBMITTING
	_close_button.text = reject_text if is_signature_required else "关闭"
	_retry_button.visible = gate.status == SigningGate.GateStatus.LOAD_FAILED
	_retry_button.disabled = _is_loading or gate.status == SigningGate.GateStatus.SUBMITTING
	_hint.visible = is_signature_required
	_hint.text = gate.get_hint_text() if is_signature_required else ""
	_notice_label.visible = not _notice_label.text.is_empty()


func _on_confirm_pressed() -> void:
	if not is_signature_required or not gate.begin_submit():
		return
	_notice_label.text = ""
	_refresh()
	submit_requested.emit(version)


func _on_close_pressed() -> void:
	request_close(true)


func _on_retry_pressed() -> void:
	reload_document_async()


func _on_window_close_requested() -> void:
	request_close(true)


func _on_window_focus_exited() -> void:
	gate.pause()


func _on_visibility_changed() -> void:
	if not visible:
		_cancel_pending_work()


func _on_body_scroll_changed(_value: float) -> void:
	_observe_scroll()


func _on_body_resized() -> void:
	_queue_layout()
