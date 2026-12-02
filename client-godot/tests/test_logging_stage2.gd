extends SceneTree
## 阶段 2 日志系统与错误可见性单元测试：Result、ModuleLogger、LogProblemTracker 与真实网络失败落盘。

const Result = preload("res://src/domain/result.gd")
const ClientLog = preload("res://src/logging/client_log.gd")
const LogProblemTracker = preload("res://src/logging/log_problem_tracker.gd")
const Runtime = preload("res://src/platform/godot_runtime_environment.gd")
const JsonRequest = preload("res://src/network/json_request.gd")
const MediaApi = preload("res://src/network/media_api.gd")
const RecordingLogger = preload("res://tests/support/recording_logger.gd")

var _failures: Array[String] = []


class Mock500Server extends Node:
	var tcp := TCPServer.new()
	var port := 0
	var _peers: Array[StreamPeerTCP] = []

	func start() -> int:
		if tcp.listen(0, "127.0.0.1") != OK:
			return 0
		port = tcp.get_local_port()
		set_process(true)
		return port

	func _process(_delta: float) -> void:
		while tcp.is_connection_available():
			var peer := tcp.take_connection()
			if peer != null:
				_peers.append(peer)
		for idx in range(_peers.size() - 1, -1, -1):
			var peer := _peers[idx]
			peer.poll()
			if peer.get_available_bytes() > 0:
				peer.get_data(peer.get_available_bytes())
				var body := '{"detail":"synthetic server 500"}'
				var resp := "HTTP/1.1 500 Internal Server Error\r\nContent-Type: application/json\r\nContent-Length: %d\r\nConnection: close\r\n\r\n%s" % [body.length(), body]
				peer.put_data(resp.to_utf8_buffer())
				peer.disconnect_from_host()
				_peers.remove_at(idx)

	func stop_server() -> void:
		for peer in _peers:
			peer.disconnect_from_host()
		_peers.clear()
		tcp.stop()


func _initialize() -> void:
	_run.call_deferred()


func _run() -> void:
	_check_result()
	_check_incremental_diagnostics()
	await _check_close_persistence_failure()
	_check_module_logger()
	_check_problem_tracker()
	await _check_u4_http_failure_logging()
	print("Stage 2 logging: ", "PASS" if _failures.is_empty() else "FAIL")
	quit(0 if _failures.is_empty() else 1)


func _check_result() -> void:
	var ok_res := Result.ok({"a": 1})
	_check(ok_res.ok and ok_res.code == "OK" and ok_res.data.a == 1, "Result.ok builds expected shape")
	var fail_res := Result.fail("TIMEOUT", "request timed out", {"retry": true})
	_check(not fail_res.ok and fail_res.code == "TIMEOUT", "Result.fail marks failure code")
	_check(fail_res.detail == "request timed out" and fail_res.data.retry, "Result.fail preserves context")


func _check_module_logger() -> void:
	var rec := RecordingLogger.new()
	var mod = rec.for_module("account")
	_check(mod.warn("account_state", {"code": "STORAGE_ERROR", "detail": "disk full"}) == OK, "ModuleLogger.warn writes")
	_check(rec.entries.size() == 1 and rec.entries[0].module == "account" and rec.entries[0].level == "WARN", "ModuleLogger binds module and level")
	var returned: Dictionary = mod.failure("account_state", {"ok": false, "code": "AUTH_REJECTED", "status": 401, "detail": "bad pass"}, {"user_initiated": true})
	_check(returned.code == "AUTH_REJECTED", "ModuleLogger.failure returns original result")
	_check(rec.entries[1].level == "ERROR" and bool(rec.entries[1].fields.data.get("user_initiated", false)), "ModuleLogger.failure marks user_initiated")


func _check_problem_tracker() -> void:
	var tracker := LogProblemTracker.new()
	var transitions: Array[bool] = []
	tracker.changed.connect(func(active: bool): transitions.append(active))

	# 1. 同模块 5 分钟内 2 条不触发，第 3 条触发。
	tracker.record({"module": "network", "level": "WARN", "elapsed_ms": 1000, "event": "network_http"})
	tracker.record({"module": "network", "level": "ERROR", "elapsed_ms": 2000, "event": "network_http"})
	_check(not tracker.is_active(), "tracker stays inactive below threshold")
	tracker.record({"module": "network", "level": "WARN", "elapsed_ms": 3000, "event": "network_http"})
	_check(tracker.is_active() and transitions == [true], "tracker activates on 3rd problem in same module")

	# 2. clear() 后不同模块各 2 条不触发。
	tracker.clear()
	_check(not tracker.is_active(), "clear resets active flag")
	tracker.record({"module": "storage", "level": "WARN", "elapsed_ms": 10000, "event": "storage_file_write"})
	tracker.record({"module": "storage", "level": "ERROR", "elapsed_ms": 11000, "event": "storage_file_write"})
	tracker.record({"module": "audio", "level": "ERROR", "elapsed_ms": 12000, "event": "audio_error"})
	tracker.record({"module": "audio", "level": "ERROR", "elapsed_ms": 13000, "event": "audio_error"})
	_check(not tracker.is_active(), "cross-module counts stay isolated")

	# 3. user_initiated 与 ui_error_shown 不计入红点。
	tracker.record({"module": "storage", "level": "ERROR", "elapsed_ms": 14000, "event": "ui_error_shown"})
	tracker.record({"module": "storage", "level": "ERROR", "elapsed_ms": 15000, "event": "storage_file_write", "data": {"user_initiated": true}})
	_check(not tracker.is_active(), "ui_error_shown and user_initiated errors do not activate red dot")

	# 4. 超出 5 分钟窗口的旧记录不计入累计。
	tracker.record({"module": "storage", "level": "ERROR", "elapsed_ms": 10000 + LogProblemTracker.WINDOW_MS + 1000, "event": "storage_file_write"})
	_check(not tracker.is_active(), "expired events drop out of 5-minute window")

	# 5. 日志窗口打开期间抑制红点。
	tracker.set_suppressed(true)
	tracker.record({"module": "audio", "level": "ERROR", "elapsed_ms": 20000, "event": "audio_error"})
	_check(not tracker.is_active(), "suppressed tracker does not show red dot while log window is open")
	tracker.set_suppressed(false)
	_check(not tracker.is_active(), "unsuppressing preserves cleared window until new errors arrive")


func _check_u4_http_failure_logging() -> void:
	var server := Mock500Server.new()
	root.add_child(server)
	var port := server.start()
	_check(port > 0, "mock 500 server started")
	var directory := "user://u4-http-%s" % Time.get_ticks_usec()
	var log := ClientLog.new(directory, 8 * 1024 * 1024, Runtime.new(), 1000)
	_check(log.ensure_ready() == OK, "client log ready")

	var json_req := JsonRequest.new(5.0, 1024 * 1024, log)
	root.add_child(json_req)
	var res1: Dictionary = await json_req.send("http://127.0.0.1:%d/test" % port, HTTPClient.METHOD_GET)
	_check(not res1.ok and int(res1.get("status", 0)) == 500, "JsonRequest reports HTTP 500 failure")

	var media := MediaApi.new(log, 5.0)
	root.add_child(media)
	var res2: Dictionary = await media.status({
		"server": "http://127.0.0.1:%d" % port,
		"message_token": "tok",
		"history_epoch": "e1",
	}, [{"message_uuid": "m1", "purpose": "user_audio"}])
	_check(not res2.ok and int(res2.get("status", 0)) == 500, "MediaApi reports HTTP 500 failure")

	json_req.queue_free()
	media.queue_free()
	server.stop_server()
	server.queue_free()
	log.drain()

	var entries := log.read_entries()
	var http_errors := entries.filter(func(e):
		return str(e.get("event", "")) == "network_http" and int(e.get("status", 0)) == 500)
	_check(http_errors.size() == 2, "both HTTP 500 requests landed in client.jsonl (got %d)" % http_errors.size())
	for e in http_errors:
		_check(str(e.get("level", "")) in ["WARN", "ERROR"], "network_http failure has WARN/ERROR level")
		_check(not str(e.get("trace_id", "")).is_empty(), "network_http failure carries trace_id")
		_check(str(e.get("module", "")) == "network", "network_http module is network")

	log.finish()
	_remove_dir(directory)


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


class DiagnosticLogger extends RefCounted:
	signal entry_added(entry: Dictionary)
	var entries: Array[Dictionary] = []
	var archive_reads := 0
	func record_as(category: String, event: String, fields: Dictionary = {}) -> Error:
		var entry := fields.duplicate(true)
		entry.merge({"category":category, "event":event})
		entries.append(entry)
		entry_added.emit(entry)
		return OK
	func read_entries() -> Array[Dictionary]:
		archive_reads += 1
		return []


func _check_incremental_diagnostics() -> void:
	var logger := DiagnosticLogger.new()
	var diag = preload("res://src/logging/log_diagnostics.gd").new(logger,
		func(): return {"queue_depth":3, "unsaved":2})
	logger.record_as("network", "network_http", {"duration_ms":10, "bytes":4, "outcome":"success"})
	logger.record_as("network", "network_http", {"duration_ms":30, "bytes":6, "outcome":"failure"})
	diag.sample()
	var summary: Dictionary = logger.entries[-1]
	_check(summary.count == 2 and summary.avg_ms == 20 and summary.max_ms == 30, "HTTP incremental durations")
	_check(summary.bytes == 10 and summary.failures == 1, "HTTP incremental bytes and failures")
	_check(logger.entries[-2].queue_depth == 3 and logger.entries[-2].count == 2, "queue sampling uses injected facts")
	_check(logger.entries[-3].has("memory_bytes"), "performance sample records resource monitors")
	diag.sample()
	_check(logger.entries[-1].event == "system_queue_depth", "summary window resets without counting itself")
	_check(logger.archive_reads == 0, "diagnostics never scans log archives")
	diag.stop()
	diag.free()


class ClosingChat extends Node:
	func prepare_close() -> void:
		pass
	func close_persistence() -> Dictionary:
		return Result.fail("CACHE_WRITE_FAILED", "disk unavailable")
	func unsaved_count() -> int:
		return 2


class ClosingApp extends "res://src/application.gd":
	var finished := ""
	func _finish_close(action: String) -> void:
		finished = action


func _check_close_persistence_failure() -> void:
	var logger := RecordingLogger.new()
	var app := ClosingApp.new()
	var chat := ClosingChat.new()
	app._log = logger
	app._chat = chat
	await app._request_persisted_close("exit")
	var entry := logger.find("app_close_persistence")
	_check(app.finished == "exit", "failed persistence still permits exit")
	_check(entry.level == "ERROR" and entry.fields.count == 2, "close records failure and unsaved count")
	_check(entry.fields.detail.contains("disk unavailable"), "close preserves persistence failure reason")
	_check(not entry.fields.data.persisted, "failed close never claims persisted")
	app._record_close_persistence("exit", Result.ok({"dropped":3}), 0)
	var dropped: Dictionary = logger.entries[-1]
	_check(dropped.level == "ERROR" and dropped.fields.code == "SAVE_FAILED", "discarded writes prevent a success summary")
	_check(dropped.fields.count == 3 and not dropped.fields.data.persisted, "close counts discarded writes as unsaved")
	app._log = null
	app.free()
	chat.free()
