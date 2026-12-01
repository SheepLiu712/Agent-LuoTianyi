extends RefCounted
## 头像构图：先取中心正方形再缩放，圆形容器里不会出现拉伸或偏移。
const TARGET := 256

static func fit_square(image: Image, target: int = TARGET) -> Image:
	var side := mini(image.get_width(), image.get_height())
	var square := image.get_region(Rect2i((image.get_width() - side) / 2, (image.get_height() - side) / 2, side, side))
	if square.get_format() != Image.FORMAT_RGBA8:
		square.convert(Image.FORMAT_RGBA8)
	square.resize(maxi(1, target), maxi(1, target), Image.INTERPOLATE_LANCZOS)
	return square


static func crop(image: Image, offset: Vector2, zoom: float, target: int = TARGET) -> Image:
	if image == null or image.is_empty():
		return null
	var side := maxi(1, int(float(mini(image.get_width(), image.get_height())) / clampf(zoom, 1.0, 4.0)))
	var center := Vector2(image.get_width(), image.get_height()) * 0.5 + offset
	var left := clampi(int(center.x - side * 0.5), 0, maxi(0, image.get_width() - side))
	var top := clampi(int(center.y - side * 0.5), 0, maxi(0, image.get_height() - side))
	var crop := image.get_region(Rect2i(left, top, side, side))
	if crop.get_format() != Image.FORMAT_RGBA8:
		crop.convert(Image.FORMAT_RGBA8)
	crop.resize(maxi(1, target), maxi(1, target), Image.INTERPOLATE_LANCZOS)
	return crop
