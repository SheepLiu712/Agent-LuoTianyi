extends SceneTree
const TransferFiles = preload("res://src/storage/transfer_files.gd")

var failures: Array[String] = []
var temp_root := ""


func _initialize() -> void:
	run.call_deferred()


func check(ok: bool, label: String) -> void:
	if not ok:
		failures.append(label)
		print("FAIL: ", label)


func run() -> void:
	temp_root = OS.get_temp_dir().path_join("agentluo-transfer-test-" + str(Time.get_ticks_usec()))
	DirAccess.make_dir_recursive_absolute(temp_root)
	_test_directory_archive()
	_test_atomic_file_publish()
	_test_atomic_directory_publish()
	_test_unsafe_paths()
	_test_duplicate_and_conflict()
	_test_archive_guards()
	_test_cancellation_cleanup()
	_test_upload_limits()
	TransferFiles.remove_tree(temp_root)
	print("Transfer files: ", "PASS" if failures.is_empty() else "FAIL")
	quit(0 if failures.is_empty() else 1)


func _test_directory_archive() -> void:
	var source := temp_root.path_join("source")
	_write_text(source.path_join("a.txt"), "alpha")
	_write_text(source.path_join("nested/b.txt"), "beta")
	DirAccess.make_dir_recursive_absolute(source.path_join("empty"))
	var zip := temp_root.path_join("package.zip")
	var archived := TransferFiles.create_directory_archive(source, zip)
	check(archived.ok, "directory archive is created: " + str(archived.code))
	check(FileAccess.file_exists(zip), "directory archive file exists")
	var inspected := TransferFiles.inspect_archive(zip)
	check(inspected.ok and inspected.data.entries >= 3, "archive entries are readable")
	var target := temp_root.path_join("unpacked")
	var unpacked := TransferFiles.unpack_archive(zip, target)
	check(unpacked.ok, "safe archive unpacks: " + str(unpacked.code))
	check(_read_text(target.path_join("a.txt")) == "alpha", "top-level file keeps content")
	check(_read_text(target.path_join("nested/b.txt")) == "beta", "nested file keeps content")
	check(DirAccess.dir_exists_absolute(target.path_join("empty")), "empty directory is preserved")
	check(not DirAccess.dir_exists_absolute(target + ".part-dir"), "no staging directory is left")


func _test_atomic_file_publish() -> void:
	var part := temp_root.path_join("download.part")
	_write_text(part, "downloaded")
	var destination := temp_root.path_join("download.txt")
	var published := TransferFiles.commit_download(part, destination, false)
	check(published.ok, "part file publishes: " + str(published.code))
	check(_read_text(destination) == "downloaded", "published file keeps bytes")
	check(not FileAccess.file_exists(part), "part file is renamed away")


func _test_atomic_directory_publish() -> void:
	var zip := temp_root.path_join("package.zip")
	var part := temp_root.path_join("directory-download.part")
	_write_bytes(part, FileAccess.get_file_as_bytes(zip))
	var destination := temp_root.path_join("published-dir")
	var published := TransferFiles.commit_download(part, destination, true)
	check(published.ok, "directory package publishes: " + str(published.code))
	check(_read_text(destination.path_join("a.txt")) == "alpha", "published directory keeps files")
	check(not FileAccess.file_exists(part), "directory part file is removed")
	var second := temp_root.path_join("second.part")
	_write_bytes(second, FileAccess.get_file_as_bytes(zip))
	var rejected := TransferFiles.commit_download(second, destination, true)
	check(rejected.code == "DESTINATION_EXISTS", "existing directory target is refused")
	check(not FileAccess.file_exists(second), "refused directory target removes temp file")


func _test_unsafe_paths() -> void:
	var names := ["../escape.txt", "/absolute.txt", "dir\\..\\evil.txt", "C:/evil.txt", "a/../../escape.txt"]
	for name in names:
		var zip := temp_root.path_join("unsafe-" + str(names.find(name)) + ".zip")
		_write_bytes(zip, _zip([{"name": name, "data": "x".to_utf8_buffer()}]))
		var inspected := TransferFiles.inspect_archive(zip)
		check(not inspected.ok and inspected.code == "UNSAFE_PATH", "unsafe path rejected: " + name)
		var target := temp_root.path_join("unsafe-target-" + str(names.find(name)))
		var unpacked := TransferFiles.unpack_archive(zip, target)
		check(not unpacked.ok and not DirAccess.dir_exists_absolute(target), "unsafe archive never unpacks: " + name)
		check(not FileAccess.file_exists(temp_root.path_join("escape.txt")), "unsafe archive does not escape: " + name)


func _test_duplicate_and_conflict() -> void:
	var duplicate := temp_root.path_join("duplicate.zip")
	_write_bytes(duplicate, _zip([
		{"name": "A.txt", "data": "one".to_utf8_buffer()},
		{"name": "a.txt", "data": "two".to_utf8_buffer()},
	]))
	check(TransferFiles.inspect_archive(duplicate).code == "DUPLICATE_PATH", "case-insensitive duplicate path is rejected")
	var conflict := temp_root.path_join("conflict.zip")
	_write_bytes(conflict, _zip([
		{"name": "a", "data": "file".to_utf8_buffer()},
		{"name": "a/b.txt", "data": "nested".to_utf8_buffer()},
	]))
	check(TransferFiles.inspect_archive(conflict).code == "PATH_CONFLICT", "file and directory conflict is rejected")
	var directory_duplicate := temp_root.path_join("directory-duplicate.zip")
	_write_bytes(directory_duplicate, _zip([
		{"name": "dir", "data": "file".to_utf8_buffer()},
		{"name": "dir/", "data": PackedByteArray()},
	]))
	check(TransferFiles.inspect_archive(directory_duplicate).code == "DUPLICATE_PATH", "file and directory name duplicate is rejected")


func _test_archive_guards() -> void:
	var symlink := temp_root.path_join("symlink.zip")
	_write_bytes(symlink, _zip([{"name": "link", "data": "../outside".to_utf8_buffer(), "external_attr": 0xA1FF << 16}]))
	check(TransferFiles.inspect_archive(symlink).code == "SYMLINK_REJECTED", "symbolic link entry is rejected")
	var encrypted := temp_root.path_join("encrypted.zip")
	_write_bytes(encrypted, _zip([{"name": "secret.txt", "data": "x".to_utf8_buffer(), "flags": 1}]))
	check(TransferFiles.inspect_archive(encrypted).code == "ENCRYPTED_ARCHIVE", "encrypted archive is rejected")
	var bomb := temp_root.path_join("bomb.zip")
	_write_bytes(bomb, _zip([{"name": "bomb.bin", "data": "x".to_utf8_buffer(), "uncompressed_size": 3 * 1024 * 1024 * 1024}]))
	check(TransferFiles.inspect_archive(bomb).code == "ARCHIVE_TOO_LARGE", "declared ZIP bomb size is rejected")
	var unsupported := temp_root.path_join("unsupported.zip")
	_write_bytes(unsupported, _zip([{"name": "data.bin", "data": "x".to_utf8_buffer(), "method": 99}]))
	check(TransferFiles.inspect_archive(unsupported).code == "UNSUPPORTED_COMPRESSION", "unsupported compression is rejected")
	var too_many := temp_root.path_join("too-many.zip")
	var entries: Array[Dictionary] = []
	for index in TransferFiles.MAX_ARCHIVE_ENTRIES + 1:
		entries.append({"name": "f%04d.txt" % index, "data": PackedByteArray([1])})
	_write_bytes(too_many, _zip(entries))
	check(TransferFiles.inspect_archive(too_many).code == "TOO_MANY_ENTRIES", "entry count above 4096 is rejected")


func _test_cancellation_cleanup() -> void:
	var source := temp_root.path_join("cancel-source")
	_write_text(source.path_join("one.txt"), "one")
	_write_text(source.path_join("two.txt"), "two")
	var calls := [0]
	var cancelled := func():
		calls[0] += 1
		return calls[0] > 3
	var output := temp_root.path_join("cancelled.zip")
	var cancelled_archive := TransferFiles.create_directory_archive(source, output, cancelled)
	check(not cancelled_archive.ok and cancelled_archive.code == "CANCELLED", "directory archive cancellation is reported")
	check(not FileAccess.file_exists(output), "cancelled archive leaves no output file")
	var zip := temp_root.path_join("package.zip")
	var target := temp_root.path_join("cancelled-unpack")
	var cancel_once := func(): return true
	var cancelled_unpack := TransferFiles.unpack_archive(zip, target, cancel_once)
	check(not cancelled_unpack.ok and cancelled_unpack.code == "CANCELLED", "unpack cancellation is reported")
	check(not DirAccess.dir_exists_absolute(target), "cancelled unpack removes the target directory")
	var part := temp_root.path_join("cancel-download.part")
	_write_text(part, "partial")
	var destination := temp_root.path_join("cancel-download.txt")
	var cancelled_publish := TransferFiles.commit_download(part, destination, false, cancel_once)
	check(not cancelled_publish.ok and cancelled_publish.code == "CANCELLED", "publish cancellation is reported")
	check(not FileAccess.file_exists(part), "cancelled publish removes temp file")
	check(not FileAccess.file_exists(destination), "cancelled publish creates no destination")


func _test_upload_limits() -> void:
	check(TransferFiles.MAX_UPLOAD_BYTES == 1024 * 1024 * 1024, "upload limit is 1 GiB")
	check(TransferFiles.MAX_EXPANDED_BYTES == 2 * 1024 * 1024 * 1024, "expanded limit is 2 GiB")
	check(TransferFiles.MAX_ARCHIVE_ENTRIES == 4096, "entry limit is 4096")
	var path := temp_root.path_join("small.bin")
	_write_bytes(path, PackedByteArray([1, 2, 3, 4, 5, 6, 7, 8]))
	var unsupported := TransferFiles.read_upload(path, Callable(), 4)
	check(not unsupported.ok and unsupported.code == "STREAMING_UPLOAD_UNSUPPORTED", "large upload reports streaming unsupported")
	var accepted := TransferFiles.read_upload(path, Callable(), 8)
	check(accepted.ok and accepted.data.bytes.size() == 8, "upload within memory limit is returned")
	var unsafe_zip := temp_root.path_join("upload-unsafe.zip")
	_write_bytes(unsafe_zip, _zip([{"name": "../upload-escape.txt", "data": "x".to_utf8_buffer()}]))
	var rejected := TransferFiles.read_upload(unsafe_zip, Callable(), 1024)
	check(not rejected.ok and rejected.code == "UNSAFE_PATH", "ZIP upload is inspected before sending")


func _write_text(path: String, text: String) -> void:
	DirAccess.make_dir_recursive_absolute(path.get_base_dir())
	var file := FileAccess.open(path, FileAccess.WRITE)
	if file != null:
		file.store_string(text)
		file.close()


func _write_bytes(path: String, bytes: PackedByteArray) -> void:
	DirAccess.make_dir_recursive_absolute(path.get_base_dir())
	var file := FileAccess.open(path, FileAccess.WRITE)
	if file != null:
		file.store_buffer(bytes)
		file.close()


func _read_text(path: String) -> String:
	var file := FileAccess.open(path, FileAccess.READ)
	if file == null:
		return ""
	var text := file.get_as_text()
	file.close()
	return text


func _zip(entries: Array) -> PackedByteArray:
	var local := PackedByteArray()
	var central := PackedByteArray()
	for entry in entries:
		var name: String = entry.get("name", "")
		var data: PackedByteArray = entry.get("data", PackedByteArray())
		var flags := int(entry.get("flags", 0))
		var method := int(entry.get("method", 0))
		var compressed := int(entry.get("compressed_size", data.size()))
		var uncompressed := int(entry.get("uncompressed_size", data.size()))
		var external := int(entry.get("external_attr", 0))
		var name_bytes := name.to_utf8_buffer()
		var crc := _crc32(data)
		var offset := local.size()
		local.append_array(_u32(0x04034b50))
		local.append_array(_u16(20))
		local.append_array(_u16(flags))
		local.append_array(_u16(method))
		local.append_array(_u16(0))
		local.append_array(_u16(0))
		local.append_array(_u32(crc))
		local.append_array(_u32(compressed))
		local.append_array(_u32(uncompressed))
		local.append_array(_u16(name_bytes.size()))
		local.append_array(_u16(0))
		local.append_array(name_bytes)
		local.append_array(data)
		central.append_array(_u32(0x02014b50))
		central.append_array(_u16(0x0314))
		central.append_array(_u16(20))
		central.append_array(_u16(flags))
		central.append_array(_u16(method))
		central.append_array(_u16(0))
		central.append_array(_u16(0))
		central.append_array(_u32(crc))
		central.append_array(_u32(compressed))
		central.append_array(_u32(uncompressed))
		central.append_array(_u16(name_bytes.size()))
		central.append_array(_u16(0))
		central.append_array(_u16(0))
		central.append_array(_u16(0))
		central.append_array(_u16(0))
		central.append_array(_u32(external))
		central.append_array(_u32(offset))
		central.append_array(name_bytes)
	var archive := local + central
	archive.append_array(_u32(0x06054b50))
	archive.append_array(_u16(0))
	archive.append_array(_u16(0))
	archive.append_array(_u16(entries.size()))
	archive.append_array(_u16(entries.size()))
	archive.append_array(_u32(central.size()))
	archive.append_array(_u32(local.size()))
	archive.append_array(_u16(0))
	return archive


func _u16(value: int) -> PackedByteArray:
	return PackedByteArray([value & 0xFF, (value >> 8) & 0xFF])


func _u32(value: int) -> PackedByteArray:
	return PackedByteArray([value & 0xFF, (value >> 8) & 0xFF, (value >> 16) & 0xFF, (value >> 24) & 0xFF])


func _crc32(data: PackedByteArray) -> int:
	var crc := 0xFFFFFFFF
	for byte in data:
		crc ^= byte
		for _bit in 8:
			if crc & 1:
				crc = (crc >> 1) ^ 0xEDB88320
			else:
				crc >>= 1
			crc &= 0xFFFFFFFF
	return crc ^ 0xFFFFFFFF

