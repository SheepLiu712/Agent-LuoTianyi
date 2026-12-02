extends SceneTree
## 导入 UI：fake controller 覆盖预览、替换确认、提交结果、409 与提取重试。

var failures: Array[String] = []
var _temp := ""
var _reconnected := false


class FakeController:
	extends Node
	signal changed(state: Dictionary)
	signal released

	var preview_calls: Array = []
	var commit_calls: Array = []
	var backup_calls: Array = []
	var cancel_calls := 0
	var preview_responses: Array = []
	var commit_responses: Array = []
	var backup_responses: Array = []
	var hold := false
	var _state := {"busy": false, "phase": "idle", "code": "", "detail": "", "progress_bytes": 0}
	var _result: Dictionary = {}
	var _preview: Dictionary = {}

	func set_session(_server: String, _token: String) -> void:
		pass

	func start(_session: Dictionary) -> void:
		pass

	func get_state() -> Dictionary:
		return _state.duplicate(true)

	func get_result() -> Dictionary:
		return _result.duplicate(true)

	func get_preview() -> Dictionary:
		return _preview.duplicate(true)

	func has_preview() -> bool:
		return not str(_preview.get("preview_id", "")).is_empty()

	func preview_import(path: String, options: Dictionary = {}) -> Dictionary:
		preview_calls.append([path, options.duplicate(true)])
		_state = {"busy": true, "phase": "preview", "code": "", "detail": "", "progress_bytes": 0}
		changed.emit(get_state())
		var response: Dictionary = _take(preview_responses, _ok({"preview_id": "pv-default", "scope": "all"}))
		if response.ok:
			_preview = response.data.duplicate(true)
			_preview["path"] = path
		_state = {"busy": false, "phase": "done" if response.ok else "error",
			"code": response.code, "detail": response.detail, "progress_bytes": 0}
		_result = response.duplicate(true)
		changed.emit(get_state())
		return response

	func commit_import(preview_id: String = "", mode: String = "merge", confirm: bool = false, extract: bool = false) -> Dictionary:
		var target := preview_id
		if target.is_empty():
			target = str(_preview.get("preview_id", ""))
		commit_calls.append([target, mode, confirm, extract])
		if target.is_empty():
			return {"ok": false, "code": "INVALID_PREVIEW", "status": 0, "detail": "请先预览", "data": {}}
		_state = {"busy": true, "phase": "commit", "code": "", "detail": "", "progress_bytes": 0}
		changed.emit(get_state())
		if hold:
			await released
		var response: Dictionary = _take(commit_responses, _ok({
			"success": true, "committed": true,
			"imported": {"conversations": 1, "memories": 0, "media": 0},
			"skipped": {"conversations": 0, "memories": 0, "media": 0},
			"extraction": {"status": "not_requested", "memories": 0},
		}))
		if response.ok:
			var data: Dictionary = response.get("data", {})
			var extraction: Dictionary = data.get("extraction", {}) if data.get("extraction") is Dictionary else {}
			if str(extraction.get("status", "")) not in ["failed", "unavailable"]:
				_preview = {}
		_state = {"busy": false, "phase": "done" if response.ok else "error",
			"code": response.code, "detail": response.detail, "progress_bytes": 0}
		_result = response.duplicate(true)
		changed.emit(get_state())
		return response

	func download_backup(backup_id: String, destination: String, directory: bool = false) -> Dictionary:
		backup_calls.append([backup_id, destination, directory])
		var response: Dictionary = _take(backup_responses, _ok({"path": destination}))
		_result = response.duplicate(true)
		return response

	func cancel() -> void:
		cancel_calls += 1

	func release() -> void:
		released.emit()

	func _take(queue: Array, fallback: Dictionary) -> Dictionary:
		if queue.is_empty():
			return fallback.duplicate(true)
		if queue.size() > 1:
			return queue.pop_front()
		return queue[0].duplicate(true)

	func _ok(data: Dictionary) -> Dictionary:
		return {"ok": true, "code": "OK", "status": 200, "detail": "", "data": data}


func check(ok: bool, label: String) -> void:
	if not ok:
		failures.append(label)
		print("FAIL: ", label)


func _initialize() -> void:
	run.call_deferred()


func run() -> void:
	_temp = OS.get_temp_dir().path_join("agentluo-import-ui-" + str(Time.get_ticks_usec()))
	DirAccess.make_dir_recursive_absolute(_temp)
	var controller := FakeController.new()
	var page = load("res://scenes/ui/settings/transfer_page.tscn").instantiate()
	root.add_child(page)
	page.setup(controller)
	page.reconnect_requested.connect(func(): _reconnected = true)
	await process_frame
	_check_controls(page)
	await _check_preview(page, controller)
	await _check_merge_and_replace(page, controller)
	await _check_busy_commit(page, controller)
	await _check_success_result(page, controller)
	await _check_extraction_retry(page, controller)
	await _check_conflict_retry(page, controller)
	await _check_failed_backup(page, controller)
	await _check_reconnect_on_restore_failure(page, controller)
	check(_reconnected, "successful import requests a reconnect")
	page.queue_free()
	controller.queue_free()
	remove_folder(_temp)
	print("Data import UI: ", "PASS" if failures.is_empty() else "FAIL")
	quit(0 if failures.is_empty() else 1)


func _check_controls(page: Control) -> void:
	for name in ["ImportPath", "ChooseImportFile", "SourceFormat", "ImportScope", "CharacterId",
			"ImportMode", "ExtractMemories", "PreviewImport", "CommitImport", "RetryCommit",
			"RetryExtraction", "CancelImport", "ImportProgress", "PreviewStatus", "ImportStatus",
			"ImportResult", "ImportWarnings", "DownloadImportBackup", "ImportFileDialog", "ReplaceDialog"]:
		check(page.get_node_or_null("%" + name) != null, "import control exists: " + name)
	check(page.get_node("%CharacterId").text == "luotianyi", "character id defaults to luotianyi")
	check(page.get_node("%SourceFormat").get_items().size() == 5, "source format offers auto/native/chatgpt/sillytavern/generic")
	check(page.get_node("%ImportScope").get_items().size() == 3, "import scope offers all/chat/memory")
	check(page.get_node("%ImportMode").get_items().size() == 2, "import mode offers merge/replace")
	check(page.get_node("%CommitImport").disabled, "commit starts disabled until preview")


func _check_preview(page: Control, controller: FakeController) -> void:
	controller.preview_responses = [_ok({
		"preview_id": "pv-1", "scope": "all", "source_format": "native",
		"counts": {"conversations": 2, "memories": 3, "media": 1},
		"warnings": ["已跳过 1 条空记录"],
	})]
	var source := _temp.path_join("import.zip")
	page.get_node("%ImportFileDialog").file_selected.emit(source)
	await process_frame
	check(page.get_node("%ImportPath").text == source, "file selection updates the import path")
	page.get_node("%PreviewImport").pressed.emit()
	await create_timer(0.05).timeout
	check(controller.preview_calls.size() == 1, "preview reaches the controller")
	var args: Array = controller.preview_calls.back()
	check(args[0] == source, "preview forwards the selected file")
	check(args[1].get("source_format") == "auto" and args[1].get("scope") == "all"
		and args[1].get("character_id") == "luotianyi", "preview forwards options")
	check(page.get_node("%PreviewStatus").text.contains("记录 2"), "preview shows counts")
	check(page.get_node("%ImportWarnings").text.contains("跳过 1 条空记录"), "preview shows warnings")
	check(not page.get_node("%CommitImport").disabled, "commit becomes available after preview")


func _check_merge_and_replace(page: Control, controller: FakeController) -> void:
	_select_metadata(page.get_node("%ImportMode"), "merge")
	controller.commit_responses = [_ok({
		"success": true, "committed": true,
		"imported": {"conversations": 2, "memories": 3, "media": 1},
		"skipped": {"conversations": 0, "memories": 0, "media": 0},
		"extraction": {"status": "not_requested", "memories": 0},
	})]
	page.get_node("%CommitImport").pressed.emit()
	await create_timer(0.05).timeout
	var merge_call: Array = controller.commit_calls.back()
	check(merge_call[1] == "merge" and merge_call[2] == false, "merge submits without replacement confirmation")

	controller.preview_responses = [_ok({"preview_id": "pv-2", "scope": "all", "counts": {}})]
	await page.preview_from(_temp.path_join("import.zip"))
	_select_metadata(page.get_node("%ImportMode"), "replace")
	var before := controller.commit_calls.size()
	page.get_node("%CommitImport").pressed.emit()
	await process_frame
	var dialog: Window = page.get_node("%ReplaceDialog")
	check(dialog.visible, "replace mode opens a second confirmation")
	check(controller.commit_calls.size() == before, "replace does not submit before confirmation")
	check(dialog.get_cancel_button() == dialog.get_node("%Cancel"), "replace confirmation focuses an explicit cancel button")
	dialog.get_cancel_button().pressed.emit()
	await process_frame
	check(controller.commit_calls.size() == before, "cancelling replacement never submits")
	page.get_node("%CommitImport").pressed.emit()
	await process_frame
	dialog.get_ok_button().pressed.emit()
	await create_timer(0.05).timeout
	var replace_call: Array = controller.commit_calls.back()
	check(replace_call[1] == "replace" and replace_call[2] == true, "confirmed replacement submits confirm=true")


func _check_busy_commit(page: Control, controller: FakeController) -> void:
	_select_metadata(page.get_node("%ImportMode"), "merge")
	controller.preview_responses = [_ok({"preview_id": "pv-3", "scope": "all", "counts": {}})]
	await page.preview_from(_temp.path_join("busy.zip"))
	controller.hold = true
	controller.commit_responses = [_ok({
		"success": true, "committed": true,
		"imported": {}, "skipped": {}, "extraction": {"status": "not_requested"},
	})]
	page.commit_now()
	await create_timer(0.05).timeout
	check(page.get_node("%CancelImport").disabled, "commit phase disables cancel")
	check(page.get_node("%ImportStatus").text.contains("无法取消"), "commit phase explains cancellation is impossible")
	check(controller.cancel_calls == 0, "commit never sends a fake cancel")
	controller.hold = false
	controller.release()
	await create_timer(0.05).timeout


func _check_success_result(page: Control, controller: FakeController) -> void:
	controller.preview_responses = [_ok({"preview_id": "pv-4", "scope": "all", "counts": {}})]
	await page.preview_from(_temp.path_join("success.zip"))
	controller.commit_responses = [_ok({
		"success": true, "committed": true,
		"imported": {"conversations": 4, "memories": 2, "media": 1},
		"skipped": {"conversations": 1, "memories": 0, "media": 0},
		"extraction": {"status": "succeeded", "memories": 2},
	})]
	await page.commit_now()
	var text: String = page.get_node("%ImportResult").text
	check(text.contains("导入结果：成功") and text.contains("已提交：是"), "result shows success and committed")
	check(text.contains("导入：记录 4") and text.contains("跳过：记录 1"), "result shows imported and skipped counts")
	check(text.contains("记忆提取：成功"), "result shows extraction status")
	check(page.get_node("%ImportStatus").text.contains("导入完成"), "success status is explicit")


func _check_extraction_retry(page: Control, controller: FakeController) -> void:
	controller.preview_responses = [_ok({"preview_id": "pv-5", "scope": "all", "counts": {}})]
	await page.preview_from(_temp.path_join("extract.zip"))
	controller.commit_responses = [_ok({
		"success": true, "committed": true,
		"imported": {"conversations": 1}, "skipped": {},
		"extraction": {"status": "failed", "memories": 0, "error": "模型暂不可用"},
	})]
	await page.commit_now()
	check(page.get_node("%RetryExtraction").visible, "failed extraction offers retry")
	check(page.get_node("%ImportResult").text.contains("失败（聊天保留）"), "failed extraction is distinguished from import failure")
	var previews_before := controller.preview_calls.size()
	controller.commit_responses = [_ok({
		"success": true, "committed": true,
		"imported": {}, "skipped": {},
		"extraction": {"status": "succeeded", "memories": 3},
	})]
	page.get_node("%RetryExtraction").pressed.emit()
	await create_timer(0.05).timeout
	check(controller.preview_calls.size() == previews_before, "extraction retry reuses the preview instead of re-importing")
	var retry_call: Array = controller.commit_calls.back()
	check(retry_call[0] == "pv-5" and retry_call[3] == true, "extraction retry reuses preview id with extract=true")


func _check_conflict_retry(page: Control, controller: FakeController) -> void:
	controller.preview_responses = [_ok({"preview_id": "pv-6", "scope": "all", "counts": {}})]
	await page.preview_from(_temp.path_join("conflict.zip"))
	controller.commit_responses = [{
		"ok": false, "code": "TRANSFER_CONFLICT", "status": 409, "detail": "",
		"data": {"backup_id": "bk-9", "retryable": true, "committed": false},
	}]
	await page.commit_now()
	check(page.get_node("%ImportStatus").text.contains("服务器正忙"), "409 is reported as busy")
	check(page.get_node("%RetryCommit").visible, "409 offers commit retry")
	check(page.get_node("%DownloadImportBackup").visible, "409 keeps the backup id downloadable")
	controller.commit_responses = [_ok({
		"success": true, "committed": true, "imported": {}, "skipped": {},
		"extraction": {"status": "not_requested"},
	})]
	page.get_node("%RetryCommit").pressed.emit()
	await create_timer(0.05).timeout
	var retry_call: Array = controller.commit_calls.back()
	check(retry_call[0] == "pv-6", "409 retry reuses the same preview id")
	check(page.get_node("%ImportStatus").text.contains("导入完成"), "retry after 409 succeeds")


func _check_failed_backup(page: Control, controller: FakeController) -> void:
	controller.preview_responses = [_ok({"preview_id": "pv-7", "scope": "all", "counts": {}})]
	await page.preview_from(_temp.path_join("failed.zip"))
	controller.commit_responses = [{
		"ok": false, "code": "IMPORT_NOT_COMMITTED", "status": 500,
		"detail": "导入未完成",
		"data": {"success": false, "committed": false, "failed_phase": "apply",
			"backup_id": "bk-10", "rollback_error": ""},
	}]
	await page.commit_now()
	check(page.get_node("%ImportResult").text.contains("失败阶段：apply"), "failed phase is shown")
	check(page.get_node("%DownloadImportBackup").visible, "failed commit keeps backup download")
	controller.backup_responses = [_ok({"path": _temp.path_join("failure-backup.zip")})]
	page.get_node("%DownloadImportBackup").pressed.emit()
	page.get_node("%BackupFileDialog").file_selected.emit(_temp.path_join("failure-backup.zip"))
	await create_timer(0.05).timeout
	var backup: Array = controller.backup_calls.back()
	check(backup[0] == "bk-10", "failed commit backup downloads the retained id")


func _check_reconnect_on_restore_failure(page: Control, controller: FakeController) -> void:
	_reconnected = false
	controller.preview_responses = [_ok({"preview_id": "pv-8", "scope": "all", "counts": {}})]
	await page.preview_from(_temp.path_join("restore.zip"))
	controller.commit_responses = [{
		"ok": false, "code": "IMPORT_NOT_COMMITTED", "status": 500,
		"detail": "恢复失败",
		"data": {"success": false, "committed": false, "failed_phase": "restore",
			"rollback_error": "restore failed"},
	}]
	await page.commit_now()
	check(_reconnected, "restore failure requests a reconnect")


func _select_metadata(option: Control, value: String) -> void:
	if option != null and option.has_method("set_selected_id"):
		option.set_selected_id(value)
		option.activated.emit(value)


func _ok(data: Dictionary) -> Dictionary:
	return {"ok": true, "code": "OK", "status": 200, "detail": "", "data": data}


func remove_folder(path: String) -> void:
	if not DirAccess.dir_exists_absolute(path):
		return
	for directory in DirAccess.get_directories_at(path):
		remove_folder(path.path_join(directory))
	for file in DirAccess.get_files_at(path):
		DirAccess.remove_absolute(path.path_join(file))
	DirAccess.remove_absolute(path)
