extends Resource
## Copy and verify the entire media batch before removing any source file.
const MEDIA_DIRECTORIES := ["audio", "images"]
const PROTECTED := ["accounts", "account.cfg", "models", "history", "credentials"]

func validate_target(target_dir: String, app_data_root: String) -> Dictionary:
	var target := _normalize(target_dir)
	if target.is_empty():
		return _validation(false, "EMPTY_PATH", target)
	if _is_root(target) or _protected_path(target, app_data_root):
		return _validation(false, "PROTECTED_PATH", target)
	if _has_file_ancestor(target):
		return _validation(false, "TARGET_NOT_WRITABLE", target)
	if _has_link_ancestor(target):
		return _validation(false, "LINK_NOT_ALLOWED", target)
	var error := DirAccess.make_dir_recursive_absolute(target)
	if error != OK or not _writable(target):
		return _validation(false, "TARGET_NOT_WRITABLE", target)
	return _validation(true, "OK", target)

func migrate(from_media_root: String, to_media_root: String) -> Dictionary:
	var source := _normalize(from_media_root)
	var target := _normalize(to_media_root)
	if source.is_empty() or _is_root(source) or _protected_path(source, ""):
		return _result(false, "INVALID_SOURCE", target)
	var validated := validate_target(to_media_root, "")
	if not validated.ok:
		return _result(false, validated.code, target)
	if _same_path(source, target):
		return _result(true, "OK", target)
	if _within(source, target) or _within(target, source) or _has_link_ancestor(source):
		return _result(false, "OVERLAPPING_OR_LINKED_PATH", target)
	var gathered := _gather_media(source)
	if not gathered.ok:
		return _result(false, gathered.code, target)
	return _copy_batch(source, target, gathered.files)

func _copy_batch(source: String, target: String, files: Array[String]) -> Dictionary:
	var bytes := 0
	for relative in files:
		var copied := _copy_verified(source.path_join(relative), target.path_join(relative))
		if not copied.ok:
			return _result(false, copied.code, target)
		bytes += int(copied.bytes)
	# A failed cleanup is reported separately: all data already exists at the target.
	var pending: Array[String] = []
	for relative in files:
		if DirAccess.remove_absolute(source.path_join(relative)) != OK:
			pending.append(relative)
	var result := _result(true, "OK" if pending.is_empty() else "SOURCE_CLEANUP_PENDING", target)
	result.moved_files = files.size()
	result.moved_bytes = bytes
	result["cleanup_pending"] = pending
	return result

func _copy_verified(source: String, target: String) -> Dictionary:
	if _has_link_ancestor(target):
		return {"ok": false, "code": "LINK_NOT_ALLOWED"}
	var original := FileAccess.open(source, FileAccess.READ)
	if original == null:
		return {"ok": false, "code": "SOURCE_UNREADABLE"}
	var length := original.get_length()
	original.close()
	if FileAccess.file_exists(target):
		return _existing_copy(source, target, length)
	if DirAccess.make_dir_recursive_absolute(target.get_base_dir()) != OK:
		return {"ok": false, "code": "TARGET_NOT_WRITABLE"}
	var temporary := target + ".migration-" + str(Time.get_ticks_usec()) + ".tmp"
	var error := DirAccess.copy_absolute(source, temporary)
	if error == OK and not _verified(source, temporary, length):
		error = ERR_FILE_CORRUPT
	if error == OK:
		error = DirAccess.rename_absolute(temporary, target)
	if error != OK:
		DirAccess.remove_absolute(temporary)
		return {"ok": false, "code": "COPY_FAILED"}
	return {"ok": true, "code": "OK", "bytes": length}

func _existing_copy(source: String, target: String, length: int) -> Dictionary:
	if not _verified(source, target, length):
		return {"ok": false, "code": "TARGET_CONFLICT"}
	return {"ok": true, "code": "OK", "bytes": length}

func _verified(source: String, target: String, length: int) -> bool:
	var file := FileAccess.open(target, FileAccess.READ)
	if file == null:
		return false
	var equal_length := file.get_length() == length
	file.close()
	var digest := FileAccess.get_sha256(source)
	return equal_length and not digest.is_empty() and digest == FileAccess.get_sha256(target)

func _gather_media(source: String) -> Dictionary:
	var files: Array[String] = []
	for kind in MEDIA_DIRECTORIES:
		var path := source.path_join(kind)
		if _has_link_ancestor(path):
			return {"ok": false, "code": "LINK_NOT_ALLOWED"}
		if not DirAccess.dir_exists_absolute(path):
			continue
		var error := _gather_directory(source, kind, files)
		if error != OK:
			return {"ok": false, "code": "SOURCE_UNREADABLE"}
	return {"ok": true, "files": files}

func _gather_directory(root: String, relative: String, files: Array[String]) -> Error:
	var directory := DirAccess.open(root.path_join(relative))
	if directory == null:
		return ERR_CANT_OPEN
	var error := directory.list_dir_begin()
	if error != OK:
		return error
	var entry := directory.get_next()
	while not entry.is_empty():
		var child := relative.path_join(entry)
		if directory.is_link(entry):
			return ERR_INVALID_DATA
		if directory.current_is_dir():
			error = _gather_directory(root, child, files)
		else:
			files.append(child)
		if error != OK:
			return error
		entry = directory.get_next()
	directory.list_dir_end()
	return OK

func _normalize(path: String) -> String:
	var stripped := path.strip_edges().replace("\\", "/")
	if stripped.is_empty() or not stripped.is_absolute_path():
		return ""
	return ProjectSettings.globalize_path(stripped).simplify_path().trim_suffix("/")

func _is_root(path: String) -> bool:
	if path.is_empty() or path.ends_with(":") or path == path.get_base_dir():
		return true
	return path.begins_with("//") and path.trim_prefix("//").split("/", false).size() <= 2

func _protected_path(path: String, app_data_root: String) -> bool:
	for part in path.to_lower().split("/", false):
		if part in PROTECTED:
			return true
	var app_root := _normalize(app_data_root)
	if app_root.is_empty():
		return false
	for name in PROTECTED:
		if _within(path, app_root.path_join(name)):
			return true
	return false

func _has_file_ancestor(path: String) -> bool:
	var cursor := path
	while true:
		if FileAccess.file_exists(cursor):
			return true
		var parent := cursor.get_base_dir()
		if _is_root(cursor) or parent == cursor:
			return false
		cursor = parent
	return false

func _has_link_ancestor(path: String) -> bool:
	var cursor := path
	while not _is_root(cursor):
		var parent := cursor.get_base_dir()
		var directory := DirAccess.open(parent)
		if directory != null and directory.is_link(cursor.get_file()):
			return true
		cursor = parent
	return false

func _writable(target: String) -> bool:
	var probe := target.path_join(".agentluo-write-" + str(Time.get_ticks_usec()) + ".tmp")
	var file := FileAccess.open(probe, FileAccess.WRITE)
	if file == null:
		return false
	file.store_8(0)
	file.flush()
	var error := file.get_error()
	file.close()
	var removed := DirAccess.remove_absolute(probe)
	return error == OK and removed == OK

func _same_path(first: String, second: String) -> bool:
	return first.nocasecmp_to(second) == 0

func _within(path: String, root: String) -> bool:
	return _same_path(path, root) or path.to_lower().begins_with(root.to_lower() + "/")

func _validation(ok: bool, code: String, path: String) -> Dictionary:
	return {"ok": ok, "code": code, "normalized_path": path}

func _result(ok: bool, code: String, target: String) -> Dictionary:
	return {"ok": ok, "code": code, "moved_files": 0, "moved_bytes": 0, "target_root": target}
