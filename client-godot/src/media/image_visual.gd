extends RefCounted
## A single image presentation: one static texture plus optional GIF frames.

const Parser = preload("res://addons/gif_parser/gif_parser.gd")

var texture: Texture2D
var frames: Array[Texture2D] = []
var frame_durations: PackedFloat32Array = []
var animated := false
var mime := ""
var raw_bytes := PackedByteArray()


static func from_texture(value: Texture2D) -> RefCounted:
	var visual = load("res://src/media/image_visual.gd").new()
	visual.texture = value
	if value != null:
		visual.frames.append(value)
		visual.frame_durations = PackedFloat32Array([0.1])
	return visual


static func from_bytes(bytes: PackedByteArray, detected_mime: String) -> RefCounted:
	var visual = load("res://src/media/image_visual.gd").new()
	visual.raw_bytes = bytes
	visual.mime = detected_mime
	if detected_mime == "image/gif":
		var decoded: Dictionary = Parser.decode(bytes)
		if not decoded.get("ok", false):
			return null
		for image in decoded.frames:
			visual.frames.append(ImageTexture.create_from_image(image))
		visual.frame_durations = decoded.durations
		visual.texture = visual.frames[0]
		visual.animated = visual.frames.size() > 1
		return visual
	var image := Image.new()
	var error := ERR_INVALID_DATA
	match detected_mime:
		"image/png": error = image.load_png_from_buffer(bytes)
		"image/jpeg", "image/jpg": error = image.load_jpg_from_buffer(bytes)
		"image/webp": error = image.load_webp_from_buffer(bytes)
		"image/bmp": error = image.load_bmp_from_buffer(bytes)
	if error != OK or image.is_empty():
		return null
	visual.texture = ImageTexture.create_from_image(image)
	visual.frames = [visual.texture]
	visual.frame_durations = PackedFloat32Array([0.1])
	return visual
