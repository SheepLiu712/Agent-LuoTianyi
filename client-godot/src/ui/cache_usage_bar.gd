extends Control
## Segmented horizontal storage bar (audio + chat images vs limit) matching mockup (.sbar).

const Tokens = preload("res://src/ui/design_tokens.gd")
const BAR_RADIUS := 5
const TRACK_COLOR_LIGHT := Color("eef3f7")
const TRACK_COLOR_DARK := Color("263541")
const IMAGE_COLOR := Tokens.RING_IMAGE

var _audio_ratio := 0.0
var _image_ratio := 0.0
var _accent := Tokens.ACCENT
var _track_style := StyleBoxFlat.new()
var _audio_style := StyleBoxFlat.new()
var _image_style := StyleBoxFlat.new()


func _init() -> void:
	custom_minimum_size = Vector2(0, 10)
	size_flags_horizontal = Control.SIZE_EXPAND_FILL
	_configure_styles()


func set_usage(audio_bytes: int, image_bytes: int, limit_bytes: int) -> void:
	var denom := float(maxi(1, limit_bytes))
	_audio_ratio = clampf(float(maxi(0, audio_bytes)) / denom, 0.0, 1.0)
	_image_ratio = clampf(float(maxi(0, image_bytes)) / denom, 0.0, 1.0 - _audio_ratio)
	queue_redraw()


func apply_palette(accent: Color, is_dark: bool) -> void:
	_accent = accent
	_track_style.bg_color = TRACK_COLOR_DARK if is_dark else TRACK_COLOR_LIGHT
	_audio_style.bg_color = _accent
	queue_redraw()


func _draw() -> void:
	draw_style_box(_track_style, Rect2(Vector2.ZERO, size))
	var audio_w := size.x * _audio_ratio
	var image_w := size.x * _image_ratio
	if audio_w >= 1.0:
		_audio_style.corner_radius_top_left = BAR_RADIUS
		_audio_style.corner_radius_bottom_left = BAR_RADIUS
		_audio_style.corner_radius_top_right = 0
		_audio_style.corner_radius_bottom_right = 0
		if image_w < 1.0:
			_audio_style.corner_radius_top_right = BAR_RADIUS
			_audio_style.corner_radius_bottom_right = BAR_RADIUS
		draw_style_box(_audio_style, Rect2(Vector2.ZERO, Vector2(audio_w, size.y)))
	if image_w >= 1.0:
		_image_style.corner_radius_top_left = 0
		_image_style.corner_radius_bottom_left = 0
		if audio_w < 1.0:
			_image_style.corner_radius_top_left = BAR_RADIUS
			_image_style.corner_radius_bottom_left = BAR_RADIUS
		_image_style.corner_radius_top_right = BAR_RADIUS
		_image_style.corner_radius_bottom_right = BAR_RADIUS
		draw_style_box(_image_style, Rect2(Vector2(audio_w, 0.0), Vector2(image_w, size.y)))


func _configure_styles() -> void:
	_track_style.set_corner_radius_all(BAR_RADIUS)
	_audio_style.bg_color = _accent
	_image_style.bg_color = IMAGE_COLOR
	_track_style.bg_color = TRACK_COLOR_LIGHT
