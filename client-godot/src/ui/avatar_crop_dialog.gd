extends Window
const WindowSystem = preload("res://src/platform/window_system.gd")
signal saved(image: Image)
signal cancelled
const AvatarImage = preload("res://src/media/avatar_image.gd")
var _image: Image
var _offset := Vector2.ZERO
var _zoom := 1.0
var _dragging := false


func _ready() -> void:
	close_requested.connect(_cancel)
	%Cancel.pressed.connect(_cancel)
	%Save.pressed.connect(_save)
	%Zoom.value_changed.connect(_set_zoom)
	%Preview.gui_input.connect(_on_preview_input)


func present(image: Image) -> void:
	_image = image
	_offset = Vector2.ZERO
	_zoom = 1.0
	%Zoom.value = 1.0
	%Preview.texture = ImageTexture.create_from_image(image)
	_refresh_crop()
	if WindowSystem.is_headless():
		show()
	else:
		popup_centered()


func _set_zoom(value: float) -> void:
	_zoom = clampf(value, 1.0, 4.0)
	_refresh_crop()


func _on_preview_input(event: InputEvent) -> void:
	if event is InputEventMouseButton:
		if event.button_index == MOUSE_BUTTON_LEFT:
			_dragging = event.pressed
		elif event.pressed and event.button_index == MOUSE_BUTTON_WHEEL_UP:
			%Zoom.value = minf(4.0, _zoom + 0.1)
		elif event.pressed and event.button_index == MOUSE_BUTTON_WHEEL_DOWN:
			%Zoom.value = maxf(1.0, _zoom - 0.1)
	elif event is InputEventMouseMotion and _dragging:
		_offset += event.relative * (1.0 / _zoom)
		_refresh_crop()


func _refresh_crop() -> void:
	if _image == null:
		return
	%CropPreview.texture = ImageTexture.create_from_image(AvatarImage.crop(_image, _offset, _zoom))
	%ZoomLabel.text = "%d%%" % roundi(_zoom * 100.0)


func _save() -> void:
	if _image == null:
		return
	saved.emit(AvatarImage.crop(_image, _offset, _zoom))
	hide()


func _cancel() -> void:
	cancelled.emit()
	hide()
