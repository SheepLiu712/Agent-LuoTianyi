extends "res://src/storage/settings_store.gd"

const AtomicFileWriter = preload("res://src/storage/atomic_file_writer.gd")

@export var file_path := ""
var _config := ConfigFile.new()


func _init(path: String = "") -> void:
	file_path = path


func load_settings() -> Error:
	if file_path.is_empty():
		return ERR_INVALID_PARAMETER
	var candidate := ConfigFile.new()
	var error := candidate.load(file_path)
	if error == OK:
		_config = candidate
	return error


func get_value(section: String, key: String, fallback: Variant = null) -> Variant:
	if not _config.has_section_key(section, key):
		return fallback
	return _config.get_value(section, key, fallback)


func set_value(section: String, key: String, value: Variant) -> void:
	if value == null:
		if _config.has_section_key(section, key):
			_config.erase_section_key(section, key)
		return
	_config.set_value(section, key, value)


func save_settings() -> Error:
	if file_path.is_empty():
		return ERR_INVALID_PARAMETER
	return AtomicFileWriter.write_bytes(file_path, _config.encode_to_text().to_utf8_buffer())


func clear_section(section: String) -> Error:
	if _config.has_section(section):
		_config.erase_section(section)
	return save_settings()
