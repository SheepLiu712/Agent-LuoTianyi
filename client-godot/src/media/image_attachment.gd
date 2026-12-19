extends RefCounted
## Validates image payloads and returns decoded textures; `visual` is optional for GIF animation.
const ImagePresentation = preload("res://src/media/image_presentation.gd")
const ImageCodec = preload("res://src/media/image_codec.gd")
const ImageLimits = preload("res://src/media/image_limits.gd")
const MAX_BYTES := ImageLimits.MAX_UPLOAD_BYTES
const MAX_SIDE := ImageLimits.MAX_SIDE
const MAX_PIXELS := ImageLimits.MAX_PIXELS
const UPLOAD_TARGET_BYTES := ImageLimits.UPLOAD_TARGET_BYTES
const COMPRESSION_STEPS: Array[Dictionary] = [
	{"max_side": 2560, "quality": 0.8}, {"max_side": 2048, "quality": 0.6}
]
static var _data_uri_expression: RegEx = _create_data_uri_expression()


static func parse_data_uri(uri: String) -> Dictionary:
	var matched := _data_uri_expression.search(uri)
	if matched == null:
		return {"ok": false, "code": "IMAGE_FORMAT"}
	var encoded := matched.get_string(2)
	var encoded_limit := int(ceil(float(MAX_BYTES) * 4.0 / 3.0))
	if encoded.length() > encoded_limit:
		return {"ok": false, "code": "IMAGE_TOO_LARGE"}
	if encoded.length() % 4 != 0:
		return {"ok": false, "code": "INVALID_IMAGE"}
	var bytes := Marshalls.base64_to_raw(encoded)
	if bytes.is_empty() or Marshalls.raw_to_base64(bytes) != encoded:
		return {"ok": false, "code": "INVALID_IMAGE"}
	return decode_bytes(bytes, matched.get_string(1))


static func encode_image(image: Image) -> Dictionary:
	if image == null or image.is_empty():
		return {"ok": false, "code": "INVALID_IMAGE"}
	if not _dimensions_ok(image):
		return {"ok": false, "code": "IMAGE_DIMENSIONS"}
	return decode_bytes(image.save_png_to_buffer(), "image/png")


static func decode_bytes(bytes: PackedByteArray, declared_mime: String = "") -> Dictionary:
	var detected_mime := detect_mime(bytes)
	declared_mime = _normalize_declared_mime(declared_mime)
	if _mime_conflicts(declared_mime, detected_mime):
		return {"ok": false, "code": "IMAGE_FORMAT"}
	if detected_mime.is_empty():
		return {
			"ok": false, "code": "IMAGE_TOO_LARGE" if bytes.size() > MAX_BYTES else "IMAGE_FORMAT"
		}
	if bytes.size() > MAX_BYTES:
		var compressed := _compress_for_upload_or_fail(bytes, detected_mime)
		if compressed.is_empty():
			return {"ok": false, "code": "IMAGE_TOO_LARGE"}
		bytes = compressed["bytes"]
		detected_mime = str(compressed["mime"])
	if bytes.size() < 24:
		return {"ok": false, "code": "INVALID_IMAGE"}
	var header := get_header_dimensions(bytes, detected_mime)
	if not header.ok:
		return {"ok": false, "code": header.code}
	if not _header_dimensions_ok(header):
		return {"ok": false, "code": "IMAGE_DIMENSIONS"}
	if detected_mime == "image/gif":
		return _animated_result(bytes, detected_mime)
	return _raster_result(bytes, detected_mime)


static func _normalize_declared_mime(declared_mime: String) -> String:
	var normalized := declared_mime.strip_edges().to_lower()
	if normalized == "image/jpg":
		return "image/jpeg"
	return normalized


static func _mime_conflicts(declared_mime: String, detected_mime: String) -> bool:
	return (
		not declared_mime.is_empty()
		and declared_mime.begins_with("image/")
		and declared_mime != detected_mime
	)


static func _compress_for_upload_or_fail(
	bytes: PackedByteArray, detected_mime: String
) -> Dictionary:
	if detected_mime == "image/gif":
		return {}
	return _compress_for_upload(bytes, detected_mime)


static func _animated_result(bytes: PackedByteArray, mime: String) -> Dictionary:
	var visual = ImagePresentation.create_from_bytes(bytes, mime)
	if visual == null:
		return {"ok": false, "code": "INVALID_IMAGE"}
	return {
		"ok": true,
		"code": "OK",
		"bytes": bytes,
		"mime": mime,
		"texture": visual.texture,
		"visual": visual
	}


static func _raster_result(bytes: PackedByteArray, mime: String) -> Dictionary:
	var image := ImageCodec.decode_raster(bytes, mime)
	if image == null:
		return {"ok": false, "code": "INVALID_IMAGE"}
	if not _dimensions_ok(image):
		return {"ok": false, "code": "IMAGE_DIMENSIONS"}
	var visual: ImagePresentation = ImagePresentation.create_from_texture(
		ImageTexture.create_from_image(image)
	)
	return {
		"ok": true,
		"code": "OK",
		"bytes": bytes,
		"mime": mime,
		"texture": visual.texture,
		"visual": visual
	}


static func detect_mime(bytes: PackedByteArray) -> String:
	if _is_png(bytes):
		return "image/png"
	if _is_jpeg(bytes):
		return "image/jpeg"
	if _is_webp(bytes):
		return "image/webp"
	if _is_gif(bytes):
		return "image/gif"
	if _is_bmp(bytes):
		return "image/bmp"
	return ""


static func is_within_dimension_limits(image: Image) -> bool:
	return image != null and not image.is_empty() and _dimensions_ok(image)


static func get_header_dimensions(bytes: PackedByteArray, mime: String) -> Dictionary:
	match mime:
		"image/png":
			if bytes.size() < 24 or bytes.slice(0, 8).hex_encode() != ImageLimits.PNG_SIGNATURE:
				return {"ok": false, "code": "INVALID_IMAGE"}
			return {
				"ok": true,
				"code": "OK",
				"width": _big_endian(bytes, 16),
				"height": _big_endian(bytes, 20)
			}
		"image/jpeg":
			return _jpeg_dimensions(bytes)
		"image/webp":
			return _webp_dimensions(bytes)
		"image/gif":
			return (
				{
					"ok": true,
					"code": "OK",
					"width": _little_endian(bytes, 6, 2),
					"height": _little_endian(bytes, 8, 2)
				}
				if _is_gif(bytes)
				else {"ok": false, "code": "INVALID_IMAGE"}
			)
		"image/bmp":
			return (
				{"ok": true, "code": "OK"}
				if (
					bytes.size() >= 26
					and bytes.slice(0, 2).get_string_from_ascii() == ImageLimits.BMP_SIGNATURE
				)
				else {"ok": false, "code": "INVALID_IMAGE"}
			)
		_:
			return {"ok": false, "code": "IMAGE_FORMAT"}


static func _compress_for_upload(bytes: PackedByteArray, mime: String) -> Dictionary:
	var image := Image.new()
	var error := ERR_INVALID_DATA
	match mime:
		"image/png":
			error = image.load_png_from_buffer(bytes)
		"image/jpeg", "image/jpg":
			error = image.load_jpg_from_buffer(bytes)
		"image/webp":
			error = image.load_webp_from_buffer(bytes)
		"image/bmp":
			error = image.load_bmp_from_buffer(bytes)
	if error != OK or image.is_empty():
		return {}
	var keep_png := mime == "image/png"
	for stage: Dictionary in COMPRESSION_STEPS:
		var candidate := image.duplicate()
		var limit := float(stage.get("max_side", 0))
		var longest := maxf(candidate.get_width(), candidate.get_height())
		if longest > limit:
			var scale := limit / longest
			candidate.resize(
				maxi(1, int(candidate.get_width() * scale)),
				maxi(1, int(candidate.get_height() * scale)),
				Image.INTERPOLATE_LANCZOS
			)
		var encoded: PackedByteArray = (
			candidate.save_png_to_buffer()
			if keep_png
			else candidate.save_jpg_to_buffer(float(stage.get("quality", 0.8)))
		)
		if encoded.size() <= UPLOAD_TARGET_BYTES:
			return {"bytes": encoded, "mime": "image/png" if keep_png else "image/jpeg"}
	return {}


static func _dimensions_ok(image: Image) -> bool:
	return (
		image.get_width() <= MAX_SIDE
		and image.get_height() <= MAX_SIDE
		and image.get_width() * image.get_height() <= MAX_PIXELS
	)


static func _big_endian(bytes: PackedByteArray, index: int) -> int:
	return (
		(int(bytes[index]) << 24)
		| (int(bytes[index + 1]) << 16)
		| (int(bytes[index + 2]) << 8)
		| int(bytes[index + 3])
	)


static func _little_endian(bytes: PackedByteArray, index: int, count: int) -> int:
	var result := 0
	for offset in count:
		result |= int(bytes[index + offset]) << (offset * 8)
	return result


static func _jpeg_dimensions(bytes: PackedByteArray) -> Dictionary:
	if bytes.size() < 4 or not _is_jpeg(bytes):
		return {"ok": false, "code": "INVALID_IMAGE"}
	var index := 2
	while index + 3 < bytes.size():
		index = _next_jpeg_marker(bytes, index)
		if index >= bytes.size():
			break
		var marker: int = bytes[index]
		index += 1
		if marker in [0xd9, 0xda]:
			break
		if marker == 0x01 or marker in range(0xd0, 0xd8):
			continue
		var segment := _jpeg_segment(bytes, index, marker)
		if not segment.ok:
			break
		if segment.has("width"):
			return segment
		index = segment.next
	return {"ok": false, "code": "INVALID_IMAGE"}


static func _webp_dimensions(bytes: PackedByteArray) -> Dictionary:
	if bytes.size() < 16 or not _is_webp(bytes):
		return {"ok": false, "code": "INVALID_IMAGE"}
	var index := 12
	while index + 8 <= bytes.size():
		var kind := bytes.slice(index, index + 4).get_string_from_ascii()
		var length := _little_endian(bytes, index + 4, 4)
		var data := index + 8
		if data + length > bytes.size():
			break
		var dimensions := _webp_chunk_dimensions(bytes, data, length, kind)
		if not dimensions.is_empty():
			return dimensions
		index = data + length + (length & 1)
	return {"ok": false, "code": "INVALID_IMAGE"}


static func _header_dimensions_ok(header: Dictionary) -> bool:
	if not header.has("width"):
		return true
	return (
		int(header.get("width", 0)) >= 1
		and int(header.get("height", 0)) >= 1
		and int(header.get("width", 0)) <= MAX_SIDE
		and int(header.get("height", 0)) <= MAX_SIDE
		and int(header.get("width", 0)) * int(header.get("height", 0)) <= MAX_PIXELS
	)


static func _is_png(bytes: PackedByteArray) -> bool:
	return bytes.size() >= 8 and bytes.slice(0, 8).hex_encode() == ImageLimits.PNG_SIGNATURE


static func _is_jpeg(bytes: PackedByteArray) -> bool:
	return bytes.size() >= 2 and bytes[0] == 0xff and bytes[1] == 0xd8


static func _is_webp(bytes: PackedByteArray) -> bool:
	return (
		bytes.size() >= 12
		and bytes.slice(0, 4).get_string_from_ascii() == ImageLimits.RIFF_SIGNATURE
		and bytes.slice(8, 12).get_string_from_ascii() == ImageLimits.WEBP_SIGNATURE
	)


static func _is_gif(bytes: PackedByteArray) -> bool:
	if bytes.size() < 10:
		return false
	var signature := bytes.slice(0, 6).get_string_from_ascii()
	return signature == ImageLimits.GIF87_SIGNATURE or signature == ImageLimits.GIF89_SIGNATURE


static func _is_bmp(bytes: PackedByteArray) -> bool:
	return (
		bytes.size() >= 2 and bytes.slice(0, 2).get_string_from_ascii() == ImageLimits.BMP_SIGNATURE
	)


static func _decode_format(image: Image, bytes: PackedByteArray, mime: String) -> Error:
	match mime:
		"image/bmp":
			return _decode_bmp(image, bytes)
		"image/png":
			return image.load_png_from_buffer(bytes) if _is_png(bytes) else ERR_INVALID_DATA
		"image/jpeg":
			return image.load_jpg_from_buffer(bytes) if _is_jpeg(bytes) else ERR_INVALID_DATA
		"image/webp":
			return image.load_webp_from_buffer(bytes) if _is_webp(bytes) else ERR_INVALID_DATA
	return ERR_INVALID_DATA


static func _decode_bmp(image: Image, bytes: PackedByteArray) -> Error:
	if bytes.size() < 26 or bytes.slice(0, 2).get_string_from_ascii() != ImageLimits.BMP_SIGNATURE:
		return ERR_INVALID_DATA
	return image.load_bmp_from_buffer(bytes)


static func _next_jpeg_marker(bytes: PackedByteArray, index: int) -> int:
	while index < bytes.size() and bytes[index] != 0xff:
		index += 1
	while index < bytes.size() and bytes[index] == 0xff:
		index += 1
	return index


static func _jpeg_segment(bytes: PackedByteArray, index: int, marker: int) -> Dictionary:
	if index + 1 >= bytes.size():
		return {"ok": false}
	var length := (int(bytes[index]) << 8) | int(bytes[index + 1])
	if length < 2 or index + length > bytes.size():
		return {"ok": false}
	if (
		marker in [0xc0, 0xc1, 0xc2, 0xc3, 0xc5, 0xc6, 0xc7, 0xc9, 0xca, 0xcb, 0xcd, 0xce, 0xcf]
		and length >= 7
	):
		return {
			"ok": true,
			"code": "OK",
			"height": (int(bytes[index + 3]) << 8) | int(bytes[index + 4]),
			"width": (int(bytes[index + 5]) << 8) | int(bytes[index + 6])
		}
	return {"ok": true, "next": index + length}


static func _webp_chunk_dimensions(
	bytes: PackedByteArray, data: int, length: int, kind: String
) -> Dictionary:
	match kind:
		"VP8X":
			if length >= 10:
				return {
					"ok": true,
					"code": "OK",
					"width": 1 + _little_endian(bytes, data + 4, 3),
					"height": 1 + _little_endian(bytes, data + 7, 3)
				}
		"VP8 ":
			return _vp8_dimensions(bytes, data, length)
		"VP8L":
			return _vp8l_dimensions(bytes, data, length)
	return {}


static func _vp8_dimensions(bytes: PackedByteArray, data: int, length: int) -> Dictionary:
	if length < 10 or bytes[data + 3] != 0x9d or bytes[data + 4] != 0x01 or bytes[data + 5] != 0x2a:
		return {}
	return {
		"ok": true,
		"code": "OK",
		"width": _little_endian(bytes, data + 6, 2) & 0x3fff,
		"height": _little_endian(bytes, data + 8, 2) & 0x3fff
	}


static func _vp8l_dimensions(bytes: PackedByteArray, data: int, length: int) -> Dictionary:
	if length < 5 or bytes[data] != 0x2f:
		return {}
	var width := 1 + ((int(bytes[data + 1]) | (int(bytes[data + 2]) << 8)) & 0x3fff)
	var height := (
		1
		+ (
			(
				(int(bytes[data + 2]) >> 6)
				| (int(bytes[data + 3]) << 2)
				| (int(bytes[data + 4]) << 10)
			)
			& 0x3fff
		)
	)
	return {"ok": true, "code": "OK", "width": width, "height": height}


static func _create_data_uri_expression() -> RegEx:
	var expression := RegEx.new()
	expression.compile("^data:(image/(?:png|jpeg|gif|bmp|webp));base64,([A-Za-z0-9+/]+={0,2})$")
	return expression
