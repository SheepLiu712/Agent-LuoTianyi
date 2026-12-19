extends RefCounted
## Python 历史图片导入器：把 Python 客户端 `temp/images/<uuid>.<ext>` 复制成
## 当前账号的 `<sha256(uuid)>.image`。源文件只读，已有缓存不覆盖。

const AtomicFileWriter = preload("res://src/storage/atomic_file_writer.gd")
const Locator = preload("res://src/storage/python_client_locator.gd")
const Decoder = preload("res://src/storage/history_image_decoder.gd")
const MediaImportStatus = preload("res://src/storage/media_import_status.gd")

const CACHE_EXTENSION := ".image"
const TEMP_SUFFIX := ".import.tmp"


static func import_file(cache_directory: String, id: String, source: String) -> Dictionary:
	if cache_directory.is_empty() or not Locator.is_uuid(id):
		return _result(MediaImportStatus.Status.FAILED, MediaImportStatus.CODE_INVALID_INPUT)
	var target := cache_directory.path_join(id.sha256_text() + CACHE_EXTENSION)
	if FileAccess.file_exists(target):
		return _result(MediaImportStatus.Status.SKIPPED, MediaImportStatus.CODE_ALREADY_CACHED)
	var bytes := _read(source)
	if bytes.is_empty():
		return _result(MediaImportStatus.Status.FAILED, MediaImportStatus.CODE_SOURCE_UNREADABLE)
	# 校验必须整图解码，随后仍写原始字节；这里的双份内存是有意为之。
	if Decoder.decode(bytes) == null:
		return _result(MediaImportStatus.Status.FAILED, MediaImportStatus.CODE_UNSUPPORTED_IMAGE)
	if not _write(target, bytes):
		return _result(
			MediaImportStatus.Status.FAILED, MediaImportStatus.CODE_CACHE_WRITE_FAILED
		)
	return _result(MediaImportStatus.Status.IMPORTED, MediaImportStatus.CODE_OK)


static func has_entry(cache_directory: String, id: String) -> bool:
	if cache_directory.is_empty() or not Locator.is_uuid(id):
		return false
	return FileAccess.file_exists(
		cache_directory.path_join(id.sha256_text() + CACHE_EXTENSION)
	)


static func _read(path: String) -> PackedByteArray:
	var file := FileAccess.open(path, FileAccess.READ)
	if file == null:
		return PackedByteArray()
	var length := file.get_length()
	if length <= 0 or length > Decoder.MAX_BYTES:
		file.close()
		return PackedByteArray()
	var bytes := file.get_buffer(length)
	file.close()
	return bytes


static func _write(target: String, bytes: PackedByteArray) -> bool:
	return AtomicFileWriter.write_bytes(target, bytes, TEMP_SUFFIX) == OK


static func _result(status: int, code: String) -> Dictionary:
	return {"status": MediaImportStatus.to_text(status), "code": code}
