extends "res://tests/support/test_harness.gd"

const Transfer = preload("res://src/storage/transfer_files.gd")


func _run_all() -> void:
	var root: String = _temp_dir("unit-transfer")
	var cases: Array[Dictionary] = [
		{"names": ["../escape.txt"], "code": "UNSAFE_PATH"},
		{"names": ["nested/../../escape.txt"], "code": "UNSAFE_PATH"},
		{"names": ["/absolute.txt"], "code": "UNSAFE_PATH"},
		{"names": ["C:/absolute.txt"], "code": "UNSAFE_PATH"},
		{"names": ["CON.txt"], "code": "UNSAFE_PATH"},
		{"names": ["folder/LPT1.log"], "code": "UNSAFE_PATH"},
		{"names": ["a.txt", "a.txt/b.txt"], "code": "PATH_CONFLICT"},
		{"names": ["A.txt", "a.txt"], "code": "DUPLICATE_PATH"},
	]
	for index: int in range(cases.size()):
		var item: Dictionary = cases[index]
		var names: Array[String] = []
		names.assign(item.get("names", []))
		var archive: String = root.path_join("bad-%d.zip" % index)
		_write_zip(archive, names)
		var result: Dictionary = Transfer.inspect_archive(archive)
		_eq(result.get("ok", true), false, "malicious ZIP rejected: %s" % str(names))
		_eq(result.get("code", ""), item.get("code", ""), "specific path rejection: %s" % str(names))
		var destination: String = root.path_join("unpack-%d" % index)
		if not bool(result.get("ok", true)):
			_eq(Transfer.unpack_archive(archive, destination).get("code", ""), item.get("code", ""),
				"unpack applies archive path validation")
		_check(not DirAccess.dir_exists_absolute(destination), "unsafe archive creates no output directory")
	_check(not FileAccess.file_exists(root.path_join("escape.txt")), "ZIP traversal writes no escaped file")
	var safe_zip: String = root.path_join("safe.zip")
	_write_zip(safe_zip, ["folder/safe.txt"])
	_eq(Transfer.inspect_archive(safe_zip).get("ok", false), true, "safe nested ZIP accepted")
	var safe_destination: String = root.path_join("safe-output")
	_eq(Transfer.unpack_archive(safe_zip, safe_destination).get("ok", false), true, "safe ZIP unpacks")
	_eq(_read_text(safe_destination.path_join("folder/safe.txt")), "fixture", "safe file bytes preserved")
	_remove_tree(root)


func _write_zip(path: String, names: Array[String]) -> void:
	if names == ["a.txt", "a.txt/b.txt"]:
		_write_conflicting_zip(path, names)
		return
	var packer: ZIPPacker = ZIPPacker.new()
	var opened: Error = packer.open(path)
	_eq(opened, OK, "create ZIP fixture")
	if opened != OK:
		return
	for name: String in names:
		_eq(packer.start_file(name), OK, "start ZIP entry %s" % name)
		_eq(packer.write_file("fixture".to_utf8_buffer()), OK, "write ZIP fixture content")
		_eq(packer.close_file(), OK, "close ZIP entry")
	_eq(packer.close(), OK, "close ZIP fixture")


func _write_conflicting_zip(path: String, names: Array[String]) -> void:
	var local_bytes: PackedByteArray = PackedByteArray()
	var central_bytes: PackedByteArray = PackedByteArray()
	for name: String in names:
		var encoded: PackedByteArray = name.to_utf8_buffer()
		var local: PackedByteArray = PackedByteArray()
		local.resize(30)
		local.encode_u32(0, 0x04034b50)
		local.encode_u16(4, 20)
		local.encode_u16(26, encoded.size())
		var central: PackedByteArray = PackedByteArray()
		central.resize(46)
		central.encode_u32(0, 0x02014b50)
		central.encode_u16(4, 20)
		central.encode_u16(6, 20)
		central.encode_u16(28, encoded.size())
		central.encode_u32(42, local_bytes.size())
		local_bytes.append_array(local)
		local_bytes.append_array(encoded)
		central_bytes.append_array(central)
		central_bytes.append_array(encoded)
	var end: PackedByteArray = PackedByteArray()
	end.resize(22)
	end.encode_u32(0, 0x06054b50)
	end.encode_u16(8, names.size())
	end.encode_u16(10, names.size())
	end.encode_u32(12, central_bytes.size())
	end.encode_u32(16, local_bytes.size())
	var file: FileAccess = FileAccess.open(path, FileAccess.WRITE)
	_check(file != null, "create explicit file/directory conflict ZIP")
	if file == null:
		return
	file.store_buffer(local_bytes)
	file.store_buffer(central_bytes)
	file.store_buffer(end)
	file.close()
