extends RefCounted
## Persists exactly one non-sensitive value: the server address.
##
## Login tokens, message tokens, usernames and passwords never reach disk.
## The file is written atomically enough for a single-process mobile client and
## is deliberately capped so a corrupted file cannot exhaust memory.

const SETTINGS_PATH := "user://mobile_settings.json"
const MAX_FILE_BYTES := 16 * 1024
const ServerAddress = preload("res://src/config/server_address.gd")


static func load_server_url(path: String = SETTINGS_PATH) -> String:
	if not FileAccess.file_exists(path):
		return ""
	var file := FileAccess.open(path, FileAccess.READ)
	if file == null:
		return ""
	var raw := file.get_buffer(MAX_FILE_BYTES + 1)
	file.close()
	if raw.size() > MAX_FILE_BYTES:
		return ""
	var parsed: Variant = JSON.parse_string(raw.get_string_from_utf8())
	if not parsed is Dictionary:
		return ""
	var stored_url: Variant = parsed.get("server_url")
	if not stored_url is String:
		return ""
	var normalized := ServerAddress.normalize(str(stored_url))
	return normalized if ServerAddress.allows_insecure(normalized) else ""


static func save_server_url(address: String, path: String = SETTINGS_PATH) -> Dictionary:
	var normalized := ServerAddress.normalize(address)
	if normalized.is_empty():
		return _failure("INVALID_ADDRESS", "服务器地址格式无效")
	if not ServerAddress.allows_insecure(normalized):
		return _failure("INSECURE_ADDRESS", "服务器必须使用 HTTPS（本机调试地址除外）")
	var file := FileAccess.open(path, FileAccess.WRITE)
	if file == null:
		return _failure("IO_ERROR", "无法保存服务器地址")
	file.store_string(JSON.stringify({"server_url": normalized}))
	file.flush()
	file.close()
	return {"ok": true, "code": "", "detail": "", "server_url": normalized}


static func clear_server_url(path: String = SETTINGS_PATH) -> void:
	if FileAccess.file_exists(path):
		DirAccess.remove_absolute(ProjectSettings.globalize_path(path))


static func _failure(code: String, detail: String) -> Dictionary:
	return {"ok": false, "code": code, "detail": detail}
