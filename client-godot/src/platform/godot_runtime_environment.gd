extends "res://src/platform/runtime_environment.gd"
## 系统运行环境；使用引擎警告报告错误，避免反向依赖 ClientLog。

const HEADLESS_DISPLAY_SERVER := "headless"
const RELEASE_FILE_PATH := "res://release.json"


func get_user_arguments() -> PackedStringArray:
	return OS.get_cmdline_user_args()


func is_headless() -> bool:
	return DisplayServer.get_name() == HEADLESS_DISPLAY_SERVER


func register_logger(logger: Logger) -> void:
	OS.add_logger(logger)


func unregister_logger(logger: Logger) -> void:
	OS.remove_logger(logger)


func capture(viewport: Viewport, path: String) -> Error:
	if not is_instance_valid(viewport):
		return ERR_INVALID_PARAMETER
	if is_headless():
		return ERR_UNAVAILABLE
	var texture: ViewportTexture = viewport.get_texture()
	if texture == null:
		return ERR_UNCONFIGURED
	var image: Image = texture.get_image()
	if image == null or image.is_empty():
		return ERR_UNCONFIGURED
	return image.save_png(path)


func get_process_id() -> int:
	return OS.get_process_id()


func is_process_running(process_id: int) -> bool:
	return OS.is_process_running(process_id)


func get_os_name() -> String:
	return OS.get_name()


func supports_blur() -> bool:
	# 三种渲染后端均提供模糊路径；实际采样效果取决于后端实现。
	return not is_headless()


func get_release_info() -> Dictionary:
	var file := FileAccess.open(RELEASE_FILE_PATH, FileAccess.READ)
	if file == null:
		push_warning("Cannot read release metadata: %s" % error_string(FileAccess.get_open_error()))
		return {}
	var json := JSON.new()
	var error := json.parse(file.get_as_text())
	if error != OK:
		push_warning("Invalid release metadata at line %d: %s" % [json.get_error_line(), json.get_error_message()])
		return {}
	if not json.data is Dictionary:
		push_warning("Release metadata must be a JSON object.")
		return {}
	return json.data


func get_release_title() -> String:
	var info := get_release_info()
	var product := str(info.get("product", ""))
	var version := str(info.get("version", ""))
	return ("%s %s" % [product, version]).strip_edges()
