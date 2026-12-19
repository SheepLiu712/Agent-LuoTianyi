extends Resource

const AtomicFileWriter = preload("res://src/storage/atomic_file_writer.gd")

const DEFAULT_FILE := "user://window-geometry.cfg"
const KEY_RECT := "rect"
const KEY_MAXIMIZED := "maximized"

@export var file_path: String


func _init(path: String = DEFAULT_FILE) -> void:
	file_path = path


func read_layout(
	key: String,
	fallback: Rect2i,
	minimum: Vector2i,
	screens: Array[Rect2i]
) -> Dictionary:
	var config := ConfigFile.new()
	var load_error := config.load(file_path)
	if load_error != OK and load_error != ERR_FILE_NOT_FOUND:
		push_warning("窗口布局文件读取失败：%s" % error_string(load_error))
	var saved: Variant = config.get_value(key, KEY_RECT, fallback)
	var rect: Rect2i = saved if saved is Rect2i and saved.size.x > 0 and saved.size.y > 0 else fallback
	rect.size = rect.size.max(minimum)
	if not screens.is_empty():
		var usable := screens[0]
		var overlap := 0
		for screen in screens:
			var area := rect.intersection(screen).get_area()
			if area > overlap:
				overlap = area
				usable = screen
		rect.size = rect.size.min(usable.size)
		rect.position.x = clampi(
			rect.position.x, usable.position.x, usable.end.x - rect.size.x
		)
		rect.position.y = clampi(
			rect.position.y, usable.position.y, usable.end.y - rect.size.y
		)
	var maximized: Variant = config.get_value(key, KEY_MAXIMIZED, false)
	return {"rect": rect, "maximized": maximized if maximized is bool else false}


func write_layout(key: String, rect: Rect2i, maximized: bool) -> Error:
	if file_path.is_empty() or key.is_empty() or rect.size.x <= 0 or rect.size.y <= 0:
		return ERR_INVALID_PARAMETER
	var config := ConfigFile.new()
	var load_error := config.load(file_path)
	if load_error != OK and load_error != ERR_FILE_NOT_FOUND:
		return load_error
	config.set_value(key, KEY_RECT, rect)
	config.set_value(key, KEY_MAXIMIZED, maximized)
	return AtomicFileWriter.write_bytes(file_path, config.encode_to_text().to_utf8_buffer())


## 保留已有位置，仅替换尺寸；没有位置记录时不写入，首次打开仍走默认居中。
func resize_layout(key: String, default_size: Vector2i, minimum: Vector2i) -> Error:
	if file_path.is_empty() or key.is_empty() or default_size.x <= 0 or default_size.y <= 0:
		return ERR_INVALID_PARAMETER
	var config := ConfigFile.new()
	var load_error := config.load(file_path)
	if load_error == ERR_FILE_NOT_FOUND:
		return OK
	if load_error != OK:
		return load_error
	var saved: Variant = config.get_value(key, KEY_RECT, null)
	if not saved is Rect2i:
		return OK
	var rect: Rect2i = saved
	if rect.size.x <= 0 or rect.size.y <= 0:
		return OK
	rect.size = default_size.max(minimum)
	config.set_value(key, KEY_RECT, rect)
	return AtomicFileWriter.write_bytes(file_path, config.encode_to_text().to_utf8_buffer())


func reset_all() -> Error:
	if file_path.is_empty():
		return ERR_INVALID_PARAMETER
	if not FileAccess.file_exists(file_path):
		return OK
	return DirAccess.remove_absolute(file_path)
