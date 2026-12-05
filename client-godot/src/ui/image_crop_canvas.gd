extends Control
## 固定比例取景框：绘制遮罩、图片与三分线，并处理拖动、滚轮缩放和键盘微调。

signal changed

const ImageFraming = preload("res://src/media/image_framing.gd")
const ZOOM_STEP := 0.1
const FRAME_PADDING := 12.0
const DIM_COLOR := Color(0.03, 0.08, 0.12, 0.62)
const FRAME_COLOR := Color(1, 1, 1, 0.95)
const GRID_COLOR := Color(1, 1, 1, 0.34)
const NUDGE_PIXELS := 1.0
const FAST_NUDGE_PIXELS := 8.0

var _image: Image
var _texture: ImageTexture
var _aspect := 1.0
var _zoom := ImageFraming.MIN_ZOOM
var _center := Vector2.ZERO
var _dragging := false


func _ready() -> void:
	clip_contents = true
	mouse_filter = MOUSE_FILTER_STOP
	mouse_default_cursor_shape = CURSOR_MOVE
	focus_mode = FOCUS_ALL
	resized.connect(func() -> void:
		queue_redraw()
		changed.emit())


func set_image(image: Image, aspect: float) -> void:
	_image = image
	_aspect = ImageFraming.normalize_aspect(aspect)
	_texture = ImageTexture.create_from_image(image) if image != null and not image.is_empty() else null
	reset_framing()


func get_aspect() -> float:
	return _aspect


func get_zoom() -> float:
	return _zoom


func set_zoom(value: float) -> void:
	if _image == null or _image.is_empty():
		return
	var next := clampf(value, ImageFraming.MIN_ZOOM, ImageFraming.MAX_ZOOM)
	if is_equal_approx(next, _zoom):
		return
	_zoom = next
	_center = ImageFraming.clamp_center(_image, _center, _aspect, _zoom)
	queue_redraw()
	changed.emit()


func reset_framing() -> void:
	_zoom = ImageFraming.MIN_ZOOM
	_center = ImageFraming.initial_center(_image)
	_center = ImageFraming.clamp_center(_image, _center, _aspect, _zoom)
	queue_redraw()
	changed.emit()


func get_crop_rect() -> Rect2:
	return ImageFraming.crop_rect(_image, _center, _aspect, _zoom)


func get_crop_image(target_size: Vector2i) -> Image:
	return ImageFraming.crop(_image, _center, _aspect, _zoom, target_size)


func _draw() -> void:
	draw_rect(Rect2(Vector2.ZERO, size), Color("111c24"))
	if _image == null or _image.is_empty() or _texture == null:
		return
	var frame := _frame_rect()
	var crop := get_crop_rect()
	if crop.size.x <= 0.0 or crop.size.y <= 0.0:
		return
	var scale := frame.size / crop.size
	var image_rect := Rect2(frame.position - crop.position * scale, Vector2(_image.get_size()) * scale)
	draw_texture_rect(_texture, image_rect, false)
	draw_rect(Rect2(0, 0, size.x, frame.position.y), DIM_COLOR)
	draw_rect(Rect2(0, frame.end.y, size.x, maxf(0.0, size.y - frame.end.y)), DIM_COLOR)
	draw_rect(Rect2(0, frame.position.y, frame.position.x, frame.size.y), DIM_COLOR)
	draw_rect(
		Rect2(frame.end.x, frame.position.y, maxf(0.0, size.x - frame.end.x), frame.size.y), DIM_COLOR
	)
	draw_rect(frame, FRAME_COLOR, false, 2.0)
	for index in [1, 2]:
		var x := frame.position.x + frame.size.x * float(index) / 3.0
		var y := frame.position.y + frame.size.y * float(index) / 3.0
		draw_line(Vector2(x, frame.position.y), Vector2(x, frame.end.y), GRID_COLOR, 1.0)
		draw_line(Vector2(frame.position.x, y), Vector2(frame.end.x, y), GRID_COLOR, 1.0)


func _gui_input(event: InputEvent) -> void:
	if _image == null or _image.is_empty():
		return
	if event is InputEventMouseButton:
		_handle_mouse_button(event)
	elif event is InputEventMouseMotion and _dragging:
		_handle_drag(event)
	elif event is InputEventKey and event.pressed:
		_handle_nudge(event)


func _handle_mouse_button(event: InputEventMouseButton) -> void:
	if event.button_index == MOUSE_BUTTON_LEFT:
		_dragging = event.pressed
		if event.pressed:
			grab_focus()
	elif event.pressed and event.button_index == MOUSE_BUTTON_WHEEL_UP:
		_zoom_at(event.position, _zoom + ZOOM_STEP)
	elif event.pressed and event.button_index == MOUSE_BUTTON_WHEEL_DOWN:
		_zoom_at(event.position, _zoom - ZOOM_STEP)


func _handle_drag(event: InputEventMouseMotion) -> void:
	var frame := _frame_rect()
	var crop := get_crop_rect()
	if frame.size.x > 0.0 and frame.size.y > 0.0:
		_center -= event.relative * (crop.size / frame.size)
		_center = ImageFraming.clamp_center(_image, _center, _aspect, _zoom)
		queue_redraw()
		changed.emit()


func _handle_nudge(event: InputEventKey) -> void:
	var step := FAST_NUDGE_PIXELS if event.shift_pressed else NUDGE_PIXELS
	var delta := Vector2.ZERO
	match event.keycode:
		KEY_LEFT:
			delta.x = -step
		KEY_RIGHT:
			delta.x = step
		KEY_UP:
			delta.y = -step
		KEY_DOWN:
			delta.y = step
		_:
			return
	_center += delta
	_center = ImageFraming.clamp_center(_image, _center, _aspect, _zoom)
	queue_redraw()
	changed.emit()
	accept_event()


func _zoom_at(mouse_position: Vector2, value: float) -> void:
	var next := clampf(value, ImageFraming.MIN_ZOOM, ImageFraming.MAX_ZOOM)
	if is_equal_approx(next, _zoom):
		return
	var frame := _frame_rect()
	var crop := get_crop_rect()
	var image_point := crop.position
	if frame.size.x > 0.0 and frame.size.y > 0.0:
		image_point += (mouse_position - frame.position) * (crop.size / frame.size)
	var old_zoom := _zoom
	_zoom = next
	var next_crop_size := ImageFraming.crop_size(_image, _aspect, _zoom)
	var next_scale := frame.size / next_crop_size if frame.size.x > 0.0 else Vector2.ONE
	var next_top_left := image_point - (mouse_position - frame.position) / next_scale
	_center = ImageFraming.clamp_center(
		_image, next_top_left + next_crop_size * 0.5, _aspect, _zoom
	)
	if is_equal_approx(old_zoom, _zoom):
		return
	queue_redraw()
	changed.emit()


func _frame_rect() -> Rect2:
	var available := Vector2(
		maxf(1.0, size.x - FRAME_PADDING * 2.0),
		maxf(1.0, size.y - FRAME_PADDING * 2.0)
	)
	var frame_size := Vector2.ZERO
	if available.x / available.y > _aspect:
		frame_size.y = available.y
		frame_size.x = frame_size.y * _aspect
	else:
		frame_size.x = available.x
		frame_size.y = frame_size.x / _aspect
	return Rect2((size - frame_size) * 0.5, frame_size)
