extends RefCounted
## 迁移下载/上传的静态文件系统门面：网络层不直接触碰文件系统。
## 本模块不保存流状态，也不提供文件大小查询；大小由调用方打开文件后读取。

const TEMP_MARKER := ".lty-tmp."
const TEMP_RANDOM_BYTES := 16
const MAX_TEMP_BASE_NAME_LENGTH := 120
const DEFAULT_TEMP_ALLOCATION_ATTEMPTS := 8


static func allocate_sibling_temp_path(
	target: String,
	suffix: String,
	max_attempts: int = DEFAULT_TEMP_ALLOCATION_ATTEMPTS
) -> String:
	var parent := target.get_base_dir()
	var base_name := target.get_file()
	if parent.is_empty() or base_name.is_empty():
		return ""
	if base_name.length() > MAX_TEMP_BASE_NAME_LENGTH:
		base_name = base_name.left(MAX_TEMP_BASE_NAME_LENGTH)
	var crypto := Crypto.new()
	for _attempt in range(maxi(max_attempts, 1)):
		var token := crypto.generate_random_bytes(TEMP_RANDOM_BYTES).hex_encode()
		var candidate := parent.path_join(
			"%s%s%s%s" % [base_name, TEMP_MARKER, token, suffix]
		)
		if not target_exists(candidate):
			return candidate
	return ""


static func directory_exists(path: String) -> bool:
	return not path.is_empty() and DirAccess.dir_exists_absolute(path)


static func target_exists(path: String) -> bool:
	return DirAccess.dir_exists_absolute(path) or FileAccess.file_exists(path)


static func exists(path: String) -> bool:
	return FileAccess.file_exists(path)


static func remove(path: String) -> Error:
	if path.is_empty() or not FileAccess.file_exists(path):
		return OK
	return DirAccess.remove_absolute(path)


static func open_writer(path: String) -> FileAccess:
	return FileAccess.open(path, FileAccess.WRITE)
