extends Window
## 图片灯箱：封装载荷展示、动画、缩放、平移和发送确认。

const WindowSystem = preload("res://src/platform/window_system.gd")
const WindowGeometryStore = preload("res://src/storage/window_geometry_store.gd")
const WindowHostAdapter = preload("res://src/ui/window_host_adapter.gd")
const ErrorDialog = preload("res://src/ui/error_dialog.gd")
const UiMotion = preload("res://src/ui/ui_motion.gd")
const ImagePresentation = preload("res://src/media/image_presentation.gd")
const FIT_PADDING := Vector2(20, 20)
const DEFAULT_FRAME_SECONDS := 0.1
const MIN_FRAME_SECONDS := 0.01
const MIN_ZOOM := 0.05
const MAX_ZOOM := 8.0
const ZOOM_IN_STEP := 1.25
const ZOOM_OUT_STEP := 1.0 / ZOOM_IN_STEP
const WHEEL_ZOOM_STEP := 1.15
const CANCEL_ACTION := &"ui_cancel"

@export var window_system: WindowSystem = WindowSystem.new()

var _source: WeakRef
var _previous_focus: WeakRef
var _provider: Callable
var _confirm: Callable
var _is_active := false
var _is_fitting := true
var _zoom := 1.0
var _has_error_announced := false
var _is_panning := false
var _visual: ImagePresentation
var _frames: Array[Texture2D] = []
var _frame_durations: PackedFloat32Array = []
var _frame_index := 0
var _frame_remaining := 0.0

@onready var _picture: TextureRect = %Picture
@onready var _backdrop: ColorRect = %Backdrop
@onready var _scroll: ScrollContainer = %ImageScroll
@onready var _retry_button: Button = %RetryImage
@onready var _confirm_button: Button = %ConfirmImage
@onready var _close_button: Button = %CloseImage
@onready var _fit_button: Button = %FitImage
@onready var _original_button: Button = %OriginalSize
@onready var _zoom_in_button: Button = %ZoomIn
@onready var _zoom_out_button: Button = %ZoomOut
@onready var _zoom_label: Label = %ZoomLabel
@onready var _chrome: WindowHostAdapter = %Chrome


func _ready() -> void:
	close_requested.connect(_on_close_requested)
	focus_exited.connect(_on_window_focus_exited)
	_close_button.pressed.connect(_on_close_image_pressed)
	_retry_button.pressed.connect(_on_retry_image_pressed)
	_fit_button.pressed.connect(_on_fit_image_pressed)
	_original_button.pressed.connect(_on_original_size_pressed)
	_zoom_out_button.pressed.connect(_on_zoom_out_pressed)
	_zoom_in_button.pressed.connect(_on_zoom_in_pressed)
	_confirm_button.pressed.connect(_on_confirm_image_pressed)
	_scroll.resized.connect(_on_image_scroll_resized)
	_scroll.gui_input.connect(_on_image_gui_input)
	_picture.gui_input.connect(_on_image_gui_input)
	UiMotion.bind_interactive_cursors(self)


func _process(delta: float) -> void:
	if not _is_active:
		return
	var source := _source.get_ref() as Window if _source != null else null
	if not is_instance_valid(source):
		close_image()
		return
	_tick_animation(delta)


func _input(event: InputEvent) -> void:
	if not visible:
		return
	if event is InputEventMouseButton and event.button_index == MOUSE_BUTTON_LEFT and not event.pressed:
		_reset_pan()
	if event.is_action_pressed(CANCEL_ACTION):
		get_viewport().set_input_as_handled()
		request_close()
		return
	if event is InputEventKey and event.pressed and not event.echo:
		_handle_zoom_key(event)


func _exit_tree() -> void:
	_is_active = false
	_stop_animation()
	_visual = null
	_provider = Callable()
	_confirm = Callable()
	_reset_pan()
	_picture.texture = null


func configure_chrome(store: WindowGeometryStore, key: String) -> void:
	_chrome.configure(store, key)


func has_pending_confirmation() -> bool:
	return _is_active and _confirm.is_valid()


## 统一关闭请求入口，让窗口宿主先保存布局，再执行关闭清理。
func request_close() -> void:
	close_requested.emit()


## provider 返回 ImagePresentation（保留 GIF 帧）或静态 Texture2D；confirm 接收当前帧。
func present(source: Window, provider: Callable, confirm: Callable = Callable()) -> void:
	_source = weakref(source)
	var focus := source.gui_get_focus_owner()
	_previous_focus = weakref(focus) if focus != null else null
	_provider = provider
	_confirm = confirm
	_is_active = true
	_is_fitting = true
	_zoom = 1.0
	_has_error_announced = false
	_reset_pan()
	_confirm_button.visible = confirm.is_valid()
	_close_button.text = "取消" if confirm.is_valid() else "关闭"
	_load_image()
	_chrome.open_window()
	_focus_action.call_deferred()
	_resize_image.call_deferred()


func close_image() -> void:
	_is_active = false
	_reset_pan()
	hide()
	_picture.texture = null
	_stop_animation()
	_visual = null
	_provider = Callable()
	_confirm = Callable()
	var source := _source.get_ref() as Window if _source != null else null
	var control := _previous_focus.get_ref() as Control if _previous_focus != null else null
	_source = null
	_previous_focus = null
	if is_instance_valid(source) and not window_system.is_minimized(source):
		window_system.focus(source)
		if is_instance_valid(control) and control.is_visible_in_tree():
			control.grab_focus()


# 打开后键盘焦点必须落在可用动作上：失败时是重试，正常时是适应窗口。
func _focus_action() -> void:
	if not _is_active:
		return
	if _retry_button.visible:
		_retry_button.grab_focus()
	else:
		_fit_button.grab_focus()


func _load_image() -> void:
	_stop_animation()
	var value: Variant = _provider.call() if _provider.is_valid() else null
	_visual = null
	if value is ImagePresentation:
		_visual = value as ImagePresentation
	elif value is Texture2D:
		_visual = ImagePresentation.create_from_texture(value as Texture2D)
	var texture: Texture2D = _visual.texture if _visual != null else null
	_picture.texture = texture
	_picture.visible = texture != null
	_backdrop.visible = texture != null
	_retry_button.visible = texture == null
	var buttons: Array[BaseButton] = [
		_zoom_in_button, _zoom_out_button, _fit_button, _original_button, _confirm_button,
	]
	for button in buttons:
		button.disabled = texture == null
	if texture == null:
		_zoom_label.text = ""
		if not _has_error_announced:
			_has_error_announced = true
			ErrorDialog.present(self, "图片暂时无法读取，请重试。")
	else:
		_resize_image()
		_start_animation()
	# 重试成功后按钮会消失，焦点不能跟着消失。
	if not _retry_button.visible and _retry_button.has_focus():
		_fit_button.grab_focus()


func _resize_image() -> void:
	var texture := _picture.texture
	if texture == null:
		return
	var original := texture.get_size()
	if _is_fitting:
		var available := (_scroll.size - FIT_PADDING).max(Vector2.ONE)
		_zoom = minf(available.x / original.x, available.y / original.y)
	_picture.custom_minimum_size = original * _zoom
	_zoom_label.text = "%s%%" % roundi(_zoom * 100)


func _start_animation() -> void:
	_frames = _visual.frames if _visual != null else []
	_frame_durations = _visual.frame_durations if _visual != null else PackedFloat32Array()
	_frame_index = 0
	_frame_remaining = _duration_at(0)
	if _frames.size() > 1:
		_picture.texture = _frames[0]


func _stop_animation() -> void:
	_frames = []
	_frame_durations = PackedFloat32Array()
	_frame_index = 0
	_frame_remaining = 0.0


func _tick_animation(delta: float) -> void:
	if _frames.size() < 2 or not visible:
		return
	_frame_remaining -= delta
	if _frame_remaining > 0.0:
		return
	_frame_index = (_frame_index + 1) % _frames.size()
	_picture.texture = _frames[_frame_index]
	_frame_remaining = _duration_at(_frame_index)
	_resize_image()


func _duration_at(index: int) -> float:
	if index < 0 or index >= _frame_durations.size():
		return DEFAULT_FRAME_SECONDS
	return maxf(MIN_FRAME_SECONDS, _frame_durations[index])


func _zoom_by(factor: float) -> void:
	_is_fitting = false
	_zoom = clampf(_zoom * factor, MIN_ZOOM, MAX_ZOOM)
	_resize_image()


func _reset_pan() -> void:
	_is_panning = false
	_picture.mouse_default_cursor_shape = Control.CURSOR_ARROW


func _handle_zoom_key(event: InputEventKey) -> void:
	if _picture.texture == null:
		return
	match event.keycode:
		KEY_EQUAL, KEY_KP_ADD, KEY_PLUS:
			_zoom_by(ZOOM_IN_STEP)
		KEY_MINUS, KEY_KP_SUBTRACT:
			_zoom_by(ZOOM_OUT_STEP)
		KEY_0, KEY_KP_0:
			_on_fit_image_pressed()
		_:
			return
	get_viewport().set_input_as_handled()


func _handle_scroll_button(event: InputEventMouseButton) -> void:
	if event.button_index == MOUSE_BUTTON_LEFT:
		_is_panning = event.pressed
		_picture.mouse_default_cursor_shape = Control.CURSOR_MOVE if _is_panning else Control.CURSOR_ARROW
		return
	if not event.pressed:
		return
	if event.button_index == MOUSE_BUTTON_WHEEL_UP:
		_zoom_by(WHEEL_ZOOM_STEP)
		_scroll.accept_event()
	elif event.button_index == MOUSE_BUTTON_WHEEL_DOWN:
		_zoom_by(1.0 / WHEEL_ZOOM_STEP)
		_scroll.accept_event()


func _on_close_requested() -> void:
	close_image()


func _on_window_focus_exited() -> void:
	_reset_pan()


func _on_close_image_pressed() -> void:
	request_close()


func _on_retry_image_pressed() -> void:
	_load_image()


func _on_fit_image_pressed() -> void:
	_is_fitting = true
	_resize_image()


func _on_original_size_pressed() -> void:
	_is_fitting = false
	_zoom = 1.0
	_resize_image()


func _on_zoom_out_pressed() -> void:
	_zoom_by(ZOOM_OUT_STEP)


func _on_zoom_in_pressed() -> void:
	_zoom_by(ZOOM_IN_STEP)


func _on_confirm_image_pressed() -> void:
	if _confirm.is_valid() and _confirm.call(_picture.texture):
		close_image()
	else:
		ErrorDialog.present(self, "图片暂时无法发送，请检查当前连接后重试。图片已保留。")


func _on_image_scroll_resized() -> void:
	if _is_fitting:
		_resize_image()


func _on_image_gui_input(event: InputEvent) -> void:
	if _picture.texture == null:
		return
	if event is InputEventMouseButton:
		_handle_scroll_button(event)
	elif event is InputEventMouseMotion and _is_panning:
		_scroll.scroll_horizontal -= roundi(event.relative.x)
		_scroll.scroll_vertical -= roundi(event.relative.y)
		_scroll.accept_event()
