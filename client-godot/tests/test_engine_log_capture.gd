extends SceneTree
## 引擎日志接管探针：验证 OS.add_logger(EngineLogSink) 在 Godot 4.7.1 对运行期错误与警告的捕获范围。

const Log = preload("res://src/logging/client_log.gd")
const Sink = preload("res://src/logging/engine_log_sink.gd")
const Runtime = preload("res://src/platform/godot_runtime_environment.gd")

var _failures: Array[String] = []


func _initialize() -> void:
	_run.call_deferred()


func _run() -> void:
	var directory := "user://engine-capture-%s" % Time.get_ticks_usec()
	var runtime := Runtime.new()
	var log := Log.new(directory, 8 * 1024 * 1024, runtime, 1000)
	var ready_err: Error = log.ensure_ready()
	_check(ready_err == OK, "log directory ready")
	var sink := Sink.new(log)
	var before := log.read_entries().size()

	# 负向对照：注册前触发运行时错误与警告，不应写入日志。
	_trigger_null_call()
	push_warning("engine-capture-before-register")
	await process_frame
	_check(log.read_entries().size() == before, "events before registration are not captured")

	runtime.register_logger(sink)
	_trigger_null_call()
	push_warning("engine-capture-warning-probe")
	push_error("engine-capture-error-probe")
	await process_frame
	await process_frame
	sink.flush(Time.get_ticks_msec() + 2000)
	runtime.unregister_logger(sink)
	sink.stop()

	var entries := log.read_entries()
	var warnings := entries.filter(func(e): return str(e.get("event", "")) == "engine_warning")
	var errors := entries.filter(func(e): return str(e.get("event", "")) == "engine_error")
	var null_errors := errors.filter(func(e): return str(e.get("detail", "")).to_lower().contains("null"))
	print("PROBE_OBSERVED engine_warnings=%d engine_errors=%d null_runtime_errors=%d" % [
		warnings.size(), errors.size(), null_errors.size()])
	_check(warnings.size() >= 1, "push_warning is captured as engine_warning")
	_check(errors.size() >= 1, "push_error/runtime error is captured as engine_error")
	if not null_errors.is_empty():
		var entry: Dictionary = null_errors[-1]
		_check(str(entry.get("module", "")) == "engine", "runtime error module is engine")
		_check(entry.get("stack") is Array and not entry.stack.is_empty(), "runtime error captures stack frames")
	else:
		_check(false, "GDScript null runtime call captured as engine_error")

	_check_stop_drains(log)
	log.finish()
	_remove_dir(directory)
	print("Engine log capture: ", "PASS" if _failures.is_empty() else "FAIL")
	quit(0 if _failures.is_empty() else 1)


func _trigger_null_call() -> void:
	var nothing: Node = null
	nothing.get_child(0)


func _check(value: bool, text: String) -> void:
	if not value:
		_failures.append(text)
		print("FAIL: ", text)


func _remove_dir(directory: String) -> void:
	if not DirAccess.dir_exists_absolute(directory):
		return
	for file in DirAccess.get_files_at(directory):
		DirAccess.remove_absolute(directory.path_join(file))
	DirAccess.remove_absolute(directory)


func _check_stop_drains(log) -> void:
	var sink := Sink.new(log)
	var traces: Array[ScriptBacktrace] = []
	for index in range(3):
		sink._log_error("stop_probe", "res://tests/test_engine_log_capture.gd", 900,
			"STOP_PROBE", "pending shutdown error", false, 0, traces)
	var before: int = log.read_entries().size()
	sink.stop()
	var entries: Array[Dictionary] = log.read_entries()
	var added := entries.slice(before)
	var errors := added.filter(func(e): return e.event == "engine_error")
	var summaries := added.filter(func(e): return e.event == "engine_error_repeated")
	_check(errors.size() == 1, "stop drains pending first error")
	_check(summaries.size() == 1 and int(summaries[0].count) == 2, "stop drains repeated error summary")
	sink._log_error("stop_probe", "res://tests/test_engine_log_capture.gd", 901,
		"STOP_PROBE", "after stop", false, 0, traces)
	sink.flush()
	sink.stop()
	_check(log.read_entries().size() == entries.size(), "stop is idempotent and rejects new errors")
