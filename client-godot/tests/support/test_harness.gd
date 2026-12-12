extends SceneTree

var _failures: Array[String] = []
var _temporary_dirs: Array[String] = []
var _case_name: String = ""


func _initialize() -> void:
	var script: Script = get_script() as Script
	_case_name = script.resource_path.get_file().get_basename()
	_execute.call_deferred()


func _execute() -> void:
	await _run_all()
	_finish()


func _run_all() -> void:
	_fail("test script must implement _run_all")


func _check(ok: bool, msg: String) -> void:
	if not ok:
		_fail(msg)


func _eq(actual: Variant, expected: Variant, msg: String) -> void:
	_check(actual == expected, "%s: expected %s, got %s" % [msg, str(expected), str(actual)])


func _ne(actual: Variant, expected: Variant, msg: String) -> void:
	_check(actual != expected, "%s: unexpected %s" % [msg, str(actual)])


func _fail(msg: String) -> void:
	_failures.append(msg)


func _finish() -> void:
	for path: String in _temporary_dirs:
		_remove_tree(path)
	if _failures.is_empty():
		print("PASS %s" % _case_name)
		quit(0)
		return
	print("FAIL %s: %d failure(s)" % [_case_name, _failures.size()])
	for detail: String in _failures:
		print("  - %s" % detail)
	quit(1)


func _frames(count: int) -> void:
	for frame_index: int in range(count):
		await process_frame


func _temp_dir(prefix: String) -> String:
	var safe_prefix: String = prefix.validate_filename()
	var unique: String = "%s-%d-%d" % [safe_prefix, OS.get_process_id(), Time.get_ticks_usec()]
	var path: String = OS.get_temp_dir().path_join(unique)
	var result: Error = DirAccess.make_dir_recursive_absolute(path)
	if result != OK:
		_fail("cannot create temporary directory %s: %s" % [path, error_string(result)])
		return ""
	_temporary_dirs.append(path)
	return path


func _remove_tree(path: String) -> void:
	var absolute: String = ProjectSettings.globalize_path(path).simplify_path()
	var temp_root: String = OS.get_temp_dir().simplify_path().trim_suffix("/")
	if not absolute.begins_with(temp_root + "/"):
		_fail("refusing to remove a path outside the temporary directory: %s" % path)
		return
	if not DirAccess.dir_exists_absolute(absolute):
		return
	var directory: DirAccess = DirAccess.open(absolute)
	if directory == null:
		_fail("cannot open directory for removal: %s" % absolute)
		return
	for entry: String in directory.get_directories():
		var child: String = absolute.path_join(entry)
		if directory.is_link(entry):
			_remove_entry(child)
		else:
			_remove_tree(child)
	for entry: String in directory.get_files():
		_remove_entry(absolute.path_join(entry))
	_remove_entry(absolute)


func _remove_entry(path: String) -> void:
	var result: Error = DirAccess.remove_absolute(path)
	if result != OK:
		_fail("cannot remove %s: %s" % [path, error_string(result)])


func _read_text(path: String) -> String:
	var file: FileAccess = FileAccess.open(path, FileAccess.READ)
	if file == null:
		_fail("cannot read %s: %s" % [path, error_string(FileAccess.get_open_error())])
		return ""
	var text: String = file.get_as_text()
	file.close()
	return text


func _write_text(path: String, text: String) -> void:
	var file: FileAccess = FileAccess.open(path, FileAccess.WRITE)
	if file == null:
		_fail("cannot write %s: %s" % [path, error_string(FileAccess.get_open_error())])
		return
	file.store_string(text)
	file.close()


func _json(path: String) -> Variant:
	var parser: JSON = JSON.new()
	var result: Error = parser.parse(_read_text(path))
	if result != OK:
		_fail("cannot parse JSON %s: %s" % [path, parser.get_error_message()])
		return null
	return parser.data


func _join(parts: PackedStringArray) -> String:
	var joined: String = ""
	for part: String in parts:
		joined = part if joined.is_empty() else joined.path_join(part)
	return joined
