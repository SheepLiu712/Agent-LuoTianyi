extends RefCounted
## 迁移清单覆盖所有账号。提交前只写目标，回滚只处理本次创建的文件。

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
const CODE_INVALID_PHASE := "INVALID_PHASE"

const TEMP_SUFFIX_PREFIX := ".migration-"
const TEMP_SUFFIX_END := ".tmp"


class MediaFile:
	var relative: String
	var length: int
	var digest: String
	var existing: bool


class Plan:
	enum Phase { PLANNED, STAGING, STAGED, ROLLED_BACK, COMMITTED }

	var source: String
	var target: String
	var code: String
	var failed_relative: String
	var files: Array[MediaFile] = []
	var created: Array[MediaFile] = []
	var temporary: String
	var phase := Phase.PLANNED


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
	var batch := plan(from_media_root, to_media_root)
	var result := stage(batch)
	if not result.get("ok", false):
		return result
	return cleanup_source(batch)


func ensure_media_target(target: String, app_root: String, scope: String = "") -> Dictionary:
	var validated := ensure_target_writable(target, app_root)
	if not validated.get("ok", false):
		return validated
	for kind: String in MEDIA_DIRECTORIES:
		var child := str(validated.get("normalized_path", "")).path_join(kind)
		if not scope.is_empty():
			child = child.path_join(scope)
		var checked := ensure_target_writable(child, app_root)
		if not checked.get("ok", false):
			return checked
	return validated


func plan(from_root: String, to_root: String, app_root: String = "", scope: String = "") -> Plan:
	var batch := Plan.new()
	batch.source = _normalize(from_root)
	batch.target = _normalize(to_root)
	batch.code = _validate_roots(batch, app_root, scope)
	if batch.code != CODE_OK or _same_path(batch.source, batch.target):
		return batch
	for kind: String in MEDIA_DIRECTORIES:
		var path := batch.source.path_join(kind)
		if _has_link_ancestor(path):
			batch.code = CODE_LINK_NOT_ALLOWED
		elif FileAccess.file_exists(path):
			batch.code = CODE_INVALID_SOURCE
		elif DirAccess.dir_exists_absolute(path):
			batch.code = _gather_directory(batch, kind)
		if batch.code != CODE_OK:
			break
	return batch


func _validate_roots(batch: Plan, app_root: String, scope: String) -> String:
	var source := batch.source
	var target := batch.target
	if _is_root(source) or _protected_path(source, app_root) or not DirAccess.dir_exists_absolute(source):
		return CODE_INVALID_SOURCE
	if _has_link_ancestor(source):
		return CODE_OVERLAPPING_OR_LINKED_PATH
	if target.is_empty():
		return CODE_EMPTY_PATH
	if _is_root(target) or _protected_path(target, app_root):
		return CODE_PROTECTED_PATH
	if not _same_path(source, target) and (_within(source, target) or _within(target, source)):
		return CODE_OVERLAPPING_OR_LINKED_PATH
	var validated := ensure_media_target(target, app_root, scope)
	return str(validated.get("code", CODE_TARGET_NOT_WRITABLE))


func _gather_directory(batch: Plan, relative: String) -> String:
	var directory := DirAccess.open(batch.source.path_join(relative))
	if directory == null or directory.list_dir_begin() != OK:
		return CODE_SOURCE_UNREADABLE
	var code := CODE_OK
	var entry := directory.get_next()
	while not entry.is_empty():
		var child := relative.path_join(entry)
		if directory.is_link(entry):
			code = CODE_LINK_NOT_ALLOWED
		elif entry.to_lower() in PROTECTED:
			code = CODE_PROTECTED_PATH
		elif directory.current_is_dir():
			code = _gather_directory(batch, child)
		else:
			code = _plan_file(batch, child)
		if code != CODE_OK:
			if batch.failed_relative.is_empty():
				batch.failed_relative = child
			break
		entry = directory.get_next()
	directory.list_dir_end()
	return code


func _plan_file(batch: Plan, relative: String) -> String:
	var source := batch.source.path_join(relative)
	var target := batch.target.path_join(relative)
	if _has_link_ancestor(target):
		return CODE_LINK_NOT_ALLOWED
	if DirAccess.dir_exists_absolute(target) or _has_file_ancestor(target.get_base_dir()):
		return CODE_TARGET_CONFLICT
	var file := FileAccess.open(source, FileAccess.READ)
	if file == null:
		return CODE_SOURCE_UNREADABLE
	var item := MediaFile.new()
	item.relative = relative
	item.length = file.get_length()
	file.close()
	item.digest = FileAccess.get_sha256(source)
	if item.digest.is_empty():
		return CODE_SOURCE_UNREADABLE
	item.existing = FileAccess.file_exists(target)
	if item.existing and not _verified(target, item):
		return CODE_TARGET_CONFLICT
	batch.files.append(item)
	return CODE_OK


## 复制错误在本阶段内回滚。成功后由调用方决定提交或回滚。
func stage(batch: Plan) -> Dictionary:
	if batch.code != CODE_OK:
		return _failure(batch, batch.code)
	if batch.phase != Plan.Phase.PLANNED:
		return _failure(batch, CODE_INVALID_PHASE)
	batch.phase = Plan.Phase.STAGING
	for item: MediaFile in batch.files:
		var code := _stage_file(batch, item)
		if code != CODE_OK:
			batch.failed_relative = item.relative
			return rollback_stage(batch, code)
	batch.phase = Plan.Phase.STAGED
	return result_for(true, CODE_OK, batch.target)


func _stage_file(batch: Plan, item: MediaFile) -> String:
	var source := batch.source.path_join(item.relative)
	var target := batch.target.path_join(item.relative)
	if _has_link_ancestor(source) or _has_link_ancestor(target):
		return CODE_LINK_NOT_ALLOWED
	if item.existing:
		return CODE_OK if _verified(target, item) else CODE_TARGET_CONFLICT
	if DirAccess.make_dir_recursive_absolute(target.get_base_dir()) != OK:
		return CODE_TARGET_NOT_WRITABLE
	var temporary := target + TEMP_SUFFIX_PREFIX + str(Time.get_ticks_usec()) + TEMP_SUFFIX_END
	if FileAccess.file_exists(temporary) or DirAccess.dir_exists_absolute(temporary) or _has_link_ancestor(temporary):
		return CODE_TARGET_CONFLICT
	batch.temporary = temporary
	if _copy_file(source, temporary) != OK or not _verified(temporary, item):
		return CODE_COPY_FAILED
	if FileAccess.file_exists(target) or _has_link_ancestor(target):
		return CODE_TARGET_CONFLICT
	if DirAccess.rename_absolute(temporary, target) != OK:
		return CODE_COPY_FAILED
	batch.temporary = ""
	batch.created.append(item)
	return CODE_OK


func _copy_file(source: String, temporary: String) -> Error:
	return DirAccess.copy_absolute(source, temporary)


func _verified(path: String, item: MediaFile) -> bool:
	var file := FileAccess.open(path, FileAccess.READ)
	if file == null:
		return false
	var length := file.get_length()
	file.close()
	return length == item.length and FileAccess.get_sha256(path) == item.digest


func rollback_stage(batch: Plan, code: String) -> Dictionary:
	if batch.phase not in [Plan.Phase.STAGING, Plan.Phase.STAGED]:
		return _failure(batch, CODE_INVALID_PHASE)
	batch.phase = Plan.Phase.ROLLED_BACK
	var result := _failure(batch, code)
	if not batch.temporary.is_empty() and FileAccess.file_exists(batch.temporary):
		result["rollback_ok"] = _remove_file(batch.temporary) == OK
	for item: MediaFile in batch.created:
		var path := batch.target.path_join(item.relative)
		if FileAccess.file_exists(path) and (not _verified(path, item) or _remove_file(path) != OK):
			result["rollback_ok"] = false
	return result


## 仅在配置及缓存绑定都提交后调用。变更过的文件也保留在源目录。
func cleanup_source(batch: Plan) -> Dictionary:
	if batch.phase != Plan.Phase.STAGED:
		return _failure(batch, CODE_INVALID_PHASE)
	batch.phase = Plan.Phase.COMMITTED
	var pending: Array[String] = []
	var bytes := 0
	for item: MediaFile in batch.files:
		var source := batch.source.path_join(item.relative)
		var target := batch.target.path_join(item.relative)
		bytes += item.length
		if _has_link_ancestor(target) or not _verified(target, item) or not _verified(source, item):
			pending.append(item.relative)
		elif _remove_file(source) != OK:
			pending.append(item.relative)
	var code := CODE_OK if pending.is_empty() else CODE_SOURCE_CLEANUP_PENDING
	var result := result_for(true, code, batch.target)
	result["moved_files"] = batch.files.size()
	result["moved_bytes"] = bytes
	result["cleanup_pending"] = pending
	return result


func _remove_file(path: String) -> Error:
	if _has_link_ancestor(path):
		return ERR_INVALID_DATA
	return DirAccess.remove_absolute(path)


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
	if FileAccess.file_exists(probe) or _has_link_ancestor(probe):
		return false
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


func _failure(batch: Plan, code: String) -> Dictionary:
	var result := result_for(false, code, batch.target)
	if not batch.failed_relative.is_empty():
		result["failed_relative"] = batch.failed_relative
	return result


static func result_for(ok: bool, code: String, target: String) -> Dictionary:
	return {
		"ok": ok,
		"code": code,
		"moved_files": 0,
		"moved_bytes": 0,
		"target": target,
		"target_root": target,
		"rollback_ok": true,
		"cleanup_pending": [],
	}
