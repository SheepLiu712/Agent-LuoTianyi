extends Control
## Segmented horizontal storage bar (audio + chat images vs limit) matching mockup (.sbar).

var _audio_ratio := 0.0
var _image_ratio := 0.0
var _accent := Color("66ccff")
var _image_color := Color("f2a96b")
var _track_color := Color("eef3f7")


func _init() -> void:
	custom_minimum_size = Vector2(0, 10)
	size_flags_horizontal = Control.SIZE_EXPAND_FILL


func set_usage(audio_bytes: int, image_bytes: int, limit_bytes: int) -> void:
	var denom := float(maxi(1, limit_bytes))
	_audio_ratio = clampf(float(maxi(0, audio_bytes)) / denom, 0.0, 1.0)
	_image_ratio = clampf(float(maxi(0, image_bytes)) / denom, 0.0, 1.0 - _audio_ratio)
	queue_redraw()


func apply_palette(accent: Color, dark: bool) -> void:
	_accent = accent
	_track_color = Color("263541") if dark else Color("eef3f7")
	queue_redraw()


func _draw() -> void:
	var track := StyleBoxFlat.new()
	track.bg_color = _track_color
	track.set_corner_radius_all(5)
	draw_style_box(track, Rect2(Vector2.ZERO, size))
	var audio_w := size.x * _audio_ratio
	var image_w := size.x * _image_ratio
	if audio_w >= 1.0:
		var a_box := StyleBoxFlat.new()
		a_box.bg_color = _accent
		a_box.corner_radius_top_left = 5
		a_box.corner_radius_bottom_left = 5
		if image_w < 1.0:
			a_box.corner_radius_top_right = 5
			a_box.corner_radius_bottom_right = 5
		draw_style_box(a_box, Rect2(Vector2.ZERO, Vector2(audio_w, size.y)))
	if image_w >= 1.0:
		var i_box := StyleBoxFlat.new()
		i_box.bg_color = _image_color
		if audio_w < 1.0:
			i_box.corner_radius_top_left = 5
			i_box.corner_radius_bottom_left = 5
		i_box.corner_radius_top_right = 5
		i_box.corner_radius_bottom_right = 5
		draw_style_box(i_box, Rect2(Vector2(audio_w, 0.0), Vector2(image_w, size.y)))
