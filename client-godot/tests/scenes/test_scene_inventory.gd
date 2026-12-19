extends "res://tests/support/test_harness.gd"

const MAIN_SCRIPT: Script = preload("res://src/application/app_shell.gd")
const CHROME_SCRIPT: Script = preload("res://src/ui/window_host_adapter.gd")
const DIALOG_SCRIPT: Script = preload("res://src/ui/decision_dialog.gd")
const REQUIRED_NAMES: Array[String] = [
	"PageSlot", "Chrome", "ExitDialog", "SecurityErrorNotice", "AccountStorageWarningLabel",
]


func _run_all() -> void:
	var paths: Array[String] = []
	_collect_scenes("res://scenes", paths)
	paths.sort()
	_eq(paths.size(), 41, "scene inventory count")
	for path: String in paths:
		var packed: PackedScene = load(path) as PackedScene
		_check(packed != null, "load %s" % path)
		if packed == null:
			continue
		var scene: Node = packed.instantiate()
		_check(scene != null, "instantiate %s" % path)
		if scene == null:
			continue
		if path == "res://scenes/main.tscn":
			_check_main(scene)
		scene.free()
	print("INFO inventory: instantiated %d scenes without entering the tree" % paths.size())


func _collect_scenes(path: String, paths: Array[String]) -> void:
	var directory: DirAccess = DirAccess.open(path)
	_check(directory != null, "open scene directory %s" % path)
	if directory == null:
		return
	for child: String in directory.get_directories():
		_collect_scenes(path.path_join(child), paths)
	for filename: String in directory.get_files():
		if filename.ends_with(".tscn"):
			paths.append(path.path_join(filename))


func _check_main(scene: Node) -> void:
	_eq(scene.get_script(), MAIN_SCRIPT, "main application script")
	for unique_name: String in REQUIRED_NAMES:
		var child: Node = scene.get_node_or_null(NodePath("%" + unique_name))
		_check(child != null, "main unique node %" + unique_name)
	var chrome: Node = scene.get_node_or_null("%Chrome")
	if chrome != null:
		_eq(chrome.get_script(), CHROME_SCRIPT, "Chrome adapter script")
		_check(chrome.has_method("configure"), "Chrome.configure")
		_check(chrome.has_method("is_bound_to"), "Chrome.is_bound_to")
	var dialog: Node = scene.get_node_or_null("%ExitDialog")
	if dialog != null:
		_eq(dialog.get_script(), DIALOG_SCRIPT, "exit dialog script")
		for signal_name: String in ["confirmed", "canceled", "custom_action_requested"]:
			_check(dialog.has_signal(signal_name), "exit dialog signal " + signal_name)
	var notice: Label = scene.get_node_or_null("%AccountStorageWarningLabel") as Label
	if notice != null:
		_eq(notice.theme_type_variation, &"AccountNotice", "account warning theme token")
