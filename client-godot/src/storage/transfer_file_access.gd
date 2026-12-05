extends RefCounted
## 迁移下载/上传的静态文件系统门面：网络层不直接触碰文件系统。
## 本模块不保存流状态，也不提供文件大小查询；大小由调用方打开文件后读取。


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
