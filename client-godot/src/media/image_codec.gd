extends RefCounted
## Format dispatch for supported raster images. GIF decoding stays with GifParser.

static func decode_raster(bytes: PackedByteArray, mime: String) -> Image:
	var image := Image.new()
	var error := ERR_INVALID_DATA
	match mime:
		"image/png": error = image.load_png_from_buffer(bytes)
		"image/jpeg", "image/jpg": error = image.load_jpg_from_buffer(bytes)
		"image/webp": error = image.load_webp_from_buffer(bytes)
		"image/bmp": error = image.load_bmp_from_buffer(bytes)
	if error != OK or image.is_empty():
		return null
	return image
