extends RefCounted
## 聊天与记忆迁移的受限文件读写：不依赖 shell 解压，也不信任 ZIP 目录声明。

const TransferFileAccess = preload("res://src/storage/transfer_file_access.gd")

const PART_DIR_SUFFIX := ".part-dir"
const BACKUP_SUFFIX := ".bak"
const MAX_UPLOAD_BYTES := 1024 * 1024 * 1024
const MAX_EXPANDED_BYTES := 2 * 1024 * 1024 * 1024
const MAX_ENTRY_BYTES := 256 * 1024 * 1024
const MAX_ARCHIVE_ENTRIES := 4096
const MAX_IN_MEMORY_UPLOAD_BYTES := 64 * 1024 * 1024
const CHUNK_SIZE := 64 * 1024

const EOCD_SIGNATURE := 0x06054b50
const CENTRAL_SIGNATURE := 0x02014b50
const LOCAL_SIGNATURE := 0x04034b50
const EOCD_MIN_SIZE := 22
const EOCD_COMMENT_MAX := 65535
const EOCD_ENTRIES_OFFSET := 10
const EOCD_SIZE_OFFSET := 12
const EOCD_OFFSET_OFFSET := 16
const EOCD_COMMENT_LENGTH_OFFSET := 20
const CENTRAL_HEADER_SIZE := 46
const CENTRAL_FLAGS_OFFSET := 8
const CENTRAL_METHOD_OFFSET := 10
const CENTRAL_COMPRESSED_OFFSET := 20
const CENTRAL_UNCOMPRESSED_OFFSET := 24
const CENTRAL_NAME_LENGTH_OFFSET := 28
const CENTRAL_EXTRA_LENGTH_OFFSET := 30
const CENTRAL_COMMENT_LENGTH_OFFSET := 32
const CENTRAL_EXTERNAL_ATTR_OFFSET := 38
const CENTRAL_LOCAL_OFFSET := 42
const LOCAL_HEADER_SIZE := 30
const ZIP64_SENTINEL_16 := 0xFFFF
const ZIP64_SENTINEL_32 := 0xFFFFFFFF
const FLAG_ENCRYPTED := 1
const ATTRIBUTE_UNIX_SHIFT := 16
const ATTRIBUTE_MODE_MASK := 0xFFFF
const MODE_TYPE_MASK := 0xF000
const MODE_SYMLINK := 0xA000
const MODE_DIRECTORY := 0x4000
const MODE_REGULAR := 0x8000
const RESERVED_NAMES: Array[String] = [
	"CON", "PRN", "AUX", "NUL",
	"COM1", "COM2", "COM3", "COM4", "COM5", "COM6", "COM7", "COM8", "COM9",
	"LPT1", "LPT2", "LPT3", "LPT4", "LPT5", "LPT6", "LPT7", "LPT8", "LPT9",
]

const CODE_OK := "OK"
const CODE_FILE_NOT_FOUND := "FILE_NOT_FOUND"
const CODE_SYMLINK_REJECTED := "SYMLINK_REJECTED"
const CODE_INVALID_INPUT := "INVALID_INPUT"
const CODE_IO_ERROR := "IO_ERROR"
const CODE_ARCHIVE_OPEN_FAILED := "ARCHIVE_OPEN_FAILED"
const CODE_ARCHIVE_WRITE_FAILED := "ARCHIVE_WRITE_FAILED"
const CODE_UPLOAD_TOO_LARGE := "UPLOAD_TOO_LARGE"
const CODE_INVALID_ARCHIVE := "INVALID_ARCHIVE"
const CODE_ZIP64_UNSUPPORTED := "ZIP64_UNSUPPORTED"
const CODE_TOO_MANY_ENTRIES := "TOO_MANY_ENTRIES"
const CODE_ENCRYPTED_ARCHIVE := "ENCRYPTED_ARCHIVE"
const CODE_UNSUPPORTED_COMPRESSION := "UNSUPPORTED_COMPRESSION"
const CODE_SPECIAL_FILE_REJECTED := "SPECIAL_FILE_REJECTED"
const CODE_UNSAFE_PATH := "UNSAFE_PATH"
const CODE_DUPLICATE_PATH := "DUPLICATE_PATH"
const CODE_ARCHIVE_TOO_LARGE := "ARCHIVE_TOO_LARGE"
const CODE_ENTRY_TOO_LARGE := "ENTRY_TOO_LARGE"
const CODE_PATH_CONFLICT := "PATH_CONFLICT"
const CODE_DESTINATION_EXISTS := "DESTINATION_EXISTS"
const CODE_ARCHIVE_SIZE_MISMATCH := "ARCHIVE_SIZE_MISMATCH"
const CODE_DOWNLOAD_INCOMPLETE := "DOWNLOAD_INCOMPLETE"
const CODE_RENAME_FAILED := "RENAME_FAILED"
const CODE_PARENT_MISSING := "PARENT_MISSING"
const CODE_STREAMING_UPLOAD_UNSUPPORTED := "STREAMING_UPLOAD_UNSUPPORTED"
const CODE_CANCELLED := "CANCELLED"

const SYMLINK_REJECTED_DETAIL := "目录包不能包含符号链接或目录联接"


static func create_directory_archive(
	root: String, output: String, cancelled: Callable = Callable()
) -> Dictionary:
	if not DirAccess.dir_exists_absolute(root):
		return _failure(CODE_FILE_NOT_FOUND, "目录不存在")
	if _is_link(root):
		return _failure(CODE_SYMLINK_REJECTED, SYMLINK_REJECTED_DETAIL)
	if output.is_empty():
		return _failure(CODE_INVALID_INPUT, "输出路径为空")
	if _inside(root, output):
		return _failure(CODE_INVALID_INPUT, "输出 ZIP 不能位于待打包目录内")
	var parent := output.get_base_dir()
	if not parent.is_empty() and DirAccess.make_dir_recursive_absolute(parent) != OK:
		return _failure(CODE_IO_ERROR, "无法创建输出目录")
	_remove_file(output)
	var packer := ZIPPacker.new()
	var opened := packer.open(output)
	if opened != OK:
		return _failure(CODE_ARCHIVE_OPEN_FAILED, error_string(opened))
	var state := {"entries": 0, "expanded": 0}
	var result := _append_directory(packer, root, "", cancelled, state)
	if not bool(result.get("ok", false)):
		packer.close()
		_remove_file(output)
		return result
	var closed := packer.close()
	if closed != OK:
		_remove_file(output)
		return _failure(CODE_ARCHIVE_WRITE_FAILED, error_string(closed))
	var archive := FileAccess.open(output, FileAccess.READ)
	if archive == null:
		_remove_file(output)
		return _failure(CODE_IO_ERROR, "无法读取刚生成的 ZIP")
	var size := archive.get_length()
	archive.close()
	if size > MAX_UPLOAD_BYTES:
		_remove_file(output)
		return _failure(CODE_UPLOAD_TOO_LARGE, "上传大小超过 1 GiB 上限")
	var checked := inspect_archive(output)
	if not bool(checked.get("ok", false)):
		_remove_file(output)
		return checked
	var checked_data: Dictionary = checked.get("data", {})
	return _ok({
		"path": output,
		"size": size,
		"entries": int(checked_data.get("entries", 0)),
		"expanded_size": int(checked_data.get("expanded_size", 0)),
	})


static func inspect_archive(zip_path: String) -> Dictionary:
	var file := FileAccess.open(zip_path, FileAccess.READ)
	if file == null:
		return _failure(CODE_FILE_NOT_FOUND, "ZIP 不存在")
	var length := file.get_length()
	if length < EOCD_MIN_SIZE:
		return _archive_failure(file, CODE_INVALID_ARCHIVE, "ZIP 结构无效")
	var eocd := _read_eocd(file, length)
	if not bool(eocd.get("ok", false)):
		return _archive_failure(file, str(eocd.get("code", "")), str(eocd.get("detail", "")))
	var directory := _read_archive_directory(eocd["tail"], int(eocd["offset"]), length)
	if not bool(directory.get("ok", false)):
		return _archive_failure(
			file, str(directory.get("code", "")), str(directory.get("detail", ""))
		)
	var entries: Array[Dictionary] = []
	var seen := {}
	var expanded := 0
	file.seek(int(directory["offset"]))
	for _index in int(directory["entries"]):
		var checked := _inspect_central_entry(file, length, seen)
		if not bool(checked.get("ok", false)):
			return _archive_failure(
				file, str(checked.get("code", "")), str(checked.get("detail", ""))
			)
		var entry: Dictionary = checked.get("entry", {})
		entries.append(entry)
		expanded += int(entry.get("size", 0))
		if expanded > MAX_EXPANDED_BYTES:
			return _archive_failure(
				file, CODE_ARCHIVE_TOO_LARGE, "ZIP 展开大小超过 2 GiB 上限"
			)
	file.close()
	var conflict := _archive_path_conflict(entries, seen)
	if not conflict.is_empty():
		return conflict
	return _ok({
		"entries": entries.size(),
		"expanded_size": expanded,
		"list": entries,
	})


static func _archive_failure(file: FileAccess, code: String, detail: String) -> Dictionary:
	file.close()
	return _failure(code, detail)


static func _read_eocd(file: FileAccess, length: int) -> Dictionary:
	var tail_size := mini(length, EOCD_MIN_SIZE + EOCD_COMMENT_MAX)
	file.seek(length - tail_size)
	var tail := file.get_buffer(tail_size)
	var eocd := -1
	var cursor := tail.size() - EOCD_MIN_SIZE
	while cursor >= 0:
		if tail.decode_u32(cursor) == EOCD_SIGNATURE:
			var comment_length := tail.decode_u16(
				cursor + EOCD_COMMENT_LENGTH_OFFSET
			)
			if cursor + EOCD_MIN_SIZE + comment_length <= tail.size():
				eocd = cursor
				break
		cursor -= 1
	if eocd < 0:
		return _failure(CODE_INVALID_ARCHIVE, "ZIP 结束记录缺失")
	return {"ok": true, "tail": tail, "offset": eocd}


static func _read_archive_directory(tail: PackedByteArray, eocd: int, length: int) -> Dictionary:
	var total_entries := tail.decode_u16(eocd + EOCD_ENTRIES_OFFSET)
	var central_size := tail.decode_u32(eocd + EOCD_SIZE_OFFSET)
	var central_offset := tail.decode_u32(eocd + EOCD_OFFSET_OFFSET)
	if _uses_zip64(total_entries, central_size, central_offset):
		return _failure(CODE_ZIP64_UNSUPPORTED, "不支持 ZIP64 迁移包")
	if total_entries > MAX_ARCHIVE_ENTRIES:
		return _failure(
			CODE_TOO_MANY_ENTRIES, "ZIP 条目超过 4096 项上限"
		)
	if central_offset + central_size > length:
		return _failure(CODE_INVALID_ARCHIVE, "ZIP 中央目录越界")
	return {"ok": true, "entries": total_entries, "offset": central_offset}


static func _uses_zip64(
	total_entries: int, central_size: int, central_offset: int
) -> bool:
	return (
		total_entries == ZIP64_SENTINEL_16
		or central_size == ZIP64_SENTINEL_32
		or central_offset == ZIP64_SENTINEL_32
	)


static func _inspect_central_entry(
	file: FileAccess, length: int, seen: Dictionary
) -> Dictionary:
	if file.get_position() + CENTRAL_HEADER_SIZE > length:
		return _failure(CODE_INVALID_ARCHIVE, "ZIP 中央目录被截断")
	var header := file.get_buffer(CENTRAL_HEADER_SIZE)
	if (
		header.size() != CENTRAL_HEADER_SIZE
		or header.decode_u32(0) != CENTRAL_SIGNATURE
	):
		return _failure(CODE_INVALID_ARCHIVE, "ZIP 中央目录签名无效")
	var flags := header.decode_u16(CENTRAL_FLAGS_OFFSET)
	var method := header.decode_u16(CENTRAL_METHOD_OFFSET)
	var compressed_size := header.decode_u32(CENTRAL_COMPRESSED_OFFSET)
	var uncompressed_size := header.decode_u32(CENTRAL_UNCOMPRESSED_OFFSET)
	var name_length := header.decode_u16(CENTRAL_NAME_LENGTH_OFFSET)
	var extra_length := header.decode_u16(CENTRAL_EXTRA_LENGTH_OFFSET)
	var comment_length := header.decode_u16(CENTRAL_COMMENT_LENGTH_OFFSET)
	var external_attr := header.decode_u32(CENTRAL_EXTERNAL_ATTR_OFFSET)
	var local_offset := header.decode_u32(CENTRAL_LOCAL_OFFSET)
	var name_bytes := file.get_buffer(name_length)
	if name_bytes.size() != name_length:
		return _failure(CODE_INVALID_ARCHIVE, "ZIP 文件名被截断")
	var name := name_bytes.get_string_from_utf8()
	var next_position := file.get_position() + extra_length + comment_length
	if next_position > length:
		return _failure(CODE_INVALID_ARCHIVE, "ZIP 扩展字段越界")
	var local := _read_local_header(file, local_offset, length, next_position)
	if not bool(local.get("ok", false)):
		return local
	var mode := (external_attr >> ATTRIBUTE_UNIX_SHIFT) & ATTRIBUTE_MODE_MASK
	var kind := mode & MODE_TYPE_MASK
	var is_dir := name.ends_with("/") or kind == MODE_DIRECTORY
	var type_failure := _entry_type_failure(flags, method, kind, name)
	if not type_failure.is_empty():
		return type_failure
	var checked_name := _validated_archive_name(name, is_dir, seen, uncompressed_size)
	if not bool(checked_name.get("ok", false)):
		return checked_name
	return {
		"ok": true,
		"entry": {
			"name": str(checked_name["name"]),
			"parts": checked_name["parts"],
			"is_dir": is_dir,
			"size": uncompressed_size,
			"compressed_size": compressed_size,
		}
	}


static func _read_local_header(
	file: FileAccess, local_offset: int, length: int, next_position: int
) -> Dictionary:
	if local_offset + LOCAL_HEADER_SIZE > length:
		return _failure(CODE_INVALID_ARCHIVE, "ZIP 本地头越界")
	file.seek(local_offset)
	var local_header := file.get_buffer(LOCAL_HEADER_SIZE)
	file.seek(next_position)
	if (
		local_header.size() != LOCAL_HEADER_SIZE
		or local_header.decode_u32(0) != LOCAL_SIGNATURE
	):
		return _failure(CODE_INVALID_ARCHIVE, "ZIP 本地头签名无效")
	return {"ok": true}


static func _entry_type_failure(
	flags: int, method: int, kind: int, name: String
) -> Dictionary:
	if flags & FLAG_ENCRYPTED:
		return _failure(CODE_ENCRYPTED_ARCHIVE, "不支持加密 ZIP")
	if method != 0 and method != 8:
		return _failure(CODE_UNSUPPORTED_COMPRESSION, "ZIP 压缩方式不受支持")
	if kind == MODE_SYMLINK:
		return _failure(CODE_SYMLINK_REJECTED, "ZIP 不能包含符号链接")
	if kind != 0 and kind != MODE_DIRECTORY and kind != MODE_REGULAR:
		return _failure(CODE_SPECIAL_FILE_REJECTED, "ZIP 不能包含特殊文件")
	if name.ends_with("/") and kind == MODE_REGULAR:
		return _failure(CODE_INVALID_ARCHIVE, "ZIP 文件类型与名称冲突")
	return {}


static func _validated_archive_name(
	name: String, is_dir: bool, seen: Dictionary, uncompressed_size: int
) -> Dictionary:
	var raw_parts: Variant = _safe_parts(name, is_dir)
	if raw_parts == null:
		return _failure(CODE_UNSAFE_PATH, "ZIP 包含不安全的路径")
	var parts: Array[String] = []
	parts.assign(raw_parts)
	var key: String = "/".join(parts).to_lower()
	if seen.has(key):
		return _failure(CODE_DUPLICATE_PATH, "ZIP 包含重复路径")
	seen[key] = is_dir
	if not is_dir and uncompressed_size > MAX_ENTRY_BYTES:
		return _failure(
			CODE_ENTRY_TOO_LARGE, "ZIP 单条展开大小超过 256 MiB 上限"
		)
	return {"ok": true, "parts": parts, "name": "/".join(parts)}


static func _archive_path_conflict(
	entries: Array[Dictionary], seen: Dictionary
) -> Dictionary:
	for entry in entries:
		var parts: Array = entry.get("parts", [])
		for depth in range(1, parts.size()):
			var prefix: String = "/".join(parts.slice(0, depth)).to_lower()
			if seen.has(prefix) and not bool(seen[prefix]):
				return _failure(CODE_PATH_CONFLICT, "ZIP 包含文件与目录冲突")
	return {}


static func unpack_archive(
	zip_path: String, destination: String, cancelled: Callable = Callable()
) -> Dictionary:
	if not FileAccess.file_exists(zip_path):
		return _failure(CODE_FILE_NOT_FOUND, "ZIP 不存在")
	if (
		DirAccess.dir_exists_absolute(destination)
		or FileAccess.file_exists(destination)
	):
		return _failure(
			CODE_DESTINATION_EXISTS, "目录包的目标已存在，请选择新的目录名"
		)
	var checked := inspect_archive(zip_path)
	if not bool(checked.get("ok", false)):
		return checked
	var checked_data: Dictionary = checked.get("data", {})
	var list: Array = checked_data.get("list", [])
	var reader := ZIPReader.new()
	var opened := reader.open(zip_path)
	if opened != OK:
		return _failure(CODE_ARCHIVE_OPEN_FAILED, error_string(opened))
	var created := DirAccess.make_dir_recursive_absolute(destination)
	if created != OK:
		reader.close()
		return _failure(CODE_IO_ERROR, "无法创建解包目录")
	var total := 0
	for entry: Dictionary in list:
		if _is_cancelled(cancelled):
			return _unpack_failure(reader, destination, CODE_CANCELLED, "操作已取消")
		var unpacked := _unpack_entry(reader, destination, entry)
		if not bool(unpacked.get("ok", false)):
			return _unpack_failure(
				reader,
				destination,
				str(unpacked.get("code", "")),
				str(unpacked.get("detail", "")),
			)
		total += int(unpacked.get("bytes", 0))
		if total > MAX_EXPANDED_BYTES:
			return _unpack_failure(
				reader,
				destination,
				CODE_ARCHIVE_TOO_LARGE,
				"ZIP 展开大小超过 2 GiB 上限",
			)
	reader.close()
	return _ok({
		"path": destination,
		"entries": int(checked_data.get("entries", 0)),
		"expanded_size": total,
	})


static func _unpack_failure(
	reader: ZIPReader, destination: String, code: String, detail: String
) -> Dictionary:
	reader.close()
	remove_tree(destination)
	return _failure(code, detail)


static func _unpack_entry(
	reader: ZIPReader, destination: String, entry: Dictionary
) -> Dictionary:
	var name := str(entry.get("name", ""))
	var target := destination.path_join(name)
	if not _inside(destination, target):
		return _failure(CODE_UNSAFE_PATH, "ZIP 目标路径越界")
	if bool(entry.get("is_dir", false)):
		if DirAccess.make_dir_recursive_absolute(target) != OK:
			return _failure(CODE_IO_ERROR, "无法创建子目录")
		return {"ok": true, "bytes": 0}
	var declared_size := int(entry.get("size", 0))
	if declared_size > MAX_ENTRY_BYTES:
		return _failure(
			CODE_ENTRY_TOO_LARGE, "ZIP 单条展开大小超过 256 MiB 上限"
		)
	if DirAccess.make_dir_recursive_absolute(target.get_base_dir()) != OK:
		return _failure(CODE_IO_ERROR, "无法创建父目录")
	var bytes := reader.read_file(name)
	if bytes.size() != declared_size:
		return _failure(
			CODE_ARCHIVE_SIZE_MISMATCH,
			"ZIP 实际展开大小与声明不一致",
		)
	var output := FileAccess.open(target, FileAccess.WRITE)
	if output == null:
		return _failure(CODE_IO_ERROR, "无法写入解包文件")
	output.store_buffer(bytes)
	output.flush()
	var error := output.get_error()
	output.close()
	if error != OK:
		return _failure(CODE_IO_ERROR, "解包文件写入失败")
	return {"ok": true, "bytes": bytes.size()}


static func commit_download(
	part_path: String,
	destination: String,
	directory: bool,
	cancelled: Callable = Callable()
) -> Dictionary:
	if not FileAccess.file_exists(part_path):
		return _failure(CODE_DOWNLOAD_INCOMPLETE, "下载临时文件不存在")
	if destination.is_empty():
		_remove_file(part_path)
		return _failure(CODE_INVALID_INPUT, "目标路径为空")
	var destination_exists := (
		DirAccess.dir_exists_absolute(destination)
		or FileAccess.file_exists(destination)
	)
	if destination_exists and directory:
		_remove_file(part_path)
		return _failure(
			CODE_DESTINATION_EXISTS,
			"目录包的目标已存在，请选择新的目录名",
		)
	if destination_exists and DirAccess.dir_exists_absolute(destination):
		_remove_file(part_path)
		return _failure(CODE_DESTINATION_EXISTS, "目标目录无法替换")
	if directory:
		return _commit_directory(part_path, destination, cancelled)
	return _commit_file(part_path, destination, destination_exists, cancelled)


static func _commit_directory(
	part_path: String, destination: String, cancelled: Callable
) -> Dictionary:
	var staging := TransferFileAccess.allocate_sibling_temp_path(
		destination, PART_DIR_SUFFIX
	)
	if staging.is_empty():
		_remove_file(part_path)
		return _failure(CODE_IO_ERROR, "无法生成唯一的临时解压目录")
	var unpacked := unpack_archive(part_path, staging, cancelled)
	if not bool(unpacked.get("ok", false)):
		remove_tree(staging)
		_remove_file(part_path)
		return unpacked
	if _is_cancelled(cancelled):
		remove_tree(staging)
		_remove_file(part_path)
		return _failure(CODE_CANCELLED, "操作已取消")
	var renamed := DirAccess.rename_absolute(staging, destination)
	if renamed != OK:
		remove_tree(staging)
		_remove_file(part_path)
		return _failure(CODE_RENAME_FAILED, error_string(renamed))
	_remove_file(part_path)
	var unpacked_data: Dictionary = unpacked.get("data", {})
	return _ok({
		"path": destination,
		"entries": int(unpacked_data.get("entries", 0)),
		"expanded_size": int(unpacked_data.get("expanded_size", 0)),
	})


static func _commit_file(
	part_path: String, destination: String, destination_exists: bool, cancelled: Callable
) -> Dictionary:
	var parent := destination.get_base_dir()
	if parent.is_empty() or not DirAccess.dir_exists_absolute(parent):
		_remove_file(part_path)
		return _failure(CODE_PARENT_MISSING, "保存位置不存在")
	if _is_cancelled(cancelled):
		_remove_file(part_path)
		return _failure(CODE_CANCELLED, "操作已取消")
	if destination_exists:
		var backup := TransferFileAccess.allocate_sibling_temp_path(
			destination, BACKUP_SUFFIX
		)
		if backup.is_empty():
			_remove_file(part_path)
			return _failure(CODE_IO_ERROR, "无法生成唯一的备份临时文件")
		if DirAccess.rename_absolute(destination, backup) != OK:
			_remove_file(part_path)
			return _failure(CODE_DESTINATION_EXISTS, "目标文件无法替换")
		var replaced := DirAccess.rename_absolute(part_path, destination)
		if replaced != OK:
			DirAccess.rename_absolute(backup, destination)
			_remove_file(part_path)
			return _failure(CODE_RENAME_FAILED, error_string(replaced))
		_remove_file(backup)
	else:
		var renamed := DirAccess.rename_absolute(part_path, destination)
		if renamed != OK:
			_remove_file(part_path)
			return _failure(CODE_RENAME_FAILED, error_string(renamed))
	var published := FileAccess.open(destination, FileAccess.READ)
	if published == null:
		return _failure(CODE_IO_ERROR, "无法读取已发布文件")
	var size := published.get_length()
	published.close()
	return _ok({"path": destination, "size": size})


static func read_upload(
	source_path: String,
	cancelled: Callable = Callable(),
	in_memory_limit: int = MAX_IN_MEMORY_UPLOAD_BYTES
) -> Dictionary:
	if DirAccess.dir_exists_absolute(source_path):
		if _is_link(source_path):
			return _failure(CODE_SYMLINK_REJECTED, SYMLINK_REJECTED_DETAIL)
		var temporary := _temporary_path("agentluo-upload-", ".zip")
		var archived := create_directory_archive(source_path, temporary, cancelled)
		if not bool(archived.get("ok", false)):
			_remove_file(temporary)
			return archived
		var result := _read_file(temporary, cancelled, in_memory_limit)
		_remove_file(temporary)
		if bool(result.get("ok", false)):
			var data: Dictionary = result.get("data", {})
			data["directory"] = true
			data["source_path"] = source_path
			result["data"] = data
		return result
	if not FileAccess.file_exists(source_path):
		return _failure(CODE_FILE_NOT_FOUND, "待上传文件不存在")
	if _is_link(source_path):
		return _failure(CODE_SYMLINK_REJECTED, "不能上传符号链接")
	var result := _read_file(source_path, cancelled, in_memory_limit)
	if not bool(result.get("ok", false)):
		return result
	var data: Dictionary = result.get("data", {})
	data["directory"] = false
	data["source_path"] = source_path
	result["data"] = data
	var bytes: PackedByteArray = data.get("bytes", PackedByteArray())
	if source_path.get_extension().to_lower() == "zip" or _looks_like_zip(bytes):
		var checked := inspect_archive(source_path)
		if not bool(checked.get("ok", false)):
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


static func _append_directory(
	packer: ZIPPacker,
	root: String,
	relative: String,
	cancelled: Callable,
	state: Dictionary
) -> Dictionary:
	if _is_cancelled(cancelled):
		return _failure(CODE_CANCELLED, "操作已取消")
	var full := root if relative.is_empty() else root.path_join(relative)
	if _is_link(full):
		return _failure(CODE_SYMLINK_REJECTED, SYMLINK_REJECTED_DETAIL)
	var directory := DirAccess.open(full)
	if directory == null:
		return _failure(CODE_IO_ERROR, "无法读取目录")
	for name in _directory_names(directory):
		var added := _append_child(packer, root, relative, name, cancelled, state)
		if not bool(added.get("ok", false)):
			return added
	return _ok({})


static func _directory_names(directory: DirAccess) -> Array[String]:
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
	return names


static func _append_child(
	packer: ZIPPacker,
	root: String,
	relative: String,
	name: String,
	cancelled: Callable,
	state: Dictionary
) -> Dictionary:
	if _is_cancelled(cancelled):
		return _failure(CODE_CANCELLED, "操作已取消")
	var child_relative := relative.path_join(name) if not relative.is_empty() else name
	var child_full := root.path_join(child_relative)
	if _is_link(child_full):
		return _failure(CODE_SYMLINK_REJECTED, SYMLINK_REJECTED_DETAIL)
	if DirAccess.dir_exists_absolute(child_full):
		var added := packer.add_directory(child_relative + "/")
		if added != OK:
			return _failure(CODE_ARCHIVE_WRITE_FAILED, error_string(added))
		return _append_directory(packer, root, child_relative, cancelled, state)
	if not FileAccess.file_exists(child_full):
		return _failure(
			CODE_SPECIAL_FILE_REJECTED, "目录包只能包含普通文件和目录"
		)
	return _append_file(packer, child_full, child_relative, cancelled, state)


static func _append_file(
	packer: ZIPPacker,
	source_path: String,
	entry_name: String,
	cancelled: Callable,
	state: Dictionary
) -> Dictionary:
	var source := FileAccess.open(source_path, FileAccess.READ)
	if source == null:
		return _failure(CODE_IO_ERROR, "无法读取目录文件")
	var size := source.get_length()
	var entries := int(state.get("entries", 0)) + 1
	var expanded := int(state.get("expanded", 0)) + size
	state["entries"] = entries
	state["expanded"] = expanded
	if entries > MAX_ARCHIVE_ENTRIES:
		source.close()
		return _failure(CODE_TOO_MANY_ENTRIES, "目录包超过 4096 项上限")
	if expanded > MAX_EXPANDED_BYTES:
		source.close()
		return _failure(
			CODE_ARCHIVE_TOO_LARGE, "目录包展开大小超过 2 GiB 上限"
		)
	var started := packer.start_file(entry_name)
	if started != OK:
		source.close()
		return _failure(
			CODE_ARCHIVE_WRITE_FAILED, error_string(started)
		)
	while source.get_position() < size:
		if _is_cancelled(cancelled):
			source.close()
			packer.close_file()
			return _failure(CODE_CANCELLED, "操作已取消")
		var chunk := source.get_buffer(
			mini(CHUNK_SIZE, size - source.get_position())
		)
		if chunk.is_empty():
			break
		var written := packer.write_file(chunk)
		if written != OK:
			source.close()
			packer.close_file()
			return _failure(
				CODE_ARCHIVE_WRITE_FAILED, error_string(written)
			)
	source.close()
	var closed := packer.close_file()
	if closed != OK:
		return _failure(
			CODE_ARCHIVE_WRITE_FAILED, error_string(closed)
		)
	return _ok({})


# 返回 Array[String]；不合法时返回 null。
static func _safe_parts(name: String, is_dir: bool) -> Variant:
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


static func _read_file(
	path: String, cancelled: Callable, in_memory_limit: int
) -> Dictionary:
	var file := FileAccess.open(path, FileAccess.READ)
	if file == null:
		return _failure(CODE_IO_ERROR, "无法读取上传文件")
	var size := file.get_length()
	if size > MAX_UPLOAD_BYTES:
		file.close()
		return _failure(CODE_UPLOAD_TOO_LARGE, "上传大小超过 1 GiB 上限")
	if size > in_memory_limit:
		file.close()
		return _failure(
			CODE_STREAMING_UPLOAD_UNSUPPORTED,
			"当前 Godot 客户端只支持内存上传，超过限制的文件需要流式上传",
		)
	var bytes := PackedByteArray()
	while file.get_position() < size:
		if _is_cancelled(cancelled):
			file.close()
			return _failure(CODE_CANCELLED, "操作已取消")
		var chunk := file.get_buffer(
			mini(CHUNK_SIZE, size - file.get_position())
		)
		if chunk.is_empty():
			break
		bytes.append_array(chunk)
	file.close()
	return _ok({"bytes": bytes, "size": bytes.size(), "path": path})


static func _looks_like_zip(bytes: PackedByteArray) -> bool:
	return (
		bytes.size() >= 4
		and bytes[0] == 0x50
		and bytes[1] == 0x4B
		and bytes[2] == 0x03
		and bytes[3] == 0x04
	)


static func _inside(root: String, candidate: String) -> bool:
	if root.is_empty() or candidate.is_empty():
		return false
	var base := ProjectSettings.globalize_path(root).replace("\\", "/")
	var value := ProjectSettings.globalize_path(candidate).replace("\\", "/")
	base = base.simplify_path().trim_suffix("/").to_lower()
	var simplified := value.simplify_path().to_lower()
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
	return OS.get_temp_dir().path_join(
		prefix + str(Time.get_ticks_usec()) + "-" + str(randi()) + suffix
	)


static func _remove_file(path: String) -> void:
	if not path.is_empty() and FileAccess.file_exists(path):
		DirAccess.remove_absolute(path)


static func _ok(data: Dictionary = {}) -> Dictionary:
	return {"ok": true, "code": CODE_OK, "detail": "", "data": data}


static func _failure(
	code: String, detail: String = "", data: Dictionary = {}
) -> Dictionary:
	return {"ok": false, "code": code, "detail": detail, "data": data}
