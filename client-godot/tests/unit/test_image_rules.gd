extends "res://tests/support/test_harness.gd"

const Limits = preload("res://src/media/image_limits.gd")
const Attachment = preload("res://src/media/image_attachment.gd")


func _run_all() -> void:
	_eq(Limits.MAX_UPLOAD_BYTES, 6287360, "upload budget reserves framing headroom")
	_eq(Limits.UPLOAD_TARGET_BYTES, 5767168, "compression upload target")
	_eq(Limits.MAX_PIXELS, 16000000, "maximum decoded pixels")
	var png: PackedByteArray = "89504e470d0a1a0a0000000d4948445200000140000000f0".hex_decode()
	_eq(Attachment.detect_mime(png), "image/png", "PNG signature")
	var header: Dictionary = Attachment.get_header_dimensions(png, "image/png")
	_eq(header.get("ok", false), true, "PNG header accepted")
	_eq(header.get("width", 0), 320, "PNG big endian width")
	_eq(header.get("height", 0), 240, "PNG big endian height")
	_eq(Attachment.get_header_dimensions(png.slice(0, 23), "image/png").get("code", ""),
		"INVALID_IMAGE", "short PNG header rejected")
	_eq(Attachment.decode_bytes(png, "image/jpeg").get("code", ""),
		"IMAGE_FORMAT", "declared MIME cannot conflict with signature")
	var signatures: Array[Dictionary] = [
		{"hex": "ffd8ff00", "mime": "image/jpeg"},
		{"hex": "524946460000000057454250", "mime": "image/webp"},
		{"hex": "47494638396101000100", "mime": "image/gif"},
		{"hex": "424d0000", "mime": "image/bmp"},
	]
	for signature: Dictionary in signatures:
		_eq(Attachment.detect_mime(str(signature.get("hex", "")).hex_decode()),
			signature.get("mime", ""), "recognizes supported format signature")
	_eq(Attachment.detect_mime("unknown".to_utf8_buffer()), "", "unknown signature rejected")
	for uri: String in ["data:image/png;base64,@@@", "data:text/plain;base64,AAAA", "garbage"]:
		_eq(Attachment.parse_data_uri(uri).get("code", ""), "IMAGE_FORMAT", "invalid data URI format")
	_eq(Attachment.parse_data_uri("data:image/png;base64,AAA").get("code", ""),
		"INVALID_IMAGE", "base64 must have complete quartets")
	var oversized: PackedByteArray = PackedByteArray()
	oversized.resize(6287361)
	_eq(Attachment.decode_bytes(oversized).get("code", ""), "IMAGE_TOO_LARGE", "upload size limit enforced")
