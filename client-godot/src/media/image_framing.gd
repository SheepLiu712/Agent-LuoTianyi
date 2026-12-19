extends RefCounted
## 任意宽高比的取景裁切：固定比例取景框、拖动中心点与缩放。

const MIN_ZOOM := 1.0
const MAX_ZOOM := 4.0
const MIN_ASPECT := 0.05
const MAX_ASPECT := 20.0


static func normalize_aspect(aspect: float) -> float:
	if not is_finite(aspect) or aspect <= 0.0:
		return 1.0
	return clampf(aspect, MIN_ASPECT, MAX_ASPECT)


static func crop_size(image: Image, aspect: float, zoom: float) -> Vector2:
	if image == null or image.is_empty():
		return Vector2.ZERO
	var ratio := normalize_aspect(aspect)
	var width := float(image.get_width())
	var height := width / ratio
	if height > float(image.get_height()):
		height = float(image.get_height())
		width = height * ratio
	return Vector2(width, height) / clampf(zoom, MIN_ZOOM, MAX_ZOOM)


static func crop_rect(image: Image, center: Vector2, aspect: float, zoom: float) -> Rect2:
	if image == null or image.is_empty():
		return Rect2()
	var size := crop_size(image, aspect, zoom)
	var limit := Vector2(image.get_width(), image.get_height()) - size
	var top_left := (center - size * 0.5).clamp(Vector2.ZERO, limit.max(Vector2.ZERO))
	return Rect2(top_left, size)


static func clamp_center(image: Image, center: Vector2, aspect: float, zoom: float) -> Vector2:
	var rect := crop_rect(image, center, aspect, zoom)
	return rect.position + rect.size * 0.5


static func initial_center(image: Image) -> Vector2:
	if image == null or image.is_empty():
		return Vector2.ZERO
	return Vector2(image.get_width(), image.get_height()) * 0.5


static func output_size(aspect: float, max_side: int) -> Vector2i:
	var ratio := normalize_aspect(aspect)
	var side := maxi(1, max_side)
	if ratio >= 1.0:
		return Vector2i(side, maxi(1, roundi(float(side) / ratio)))
	return Vector2i(maxi(1, roundi(float(side) * ratio)), side)


static func crop(
	image: Image,
	center: Vector2,
	aspect: float,
	zoom: float,
	target_size: Vector2i
) -> Image:
	if image == null or image.is_empty():
		return null
	var rect := crop_rect(image, center, aspect, zoom)
	var left := clampi(floori(rect.position.x), 0, maxi(0, image.get_width() - 1))
	var top := clampi(floori(rect.position.y), 0, maxi(0, image.get_height() - 1))
	var width := clampi(roundi(rect.size.x), 1, image.get_width() - left)
	var height := clampi(roundi(rect.size.y), 1, image.get_height() - top)
	var result := image.get_region(Rect2i(left, top, width, height))
	if result.get_format() != Image.FORMAT_RGBA8:
		result.convert(Image.FORMAT_RGBA8)
	result.resize(maxi(1, target_size.x), maxi(1, target_size.y), Image.INTERPOLATE_LANCZOS)
	return result
