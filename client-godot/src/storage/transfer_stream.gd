extends RefCounted
## 迁移下载的临时文件读写；网络层不直接触碰文件系统。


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


static func open_writer(path: String) -> RefCounted:
	return FileAccess.open(path, FileAccess.WRITE)


static func size(path: String) -> int:
	if not FileAccess.file_exists(path):
		return 0
	var file := FileAccess.open(path, FileAccess.READ)
	if file == null:
		return 0
	var length := file.get_length()
	file.close()
	return length
