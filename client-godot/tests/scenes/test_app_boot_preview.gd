extends "res://tests/support/test_harness.gd"

const GodotRuntime = preload("res://src/platform/godot_runtime_environment.gd")
const AppShell: Script = preload("res://src/application/app_shell.gd")
const DemoSession: Script = preload("res://src/preview/demo_session.gd")
const MAIN_SCENE: PackedScene = preload("res://scenes/main.tscn")
const PROCESS_TIMEOUT_MS: int = 20000
const BAD_MARKERS: Array[String] = ["SCRIPT ERROR", "Parse Error", "ERROR:"]


class PreviewRuntime:
	extends GodotRuntime

	func get_user_arguments() -> PackedStringArray:
		return PackedStringArray(["--preview", "--scenario=conversation"])


class ErrorCollector:
	extends Logger

	var errors: Array[String] = []
	var mutex: Mutex = Mutex.new()

	func _log_error(
		_function: String, file: String, line: int, code: String, rationale: String,
		_editor_notify: bool, error_type: int, _backtraces: Array[ScriptBacktrace]
	) -> void:
		if error_type == 1:
			return
		mutex.lock()
		errors.append("%s:%d %s %s" % [file, line, code, rationale])
		mutex.unlock()


func _run_all() -> void:
	var started: int = Time.get_ticks_msec()
	await _check_boot()
	print("INFO boot: ready for three seconds; elapsed=%dms" % (Time.get_ticks_msec() - started))
	_eq(DemoSession.SCENARIOS.size(), 5, "supported preview scenario count")
	var processes: Array[Dictionary] = []
	for scenario: String in DemoSession.SCENARIOS:
		processes.append(_start_subprocess(scenario))
	for process: Dictionary in processes:
		await _check_subprocess(process)


func _check_boot() -> void:
	var collector: ErrorCollector = ErrorCollector.new()
	OS.add_logger(collector)
	var app: AppShell = MAIN_SCENE.instantiate() as AppShell
	_check(app != null, "main app instantiates")
	if app == null:
		OS.remove_logger(collector)
		return
	app.runtime = PreviewRuntime.new()
	root.add_child(app)
	var started: int = Time.get_ticks_msec()
	var frames: int = 0
	while Time.get_ticks_msec() - started < 3000:
		await process_frame
		frames += 1
	_check(frames >= 3, "boot advanced frames for at least three seconds")
	_check(app.is_node_ready(), "main app ready")
	for unique_name: String in ["PageSlot", "Chrome", "SecurityErrorNotice", "AccountStorageWarningLabel"]:
		var child: Node = app.get_node_or_null(NodePath("%" + unique_name))
		_check(child != null and child.is_node_ready(), "boot ready %" + unique_name)
	var slot: Node = app.get_node_or_null("%PageSlot")
	_check(slot != null and slot.get_child_count() == 1, "preview mounted into PageSlot")
	_check(app.get("_services") == null, "preview never mounts account/network services")
	app.queue_free()
	await _frames(3)
	OS.remove_logger(collector)
	collector.mutex.lock()
	for detail: String in collector.errors:
		_fail("boot engine error: " + detail)
	collector.mutex.unlock()


func _start_subprocess(scenario: String) -> Dictionary:
	var log_path: String = _temp_dir("preview-" + scenario).path_join("engine.log")
	var arguments: PackedStringArray = PackedStringArray([
		"--headless", "--path", ProjectSettings.globalize_path("res://"),
		"--max-fps", "60", "--log-file", log_path, "--quit-after", "40",
		"--", "--preview", "--scenario=" + scenario,
	])
	var process_id: int = OS.create_process(OS.get_executable_path(), arguments, false)
	_check(process_id > 0, scenario + " preview subprocess starts")
	return {"pid": process_id, "scenario": scenario, "log": log_path, "started": Time.get_ticks_msec()}


func _check_subprocess(process: Dictionary) -> void:
	var process_id: int = int(process.get("pid", -1))
	var scenario: String = str(process.get("scenario", ""))
	if process_id <= 0:
		return
	var started: int = int(process.get("started", 0))
	while OS.is_process_running(process_id) and Time.get_ticks_msec() - started < PROCESS_TIMEOUT_MS:
		await create_timer(0.05).timeout
	if OS.is_process_running(process_id):
		OS.kill(process_id)
		_fail(scenario + " preview subprocess exceeded 20 seconds")
		return
	_eq(OS.get_process_exit_code(process_id), 0, scenario + " preview subprocess exit")
	var output: String = _read_text(str(process.get("log", "")))
	_check(output.contains("Godot Engine"), scenario + " subprocess log captured")
	for marker: String in BAD_MARKERS:
		_check(not output.contains(marker), scenario + " subprocess output contains " + marker)
	print("INFO preview: %s exit=0 log checked" % scenario)
