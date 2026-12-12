extends RefCounted
class_name ImagePresentation
## A single image presentation: one static texture plus optional GIF frames.

const Parser = preload("res://addons/gif_parser/gif_parser.gd")
const ImageCodec = preload("res://src/media/image_codec.gd")
const ImageLimits = preload("res://src/media/image_limits.gd")

var texture: Texture2D
var frames: Array[Texture2D] = []
var frame_durations: PackedFloat32Array = []
var is_animated: bool:
	get:
		return frames.size() > 1


static func create_from_texture(value: Texture2D) -> ImagePresentation:
	var visual := ImagePresentation.new()
	visual.texture = value
	if value != null:
		visual.frames.append(value)
		visual.frame_durations = PackedFloat32Array([0.1])
	return visual


static func create_from_bytes(bytes: PackedByteArray, detected_mime: String) -> ImagePresentation:
	var visual := ImagePresentation.new()
	if detected_mime == "image/gif":
		var decoded: Dictionary = Parser.decode(bytes, ImageLimits.MAX_GIF_FRAMES)
		if not decoded.get("ok", false):
			return null
		var decoded_frames: Array = decoded.get("frames", [])
		if decoded_frames.is_empty():
			return null
		for image: Image in decoded_frames:
			visual.frames.append(ImageTexture.create_from_image(image))
		visual.frame_durations = PackedFloat32Array(decoded.get("durations", []))
		visual.texture = visual.frames[0]
		return visual
	var image := ImageCodec.decode_raster(bytes, detected_mime)
	if image == null:
		return null
	visual.texture = ImageTexture.create_from_image(image)
	visual.frames.append(visual.texture)
	visual.frame_durations = PackedFloat32Array([0.1])
	return visual
