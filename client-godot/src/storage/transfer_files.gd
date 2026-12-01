extends RefCounted
## 聊天与记忆迁移的受限文件读写：不依赖 shell 解压，也不信任 ZIP 目录声明。

const MAX_UPLOAD_BYTES := 1024 * 1024 * 1024
const MAX_EXPANDED_BYTES := 2 * 1024 * 1024 * 1024
const MAX_ARCHIVE_ENTRIES := 4096
const MAX_IN_MEMORY_UPLOAD_BYTES := 64 * 1024 * 1024
const CHUNK_SIZE := 64 * 1024

const EOCD_SIGNATURE := 0x06054b50
const CENTRAL_SIGNATURE := 0x02014b50
const LOCAL_SIGNATURE := 0x04034b50
const RESERVED_NAMES := [
	"CON", "PRN", "AUX", "NUL",
	"COM1", "COM2", "COM3", "COM4", "COM5", "COM6", "COM7", "COM8", "COM9",
	"LPT1", "LPT2", "LPT3", "LPT4", "LPT5", "LPT6", "LPT7", "LPT8", "LPT9",
]


static func create_directory_archive(root: String, output: String, cancelled: Callable = Callable()) -> Dictionary:
	if not DirAccess.dir_exists_absolute(root):
		return _failure("FILE_NOT_FOUND", "目录不存在")
	if _is_link(root):
		return _failure("SYMLINK_REJECTED", "目录包不能包含符号链接或目录联接")
	if output.is_empty():
		return _failure("INVALID_INPUT", "输出路径为空")
	var parent := output.get_base_dir()
	if not parent.is_empty() and DirAccess.make_dir_recursive_absolute(parent) != OK:
		return _failure("IO_ERROR", "无法创建输出目录")
	_remove_file(output)
	var packer := ZIPPacker.new()
	var opened := packer.open(output)
	if opened != OK:
		return _failure("ARCHIVE_OPEN_FAILED", error_string(opened))
	var state := {"entries": 0, "expanded": 0}
	var result := _append_directory(packer, root, "", cancelled, state)
	if not result.ok:
		packer.close()
		_remove_file(output)
		return result
	var closed := packer.close()
	if closed != OK:
		_remove_file(output)
		return _failure("ARCHIVE_WRITE_FAILED", error_string(closed))
	var archive := FileAccess.open(output, FileAccess.READ)
	if archive == null:
		_remove_file(output)
		return _failure("IO_ERROR", "无法读取刚生成的 ZIP")
	var size := archive.get_length()
	archive.close()
	if size > MAX_UPLOAD_BYTES:
		_remove_file(output)
		return _failure("UPLOAD_TOO_LARGE", "上传大小超过 1 GiB 上限")
	var checked := inspect_archive(output)
	if not checked.ok:
		_remove_file(output)
		return checked
	return _ok({"path": output, "size": size, "entries": checked.data.entries, "expanded_size": checked.data.expanded_size})


static func inspect_archive(zip_path: String) -> Dictionary:
	var file := FileAccess.open(zip_path, FileAccess.READ)
	if file == null:
		return _failure("FILE_NOT_FOUND", "ZIP 不存在")
	var length := file.get_length()
	if length < 22:
		file.close()
		return _failure("INVALID_ARCHIVE", "ZIP 结构无效")
	var tail_size := mini(length, 22 + 65535)
	file.seek(length - tail_size)
	var tail := file.get_buffer(tail_size)
	var eocd := -1
	var cursor := tail.size() - 22
	while cursor >= 0:
		if tail.decode_u32(cursor) == EOCD_SIGNATURE:
			var comment_length := tail.decode_u16(cursor + 20)
			if cursor + 22 + comment_length <= tail.size():
				eocd = cursor
				break
		cursor -= 1
	if eocd < 0:
		file.close()
		return _failure("INVALID_ARCHIVE", "ZIP 结束记录缺失")
	var total_entries := tail.decode_u16(eocd + 10)
	var central_size := tail.decode_u32(eocd + 12)
	var central_offset := tail.decode_u32(eocd + 16)
	if total_entries == 0xFFFF or central_size == 0xFFFFFFFF or central_offset == 0xFFFFFFFF:
		file.close()
		return _failure("ZIP64_UNSUPPORTED", "不支持 ZIP64 迁移包")
	if total_entries > MAX_ARCHIVE_ENTRIES:
		file.close()
		return _failure("TOO_MANY_ENTRIES", "ZIP 条目超过 4096 项上限")
	if central_offset + central_size > length:
		file.close()
		return _failure("INVALID_ARCHIVE", "ZIP 中央目录越界")
	file.seek(central_offset)
	var entries: Array[Dictionary] = []
	var seen := {}
	var expanded := 0
	for index in total_entries:
		if file.get_position() + 46 > length:
			file.close()
			return _failure("INVALID_ARCHIVE", "ZIP 中央目录被截断")
		var header := file.get_buffer(46)
		if header.size() != 46 or header.decode_u32(0) != CENTRAL_SIGNATURE:
			file.close()
			return _failure("INVALID_ARCHIVE", "ZIP 中央目录签名无效")
		var flags := header.decode_u16(8)
		var method := header.decode_u16(10)
		var compressed_size := header.decode_u32(20)
		var uncompressed_size := header.decode_u32(24)
		var name_length := header.decode_u16(28)
		var extra_length := header.decode_u16(30)
		var comment_length := header.decode_u16(32)
		var external_attr := header.decode_u32(38)
		var local_offset := header.decode_u32(42)
		var name_bytes := file.get_buffer(name_length)
		if name_bytes.size() != name_length:
			file.close()
			return _failure("INVALID_ARCHIVE", "ZIP 文件名被截断")
		var name := name_bytes.get_string_from_utf8()
		var next_position := file.get_position() + extra_length + comment_length
		if next_position > length:
			file.close()
			return _failure("INVALID_ARCHIVE", "ZIP 扩展字段越界")
		if local_offset + 30 > length:
			file.close()
			return _failure("INVALID_ARCHIVE", "ZIP 本地头越界")
		file.seek(local_offset)
		var local_header := file.get_buffer(30)
		file.seek(next_position)
		if local_header.size() != 30 or local_header.decode_u32(0) != LOCAL_SIGNATURE:
			file.close()
			return _failure("INVALID_ARCHIVE", "ZIP 本地头签名无效")
		if flags & 1:
			file.close()
			return _failure("ENCRYPTED_ARCHIVE", "不支持加密 ZIP")
		if method != 0 and method != 8:
			file.close()
			return _failure("UNSUPPORTED_COMPRESSION", "ZIP 压缩方式不受支持")
		var mode := (external_attr >> 16) & 0xFFFF
		var kind := mode & 0xF000
		if kind == 0xA000:
			file.close()
			return _failure("SYMLINK_REJECTED", "ZIP 不能包含符号链接")
		if kind != 0 and kind != 0x4000 and kind != 0x8000:
			file.close()
			return _failure("SPECIAL_FILE_REJECTED", "ZIP 不能包含特殊文件")
		var is_dir := name.ends_with("/") or kind == 0x4000
		if name.ends_with("/") and kind == 0x8000:
			file.close()
			return _failure("INVALID_ARCHIVE", "ZIP 文件类型与名称冲突")
		var parts = _safe_parts(name, is_dir)
		if parts == null:
			file.close()
			return _failure("UNSAFE_PATH", "ZIP 包含不安全的路径")
		var key: String = "/".join(parts).to_lower()
		if seen.has(key):
			file.close()
			return _failure("DUPLICATE_PATH", "ZIP 包含重复路径")
		seen[key] = is_dir
		if not is_dir:
			entries.append({
				"name": "/".join(parts),
				"parts": parts,
				"is_dir": false,
				"size": uncompressed_size,
				"compressed_size": compressed_size,
			})
		else:
			entries.append({"name": "/".join(parts), "parts": parts, "is_dir": true, "size": 0, "compressed_size": 0})
		expanded += uncompressed_size
		if expanded > MAX_EXPANDED_BYTES:
			file.close()
			return _failure("ARCHIVE_TOO_LARGE", "ZIP 展开大小超过 2 GiB 上限")
	file.close()
	for entry in entries:
		var parts = entry.parts
		for depth in range(1, parts.size()):
			var prefix: String = "/".join(parts.slice(0, depth)).to_lower()
			if seen.has(prefix) and not bool(seen[prefix]):
				return _failure("PATH_CONFLICT", "ZIP 包含文件与目录冲突")
	return _ok({"entries": entries.size(), "expanded_size": expanded, "list": entries})


static func unpack_archive(zip_path: String, destination: String, cancelled: Callable = Callable()) -> Dictionary:
	if not FileAccess.file_exists(zip_path):
		return _failure("FILE_NOT_FOUND", "ZIP 不存在")
	if DirAccess.dir_exists_absolute(destination) or FileAccess.file_exists(destination):
		return _failure("DESTINATION_EXISTS", "目录包的目标已存在，请选择新的目录名")
	var checked := inspect_archive(zip_path)
	if not checked.ok:
		return checked
	var reader := ZIPReader.new()
	var opened := reader.open(zip_path)
	if opened != OK:
		return _failure("ARCHIVE_OPEN_FAILED", error_string(opened))
	var created := DirAccess.make_dir_recursive_absolute(destination)
	if created != OK:
		reader.close()
		return _failure("IO_ERROR", "无法创建解包目录")
	var total := 0
	for entry in checked.data.list:
		if _is_cancelled(cancelled):
			reader.close()
			remove_tree(destination)
			return _failure("CANCELLED", "操作已取消")
		var target := destination.path_join(entry.name)
		if not _inside(destination, target):
			reader.close()
			remove_tree(destination)
			return _failure("UNSAFE_PATH", "ZIP 目标路径越界")
		if entry.is_dir:
			if DirAccess.make_dir_recursive_absolute(target) != OK:
				reader.close()
				remove_tree(destination)
				return _failure("IO_ERROR", "无法创建子目录")
			continue
		if DirAccess.make_dir_recursive_absolute(target.get_base_dir()) != OK:
			reader.close()
			remove_tree(destination)
			return _failure("IO_ERROR", "无法创建父目录")
		var bytes := reader.read_file(entry.name)
		if bytes.size() != entry.size:
			reader.close()
			remove_tree(destination)
			return _failure("ARCHIVE_SIZE_MISMATCH", "ZIP 实际展开大小与声明不一致")
		total += bytes.size()
		if total > MAX_EXPANDED_BYTES:
			reader.close()
			remove_tree(destination)
			return _failure("ARCHIVE_TOO_LARGE", "ZIP 展开大小超过 2 GiB 上限")
		var output := FileAccess.open(target, FileAccess.WRITE)
		if output == null:
			reader.close()
			remove_tree(destination)
			return _failure("IO_ERROR", "无法写入解包文件")
		output.store_buffer(bytes)
		output.flush()
		var error := output.get_error()
		output.close()
		if error != OK:
			reader.close()
			remove_tree(destination)
			return _failure("IO_ERROR", "解包文件写入失败")
	reader.close()
	return _ok({"path": destination, "entries": checked.data.entries, "expanded_size": total})


static func commit_download(part_path: String, destination: String, directory: bool, cancelled: Callable = Callable()) -> Dictionary:
	if not FileAccess.file_exists(part_path):
		return _failure("DOWNLOAD_INCOMPLETE", "下载临时文件不存在")
	if destination.is_empty():
		_remove_file(part_path)
		return _failure("INVALID_INPUT", "目标路径为空")
	if DirAccess.dir_exists_absolute(destination) or FileAccess.file_exists(destination):
		if directory:
			_remove_file(part_path)
			return _failure("DESTINATION_EXISTS", "目录包的目标已存在，请选择新的目录名")
		var removed := DirAccess.remove_absolute(destination)
		if removed != OK:
			_remove_file(part_path)
			return _failure("DESTINATION_EXISTS", "目标文件无法替换")
	if directory:
		var staging := destination + ".part-dir"
		remove_tree(staging)
		var unpacked := unpack_archive(part_path, staging, cancelled)
		if not unpacked.ok:
			remove_tree(staging)
			_remove_file(part_path)
			return unpacked
		if _is_cancelled(cancelled):
			remove_tree(staging)
			_remove_file(part_path)
			return _failure("CANCELLED", "操作已取消")
		var renamed := DirAccess.rename_absolute(staging, destination)
		if renamed != OK:
			remove_tree(staging)
			_remove_file(part_path)
			return _failure("RENAME_FAILED", error_string(renamed))
		_remove_file(part_path)
		return _ok({"path": destination, "entries": unpacked.data.entries, "expanded_size": unpacked.data.expanded_size})
	var parent := destination.get_base_dir()
	if parent.is_empty() or not DirAccess.dir_exists_absolute(parent):
		_remove_file(part_path)
		return _failure("PARENT_MISSING", "保存位置不存在")
	if _is_cancelled(cancelled):
		_remove_file(part_path)
		return _failure("CANCELLED", "操作已取消")
	var renamed := DirAccess.rename_absolute(part_path, destination)
	if renamed != OK:
		_remove_file(part_path)
		return _failure("RENAME_FAILED", error_string(renamed))
	var published := FileAccess.open(destination, FileAccess.READ)
	if published == null:
		return _failure("IO_ERROR", "无法读取已发布文件")
	var size := published.get_length()
	published.close()
	return _ok({"path": destination, "size": size})


static func read_upload(source_path: String, cancelled: Callable = Callable(), in_memory_limit: int = MAX_IN_MEMORY_UPLOAD_BYTES) -> Dictionary:
	if DirAccess.dir_exists_absolute(source_path):
		if _is_link(source_path):
			return _failure("SYMLINK_REJECTED", "目录包不能包含符号链接或目录联接")
		var temporary := _temporary_path("agentluo-upload-", ".zip")
		var archived := create_directory_archive(source_path, temporary, cancelled)
		if not archived.ok:
			_remove_file(temporary)
			return archived
		var result := _read_file(temporary, cancelled, in_memory_limit)
		_remove_file(temporary)
		if result.ok:
			result.data.directory = true
			result.data.source_path = source_path
		return result
	if not FileAccess.file_exists(source_path):
		return _failure("FILE_NOT_FOUND", "待上传文件不存在")
	if _is_link(source_path):
		return _failure("SYMLINK_REJECTED", "不能上传符号链接")
	var result := _read_file(source_path, cancelled, in_memory_limit)
	if not result.ok:
		return result
	result.data.directory = false
	result.data.source_path = source_path
	if source_path.get_extension().to_lower() == "zip" or _looks_like_zip(result.data.bytes):
		var checked := inspect_archive(source_path)
		if not checked.ok:
			return checked
	return result


static func remove_tree(path: String) -> void:
	if DirAccess.dir_exists_absolute(path):
		if _is_link(path):
			DirAccess.remove_absolute(path)
			return
		var directory := DirAccess.open(path)
		if directory != null:
			directory.list_dir_begin()
			while true:
				var name := directory.get_next()
				if name.is_empty():
					break
				if name == "." or name == "..":
					continue
				var child := path.path_join(name)
				if directory.current_is_dir() and not _is_link(child):
					remove_tree(child)
				else:
					DirAccess.remove_absolute(child)
			directory.list_dir_end()
		DirAccess.remove_absolute(path)
	elif FileAccess.file_exists(path):
		DirAccess.remove_absolute(path)


static func _append_directory(packer: ZIPPacker, root: String, relative: String, cancelled: Callable, state: Dictionary) -> Dictionary:
	if _is_cancelled(cancelled):
		return _failure("CANCELLED", "操作已取消")
	var full := root if relative.is_empty() else root.path_join(relative)
	if _is_link(full):
		return _failure("SYMLINK_REJECTED", "目录包不能包含符号链接或目录联接")
	var directory := DirAccess.open(full)
	if directory == null:
		return _failure("IO_ERROR", "无法读取目录")
	var names: Array[String] = []
	directory.list_dir_begin()
	while true:
		var name := directory.get_next()
		if name.is_empty():
			break
		if name == "." or name == "..":
			continue
		names.append(name)
	directory.list_dir_end()
	names.sort()
	for name in names:
		if _is_cancelled(cancelled):
			return _failure("CANCELLED", "操作已取消")
		var child_relative := relative.path_join(name) if not relative.is_empty() else name
		var child_full := root.path_join(child_relative)
		if _is_link(child_full):
			return _failure("SYMLINK_REJECTED", "目录包不能包含符号链接或目录联接")
		if DirAccess.dir_exists_absolute(child_full):
			packer.add_directory(child_relative + "/")
			var nested := _append_directory(packer, root, child_relative, cancelled, state)
			if not nested.ok:
				return nested
			continue
		if not FileAccess.file_exists(child_full):
			return _failure("SPECIAL_FILE_REJECTED", "目录包只能包含普通文件和目录")
		var source := FileAccess.open(child_full, FileAccess.READ)
		if source == null:
			return _failure("IO_ERROR", "无法读取目录文件")
		var size := source.get_length()
		state.entries += 1
		state.expanded += size
		if state.entries > MAX_ARCHIVE_ENTRIES:
			source.close()
			return _failure("TOO_MANY_ENTRIES", "目录包超过 4096 项上限")
		if state.expanded > MAX_EXPANDED_BYTES:
			source.close()
			return _failure("ARCHIVE_TOO_LARGE", "目录包展开大小超过 2 GiB 上限")
		var started := packer.start_file(child_relative)
		if started != OK:
			source.close()
			return _failure("ARCHIVE_WRITE_FAILED", error_string(started))
		while source.get_position() < size:
			if _is_cancelled(cancelled):
				source.close()
				packer.close_file()
				return _failure("CANCELLED", "操作已取消")
			var chunk := source.get_buffer(mini(CHUNK_SIZE, size - source.get_position()))
			if chunk.is_empty():
				break
			packer.write_file(chunk)
		source.close()
		var closed := packer.close_file()
		if closed != OK:
			return _failure("ARCHIVE_WRITE_FAILED", error_string(closed))
	return _ok({})


static func _safe_parts(name: String, is_dir: bool):
	if name.is_empty() or name.contains("\\") or name.begins_with("/"):
		return null
	if name.to_utf8_buffer().has(0):
		return null
	if name.contains(":"):
		return null
	var trimmed := name.trim_suffix("/") if is_dir else name
	if trimmed.is_empty():
		return null
	var parts := trimmed.split("/")
	for part in parts:
		if part.is_empty() or part == "." or part == "..":
			return null
		if part.ends_with(" ") or part.ends_with("."):
			return null
		if RESERVED_NAMES.has(part.split(".")[0].to_upper()):
			return null
	return parts


static func _read_file(path: String, cancelled: Callable, in_memory_limit: int) -> Dictionary:
	var file := FileAccess.open(path, FileAccess.READ)
	if file == null:
		return _failure("IO_ERROR", "无法读取上传文件")
	var size := file.get_length()
	if size > MAX_UPLOAD_BYTES:
		file.close()
		return _failure("UPLOAD_TOO_LARGE", "上传大小超过 1 GiB 上限")
	if size > in_memory_limit:
		file.close()
		return _failure("STREAMING_UPLOAD_UNSUPPORTED", "当前 Godot 客户端只支持内存上传，超过限制的文件需要流式上传")
	var bytes := PackedByteArray()
	while file.get_position() < size:
		if _is_cancelled(cancelled):
			file.close()
			return _failure("CANCELLED", "操作已取消")
		var chunk := file.get_buffer(mini(CHUNK_SIZE, size - file.get_position()))
		if chunk.is_empty():
			break
		bytes.append_array(chunk)
	file.close()
	return _ok({"bytes": bytes, "size": bytes.size(), "path": path})


static func _looks_like_zip(bytes: PackedByteArray) -> bool:
	return bytes.size() >= 4 and bytes[0] == 0x50 and bytes[1] == 0x4B and bytes[2] == 0x03 and bytes[3] == 0x04


static func _inside(root: String, candidate: String) -> bool:
	var base := root.replace("\\", "/").trim_suffix("/")
	var value := candidate.replace("\\", "/")
	var simplified := value.simplify_path()
	return simplified == base or simplified.begins_with(base + "/")


static func _is_link(path: String) -> bool:
	var parent := path.get_base_dir()
	var name := path.get_file()
	if parent.is_empty() or name.is_empty():
		return false
	var directory := DirAccess.open(parent)
	return directory != null and directory.is_link(name)


static func _is_cancelled(cancelled: Callable) -> bool:
	return cancelled.is_valid() and bool(cancelled.call())


static func _temporary_path(prefix: String, suffix: String) -> String:
	return OS.get_temp_dir().path_join(prefix + str(Time.get_ticks_usec()) + "-" + str(randi()) + suffix)


static func _remove_file(path: String) -> void:
	if not path.is_empty() and FileAccess.file_exists(path):
		DirAccess.remove_absolute(path)


static func _ok(data: Dictionary = {}) -> Dictionary:
	return {"ok": true, "code": "OK", "detail": "", "data": data}


static func _failure(code: String, detail: String = "", data: Dictionary = {}) -> Dictionary:
	return {"ok": false, "code": code, "detail": detail, "data": data}
