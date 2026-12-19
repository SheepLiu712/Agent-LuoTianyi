extends Window
## 共享图片编辑窗口：固定比例取景框、拖动缩放、实时结果预览。

signal saved(image: Image)

const ImageFraming = preload("res://src/media/image_framing.gd")
const ImageCropCanvas = preload("res://src/ui/image_crop_canvas.gd")
const BACKGROUND_MAX_SIDE := 1440
const AVATAR_TARGET := Vector2i(256, 256)
const PREVIEW_SIDE := 132.0
const PERCENT_FACTOR := 100.0

var _image: Image
var _texture: ImageTexture
var _atlas := AtlasTexture.new()
var _target_size := AVATAR_TARGET

@onready var _canvas: ImageCropCanvas = %Canvas
@onready var _preview: TextureRect = %ResultPreview
@onready var _zoom_slider: HSlider = %Zoom
@onready var _zoom_label: Label = %ZoomLabel
@onready var _save_button: Button = %Save
@onready var _title: Label = %Title
@onready var _description: Label = %Description


func _ready() -> void:
	close_requested.connect(_close)
	%Cancel.pressed.connect(_close)
	%ResetFraming.pressed.connect(_on_reset_framing)
	_save_button.pressed.connect(_on_save_pressed)
	_zoom_slider.min_value = ImageFraming.MIN_ZOOM
	_zoom_slider.max_value = ImageFraming.MAX_ZOOM
	_zoom_slider.step = 0.1
	_zoom_slider.value_changed.connect(_on_zoom_changed)
	_canvas.changed.connect(_refresh_preview)
	visibility_changed.connect(_on_visibility_changed)
	_preview.texture = _atlas
	_save_button.disabled = true


func _exit_tree() -> void:
	_release_image()


## options: title / description / aspect / target(Vector2i) / save_text。
func present(image: Image, options: Dictionary = {}) -> bool:
	if not is_node_ready() or image == null or image.is_empty():
		return false
	var title_text := str(options.get("title", "编辑图片"))
	var aspect := ImageFraming.normalize_aspect(float(options.get("aspect", 1.0)))
	var target_value: Variant = options.get("target")
	_target_size = (
		target_value if target_value is Vector2i
		else ImageFraming.output_size(aspect, BACKGROUND_MAX_SIDE)
	)
	_image = image
	_texture = ImageTexture.create_from_image(image)
	_atlas.atlas = _texture
	title = title_text
	_title.text = title_text
	_description.text = str(options.get("description", "拖动图片，用滚轮或滑杆缩放。"))
	%Save.text = str(options.get("save_text", "保存"))
	_canvas.set_image(image, aspect)
	_zoom_slider.set_value_no_signal(ImageFraming.MIN_ZOOM)
	_zoom_label.text = "100%"
	_save_button.disabled = false
	_refresh_preview()
	_show_centered()
	return true


func _show_centered() -> void:
	var host := get_parent() as Window
	if host == null:
		popup_centered()
		return
	show()
	position = host.position + (host.size - size) / 2
	grab_focus()


func _on_zoom_changed(value: float) -> void:
	_canvas.set_zoom(value)
	_zoom_label.text = "%d%%" % roundi(value * PERCENT_FACTOR)


func _on_reset_framing() -> void:
	_canvas.reset_framing()
	_zoom_slider.set_value_no_signal(ImageFraming.MIN_ZOOM)
	_zoom_label.text = "100%"


func _refresh_preview() -> void:
	if _image == null or _image.is_empty() or _texture == null:
		return
	var rect := _canvas.get_crop_rect()
	if rect.size.x <= 0.0 or rect.size.y <= 0.0:
		return
	_atlas.region = Rect2(
		floorf(rect.position.x), floorf(rect.position.y),
		maxf(1.0, floorf(rect.size.x)), maxf(1.0, floorf(rect.size.y))
	)
	_preview.custom_minimum_size = Vector2(PREVIEW_SIDE, PREVIEW_SIDE)
	if _canvas.get_zoom() != _zoom_slider.value:
		_zoom_slider.set_value_no_signal(_canvas.get_zoom())
	_zoom_label.text = "%d%%" % roundi(_canvas.get_zoom() * PERCENT_FACTOR)


func _on_save_pressed() -> void:
	var cropped := _canvas.get_crop_image(_target_size)
	if cropped == null or cropped.is_empty():
		return
	_close()
	saved.emit(cropped)


func _on_visibility_changed() -> void:
	if not visible:
		_release_image()


func _close() -> void:
	hide()
	_release_image()


func _release_image() -> void:
	_image = null
	_texture = null
	_atlas.atlas = null
	_atlas.region = Rect2()
	if is_instance_valid(_canvas):
		_canvas.set_image(null, 1.0)
	if is_instance_valid(_save_button):
		_save_button.disabled = true
