extends RefCounted
## 历史图片的统一解码口径：PNG / JPEG / WebP / BMP，GIF 只取首帧；
## 统一限制字节数、边长与总像素。
## 在线下载、Python 媒体导入与本地缓存读取共用，避免三处规则漂移。
##
## `GifParser` 是外部 addon 的加载期硬依赖：导出若剔除 `addons/`，
## 本脚本会整体加载失败，因此这里保持顶部 preload，不能改成函数内 load。

const Attachment = preload("res://src/media/image_attachment.gd")
const ImageLimits = preload("res://src/media/image_limits.gd")
const GifParser = preload("res://addons/gif_parser/gif_parser.gd")
const MAX_BYTES := ImageLimits.MAX_HISTORY_BYTES
const MAX_SIDE := ImageLimits.MAX_SIDE
const MAX_PIXELS := ImageLimits.MAX_PIXELS
## 24 字节覆盖 PNG / JPEG / WebP / BMP 的最小头部探测。
const MIN_HEADER_BYTES := 24
## GIF 逻辑屏幕描述符：6 字节签名 + 4 字节宽高。
const GIF_SCREEN_OFFSET := 6
const GIF_HEIGHT_OFFSET := 8
const GIF_SCREEN_BYTES := 10


static func decode(bytes: PackedByteArray) -> Image:
	if bytes.size() < MIN_HEADER_BYTES or bytes.size() > MAX_BYTES:
		return null
	if bytes.slice(0, 6).get_string_from_ascii() in [ImageLimits.GIF87_SIGNATURE, ImageLimits.GIF89_SIGNATURE]:
		if not _gif_screen_ok(bytes):
			return null
		var decoded: Dictionary = GifParser.decode(bytes, 1)
		if not bool(decoded.get("ok", false)):
			return null
		var frames: Variant = decoded.get("frames", [])
		if not frames is Array or frames.is_empty() or not frames[0] is Image:
			return null
		var first: Image = frames[0]
		return first if _within_limits(first) else null
	var image := Image.new()
	if _decode_format(bytes, image) != OK:
		return null
	return image if _within_limits(image) else null


static func _decode_format(bytes: PackedByteArray, image: Image) -> Error:
	if bytes.slice(0, 8).hex_encode() == ImageLimits.PNG_SIGNATURE:
		return (
			image.load_png_from_buffer(bytes)
			if _header_ok(bytes, "image/png")
			else ERR_INVALID_DATA
		)
	if bytes[0] == 255 and bytes[1] == 216:
		return (
			image.load_jpg_from_buffer(bytes)
			if _header_ok(bytes, "image/jpeg")
			else ERR_INVALID_DATA
		)
	if (
		bytes.slice(0, 4).get_string_from_ascii() == ImageLimits.RIFF_SIGNATURE
		and bytes.slice(8, 12).get_string_from_ascii() == ImageLimits.WEBP_SIGNATURE
	):
		return (
			image.load_webp_from_buffer(bytes)
			if _header_ok(bytes, "image/webp")
			else ERR_INVALID_DATA
		)
	if bytes.size() >= 2 and bytes.slice(0, 2).get_string_from_ascii() == ImageLimits.BMP_SIGNATURE:
		return image.load_bmp_from_buffer(bytes)
	return ERR_INVALID_DATA


## GIF 先按逻辑屏幕宽高做上限判断，避免整帧解码后才拒绝解压炸弹。
static func _gif_screen_ok(bytes: PackedByteArray) -> bool:
	if bytes.size() < GIF_SCREEN_BYTES:
		return false
	var width := int(bytes.decode_u16(GIF_SCREEN_OFFSET))
	var height := int(bytes.decode_u16(GIF_HEIGHT_OFFSET))
	return _dimensions_ok(width, height)


static func _header_ok(bytes: PackedByteArray, mime: String) -> bool:
	var header: Dictionary = Attachment.get_header_dimensions(bytes, mime)
	if not bool(header.get("ok", false)):
		return false
	return _dimensions_ok(int(header.get("width", 0)), int(header.get("height", 0)))


static func _within_limits(image: Image) -> bool:
	return _dimensions_ok(image.get_width(), image.get_height())


static func _dimensions_ok(width: int, height: int) -> bool:
	return (
		width > 0 and height > 0
		and width <= MAX_SIDE and height <= MAX_SIDE
		and width * height <= MAX_PIXELS
	)
