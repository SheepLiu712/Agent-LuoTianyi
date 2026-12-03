extends RefCounted
## 媒体根目录迁移：先完整复制 `audio/` 与 `images/`，
## 逐文件做 SHA-256 校验后才删除源文件。
## 这是破坏性操作：复制或校验失败时保留源文件，目标目录可能留下部分成功副本。

const MEDIA_DIRECTORIES: Array[String] = ["audio", "images"]
const PROTECTED: Array[String] = [
	"accounts", "account.cfg", "models", "history", "credentials",
]

const CODE_OK := "OK"
const CODE_EMPTY_PATH := "EMPTY_PATH"
const CODE_PROTECTED_PATH := "PROTECTED_PATH"
const CODE_TARGET_NOT_WRITABLE := "TARGET_NOT_WRITABLE"
const CODE_LINK_NOT_ALLOWED := "LINK_NOT_ALLOWED"
const CODE_INVALID_SOURCE := "INVALID_SOURCE"
const CODE_OVERLAPPING_OR_LINKED_PATH := "OVERLAPPING_OR_LINKED_PATH"
const CODE_SOURCE_CLEANUP_PENDING := "SOURCE_CLEANUP_PENDING"
const CODE_COPY_FAILED := "COPY_FAILED"
const CODE_TARGET_CONFLICT := "TARGET_CONFLICT"
const CODE_SOURCE_UNREADABLE := "SOURCE_UNREADABLE"

const TEMP_SUFFIX_PREFIX := ".migration-"
const TEMP_SUFFIX_END := ".tmp"


## 校验并创建目标目录；名称明确包含副作用，调用方不会误以为只是检查。
func ensure_target_writable(target_dir: String, app_data_root: String) -> Dictionary:
	var target := _normalize(target_dir)
	if target.is_empty():
		return _validation(false, CODE_EMPTY_PATH, target)
	if _is_root(target) or _protected_path(target, app_data_root):
		return _validation(false, CODE_PROTECTED_PATH, target)
	if _has_file_ancestor(target):
		return _validation(false, CODE_TARGET_NOT_WRITABLE, target)
	if _has_link_ancestor(target):
		return _validation(false, CODE_LINK_NOT_ALLOWED, target)
	var error := DirAccess.make_dir_recursive_absolute(target)
	if error != OK or not _writable(target):
		return _validation(false, CODE_TARGET_NOT_WRITABLE, target)
	return _validation(true, CODE_OK, target)


func migrate(from_media_root: String, to_media_root: String) -> Dictionary:
	var source := _normalize(from_media_root)
	var target := _normalize(to_media_root)
	if source.is_empty() or _is_root(source) or _protected_path(source, ""):
		return _result(false, CODE_INVALID_SOURCE, target)
	var validated := ensure_target_writable(to_media_root, "")
	if not bool(validated.get("ok", false)):
		return _result(
			false, str(validated.get("code", CODE_TARGET_NOT_WRITABLE)), target
		)
	if _same_path(source, target):
		return _result(true, CODE_OK, target)
	if (
		_within(source, target)
		or _within(target, source)
		or _has_link_ancestor(source)
	):
		return _result(false, CODE_OVERLAPPING_OR_LINKED_PATH, target)
	var gathered := _gather_media(source)
	if not bool(gathered.get("ok", false)):
		return _result(
			false, str(gathered.get("code", CODE_SOURCE_UNREADABLE)), target
		)
	var files: Array[String] = []
	var gathered_files: Variant = gathered.get("files", [])
	if gathered_files is Array:
		files.assign(gathered_files)
	return _copy_batch(source, target, files)


func _copy_batch(source: String, target: String, files: Array[String]) -> Dictionary:
	var bytes := 0
	for relative in files:
		var copied := _copy_verified(
			source.path_join(relative), target.path_join(relative)
		)
		if not bool(copied.get("ok", false)):
			var failed := _result(
				false, str(copied.get("code", CODE_COPY_FAILED)), target
			)
			failed["failed_relative"] = relative
			return failed
		bytes += int(copied.get("bytes", 0))
	# 清理失败单独报告：数据已经完整存在于目标目录。
	var pending: Array[String] = []
	for relative in files:
		if DirAccess.remove_absolute(source.path_join(relative)) != OK:
			pending.append(relative)
	var result := _result(
		true, CODE_OK if pending.is_empty() else CODE_SOURCE_CLEANUP_PENDING, target
	)
	result["moved_files"] = files.size()
	result["moved_bytes"] = bytes
	result["cleanup_pending"] = pending
	return result


func _copy_verified(source: String, target: String) -> Dictionary:
	if _has_link_ancestor(target):
		return {"ok": false, "code": CODE_LINK_NOT_ALLOWED}
	var original := FileAccess.open(source, FileAccess.READ)
	if original == null:
		return {"ok": false, "code": CODE_SOURCE_UNREADABLE}
	var length := original.get_length()
	original.close()
	if FileAccess.file_exists(target):
		return _existing_copy(source, target, length)
	if DirAccess.make_dir_recursive_absolute(target.get_base_dir()) != OK:
		return {"ok": false, "code": CODE_TARGET_NOT_WRITABLE}
	var temporary := target + TEMP_SUFFIX_PREFIX + str(Time.get_ticks_usec()) + TEMP_SUFFIX_END
	var error := DirAccess.copy_absolute(source, temporary)
	if error == OK and not _verified(source, temporary, length):
		error = ERR_FILE_CORRUPT
	if error == OK:
		error = DirAccess.rename_absolute(temporary, target)
	if error != OK:
		DirAccess.remove_absolute(temporary)
		return {"ok": false, "code": CODE_COPY_FAILED}
	return {"ok": true, "code": CODE_OK, "bytes": length}


func _existing_copy(source: String, target: String, length: int) -> Dictionary:
	if not _verified(source, target, length):
		return {"ok": false, "code": CODE_TARGET_CONFLICT}
	return {"ok": true, "code": CODE_OK, "bytes": length}


func _verified(source: String, target: String, length: int) -> bool:
	var file := FileAccess.open(target, FileAccess.READ)
	if file == null:
		return false
	var equal_length := file.get_length() == length
	file.close()
	var digest := FileAccess.get_sha256(source)
	return (
		equal_length and not digest.is_empty()
		and digest == FileAccess.get_sha256(target)
	)


func _gather_media(source: String) -> Dictionary:
	var files: Array[String] = []
	for kind in MEDIA_DIRECTORIES:
		var path := source.path_join(kind)
		if _has_link_ancestor(path):
			return {"ok": false, "code": CODE_LINK_NOT_ALLOWED}
		if not DirAccess.dir_exists_absolute(path):
			continue
		var error := _gather_directory(source, kind, files)
		if error != OK:
			return {"ok": false, "code": CODE_SOURCE_UNREADABLE}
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


## 本项目仅发布 Windows 客户端，路径比较按不区分大小写处理。
func _same_path(first: String, second: String) -> bool:
	return first.nocasecmp_to(second) == 0


func _within(path: String, root: String) -> bool:
	return _same_path(path, root) or path.to_lower().begins_with(root.to_lower() + "/")


func _validation(ok: bool, code: String, path: String) -> Dictionary:
	return {"ok": ok, "code": code, "normalized_path": path}


func _result(ok: bool, code: String, target: String) -> Dictionary:
	return {
		"ok": ok,
		"code": code,
		"moved_files": 0,
		"moved_bytes": 0,
		"target_root": target,
	}
