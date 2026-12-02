extends SceneTree
const Controller = preload("res://src/session/data_transfer_controller.gd")
const RecordingLogger = preload("res://tests/support/recording_logger.gd")

var failures: Array[String] = []
var pending_a: Dictionary = {}
var pending_b: Dictionary = {}


class FakeApi:
	extends Node
	signal progress_changed(downloaded: int, total: int)
	signal released

	var calls: Array[String] = []
	var arguments: Dictionary = {}
	var responses: Dictionary = {}
	var hold := false
	var cancelled := 0

	func _call(method: String, args: Array) -> Dictionary:
		calls.append(method)
		if not arguments.has(method):
			arguments[method] = []
		arguments[method].append(args)
		if hold:
			await released
		var queue: Array = responses.get(method, [])
		if queue.is_empty():
			return {"ok": true, "code": "OK", "status": 200, "detail": "", "data": {}}
		if queue.size() > 1:
			return queue.pop_front()
		return queue[0]

	func export_data(server: String, token: String, scope: String, format: String, destination: String, directory: bool = false) -> Dictionary:
		return await _call("export", [server, token, scope, format, destination, directory])

	func preview_import(server: String, token: String, path: String, options: Dictionary = {}) -> Dictionary:
		return await _call("preview", [server, token, path, options])

	func commit_import(server: String, token: String, preview_id: String, mode: String = "merge", confirm: bool = false, extract: bool = false) -> Dictionary:
		return await _call("commit", [server, token, preview_id, mode, confirm, extract])

	func download_backup(server: String, token: String, backup_id: String, destination: String, directory: bool = false) -> Dictionary:
		return await _call("backup", [server, token, backup_id, destination, directory])

	func cancel() -> void:
		cancelled += 1

	func release() -> void:
		released.emit()

	func count(method: String) -> int:
		var total := 0
		for call in calls:
			if call == method:
				total += 1
		return total


func check(ok: bool, label: String) -> void:
	if not ok:
		failures.append(label)
		print("FAIL: ", label)


func _initialize() -> void:
	run.call_deferred()


func run() -> void:
	var api := FakeApi.new()
	var controller = Controller.new(RecordingLogger.new(), api)
	root.add_child(controller)
	controller.set_session("http://127.0.0.1:1", "message-token")
	await _test_busy(controller, api)
	await _test_cancel(controller, api)
	await _test_generation(controller, api)
	await _test_preview_commit(controller, api)
	await _test_conflict_retry(controller, api)
	await _test_backup_failure(controller, api)
	controller.queue_free()
	print("Data transfer controller: ", "PASS" if failures.is_empty() else "FAIL")
	quit(0 if failures.is_empty() else 1)


func _test_busy(controller, api: FakeApi) -> void:
	api.hold = true
	api.responses["export"] = [_ok({"path": "a.md"})]
	pending_a = {}
	_start_export(controller, "a.md")
	await create_timer(0.05).timeout
	var state: Dictionary = controller.get_state()
	check(state.busy == true and state.phase == "export", "export marks the controller busy")
	var busy: Dictionary = await controller.preview_import("payload.json", {})
	check(not busy.ok and busy.code == "BUSY", "a second operation is refused while busy")
	check(api.count("preview") == 0, "a refused operation never reaches the API")
	api.progress_changed.emit(1024, 4096)
	check(controller.get_state().progress_bytes == 1024, "download progress is mirrored in state")
	api.hold = false
	api.release()
	await create_timer(0.05).timeout
	check(pending_a.get("ok") == true, "held export completes after release")
	check(controller.get_state().busy == false, "controller leaves busy after completion")


func _test_cancel(controller, api: FakeApi) -> void:
	api.hold = true
	api.responses["export"] = [_ok({"path": "cancelled.md"})]
	pending_a = {}
	_start_export(controller, "cancelled.md")
	await create_timer(0.05).timeout
	controller.cancel()
	var state: Dictionary = controller.get_state()
	check(state.busy == false and state.phase == "cancelled", "cancel clears busy immediately")
	check(state.code == "CANCELLED", "cancel reports the cancelled code")
	check(api.cancelled == 1, "cancel reaches the API once")
	api.hold = false
	api.release()
	await create_timer(0.05).timeout
	check(pending_a.get("code") == "CANCELLED", "the cancelled call resolves as CANCELLED")
	check(controller.get_state().code == "CANCELLED", "the late result does not overwrite cancelled state")


func _test_generation(controller, api: FakeApi) -> void:
	api.hold = true
	api.responses["export"] = [_ok({"path": "stale.md"})]
	api.responses["preview"] = [_ok({"preview_id": "pv-late", "scope": "all"})]
	pending_a = {}
	pending_b = {}
	_start_export(controller, "stale.md")
	await create_timer(0.05).timeout
	controller.cancel()
	_start_preview(controller, "payload.json")
	await create_timer(0.05).timeout
	api.hold = false
	api.release()
	await create_timer(0.05).timeout
	check(pending_a.get("code") == "CANCELLED", "the older generation resolves as CANCELLED")
	check(pending_b.get("ok") == true, "the newer generation completes")
	var state: Dictionary = controller.get_state()
	check(state.phase == "done" and state.code == "OK", "the newer generation owns the final state")
	check(controller.has_preview(), "the newer preview result is cached")


func _test_preview_commit(controller, api: FakeApi) -> void:
	api.hold = false
	api.responses["preview"] = [_ok({"preview_id": "pv-1", "scope": "all", "source_format": "native"})]
	api.responses["commit"] = [_ok({"committed": true, "success": true})]
	var preview: Dictionary = await controller.preview_import("payload.json", {"source_format": "native", "scope": "all"})
	check(preview.ok and controller.has_preview(), "preview caches its result")
	var commit: Dictionary = await controller.commit_import("", "merge", false, true)
	check(commit.ok, "commit reuses the cached preview id")
	check(api.count("preview") == 2, "commit does not trigger another preview")
	var commit_args: Array = api.arguments["commit"].back()
	check(commit_args[2] == "pv-1", "commit sends the cached preview id")
	check(commit_args[3] == "merge" and commit_args[4] == false and commit_args[5] == true, "commit forwards mode and flags")
	check(not controller.has_preview(), "a successful commit consumes the cached preview")


func _test_conflict_retry(controller, api: FakeApi) -> void:
	api.responses["preview"] = [_ok({"preview_id": "pv-2", "scope": "all"})]
	var conflict := {
		"ok": false, "code": "TRANSFER_CONFLICT", "status": 409, "detail": "",
		"data": {"backup_id": "bk-3", "retryable": true, "committed": false},
	}
	api.responses["commit"] = [conflict, _ok({"committed": true, "success": true})]
	var before_preview := api.count("preview")
	var preview: Dictionary = await controller.preview_import("payload.json", {})
	check(preview.ok, "preview succeeds before the conflict")
	var first: Dictionary = await controller.commit_import("", "replace", true, false)
	check(not first.ok and first.code == "TRANSFER_CONFLICT", "409 is reported as TRANSFER_CONFLICT")
	check(controller.get_state().code == "TRANSFER_CONFLICT", "state keeps the conflict code")
	check(controller.get_result().data.get("backup_id") == "bk-3", "failure keeps the backup id")
	check(controller.get_result().data.get("retryable") == true, "failure keeps the retryable flag")
	check(controller.has_preview(), "a failed commit keeps the cached preview")
	var second: Dictionary = await controller.commit_import("", "replace", true, false)
	check(second.ok, "the retried commit succeeds")
	check(api.count("preview") == before_preview + 1, "retry never repeats the import")
	var retry_args: Array = api.arguments["commit"].back()
	check(retry_args[2] == "pv-2", "retry reuses the same preview id")
	check(not controller.has_preview(), "the successful retry consumes the cached preview")


func _test_backup_failure(controller, api: FakeApi) -> void:
	api.responses["backup"] = [{
		"ok": false, "code": "TRANSFER_CONFLICT", "status": 409, "detail": "",
		"data": {"backup_id": "bk-7", "retryable": true},
	}]
	var response: Dictionary = await controller.download_backup("bk_1", "backup.zip")
	check(not response.ok and response.code == "TRANSFER_CONFLICT", "backup failure is reported")
	check(controller.get_result().data.get("backup_id") == "bk-7", "backup failure keeps the backup id")
	var args: Array = api.arguments["backup"].back()
	check(args[2] == "bk_1" and args[3] == "backup.zip", "backup forwards id and destination")


func _start_export(controller, destination: String) -> void:
	pending_a = await controller.export("all", "zip", destination)


func _start_preview(controller, path: String) -> void:
	pending_b = await controller.preview_import(path, {})


func _ok(data: Dictionary) -> Dictionary:
	return {"ok": true, "code": "OK", "status": 200, "detail": "", "data": data}

