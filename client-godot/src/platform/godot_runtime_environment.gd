extends "res://src/platform/runtime_environment.gd"
func arguments() -> PackedStringArray:
	return OS.get_cmdline_user_args()
func is_headless() -> bool:
	return DisplayServer.get_name() == "headless"
func register_logger(logger: Logger) -> void:
	OS.add_logger(logger)
func unregister_logger(logger: Logger) -> void:
	OS.remove_logger(logger)
func capture(viewport: Viewport, path: String) -> Error:
	return viewport.get_texture().get_image().save_png(path)
func process_id() -> int:
	return OS.get_process_id()
func process_running(id: int) -> bool:
	return OS.is_process_running(id)
func os_name() -> String:
	return OS.get_name()
func supports_blur() -> bool:
	if is_headless():
		return false
	var renderer: String = str(ProjectSettings.get_setting("rendering/renderer/rendering_method", "gl_compatibility"))
	return renderer in ["gl_compatibility", "mobile", "forward_plus"]
func release_info() -> Dictionary:
	var parsed: Variant = JSON.parse_string(FileAccess.get_file_as_string("res://release.json"))
	return parsed if parsed is Dictionary else {}
func release_title() -> String:
	var info := release_info()
	var product := str(info.get("product", ""))
	var version := str(info.get("version", ""))
	return ("%s %s" % [product, version]).strip_edges()
