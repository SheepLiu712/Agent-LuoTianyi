extends RefCounted
## 头像构图：先取中心正方形再缩放，圆形容器里不会出现拉伸或偏移。
const TARGET_SIDE := 256
const MIN_ZOOM := 1.0
const MAX_ZOOM := 4.0


static func fit_square(image: Image, target: int = TARGET_SIDE) -> Image:
	if image == null or image.is_empty():
		return null
	var side := mini(image.get_width(), image.get_height())
	var left := floori(float(image.get_width() - side) / 2.0)
	var top := floori(float(image.get_height() - side) / 2.0)
	var square := image.get_region(Rect2i(left, top, side, side))
	return _normalize_square(square, target)


## 返回 RGBA8 方形裁剪；输入为 null 或空图时返回 null。
static func crop(image: Image, offset: Vector2, zoom: float, target: int = TARGET_SIDE) -> Image:
	if image == null or image.is_empty():
		return null
	var side := _get_crop_side(image, zoom)
	var center := Vector2(image.get_width(), image.get_height()) * 0.5 + offset
	var left := clampi(int(center.x - side * 0.5), 0, maxi(0, image.get_width() - side))
	var top := clampi(int(center.y - side * 0.5), 0, maxi(0, image.get_height() - side))
	return _normalize_square(image.get_region(Rect2i(left, top, side, side)), target)


## 原图像素坐标中的双轴偏移上限；长方形图片保留长边可取景范围。
static func get_max_offset(image: Image, zoom: float) -> Vector2:
	if image == null or image.is_empty():
		return Vector2.ZERO
	var side := _get_crop_side(image, zoom)
	return (Vector2(image.get_size()) - Vector2(side, side)) * 0.5


static func _get_crop_side(image: Image, zoom: float) -> int:
	return maxi(1, int(float(mini(image.get_width(), image.get_height())) / clampf(zoom, MIN_ZOOM, MAX_ZOOM)))


static func _normalize_square(image: Image, target: int) -> Image:
	var square := image
	if square.get_format() != Image.FORMAT_RGBA8:
		square.convert(Image.FORMAT_RGBA8)
	square.resize(maxi(1, target), maxi(1, target), Image.INTERPOLATE_LANCZOS)
	return square
