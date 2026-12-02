extends SceneTree
## 导出 UI：fake controller + 真实场景，不访问网络。

var failures: Array[String] = []
var _temp := ""


class FakeController:
	extends Node
	signal changed(state: Dictionary)
	signal released

	var export_calls: Array = []
	var backup_calls: Array = []
	var cancel_calls := 0
	var export_responses: Array = []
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

	func export(scope: String, format: String, destination: String, directory: bool = false) -> Dictionary:
		export_calls.append([scope, format, destination, directory])
		_state = {"busy": true, "phase": "export", "code": "", "detail": "", "progress_bytes": 0}
		changed.emit(get_state())
		if hold:
			await released
		var response: Dictionary = _take(export_responses, _ok({"path": destination}))
		_state = {"busy": false, "phase": "done" if response.ok else "error",
			"code": response.code, "detail": response.detail, "progress_bytes": 0}
		_result = response.duplicate(true)
		changed.emit(get_state())
		return response

	func download_backup(backup_id: String, destination: String, directory: bool = false) -> Dictionary:
		backup_calls.append([backup_id, destination, directory])
		_state = {"busy": true, "phase": "backup", "code": "", "detail": "", "progress_bytes": 0}
		changed.emit(get_state())
		if hold:
			await released
		var response: Dictionary = _take(backup_responses, _ok({"path": destination, "bytes": 10}))
		_state = {"busy": false, "phase": "done" if response.ok else "error",
			"code": response.code, "detail": response.detail, "progress_bytes": 0}
		_result = response.duplicate(true)
		changed.emit(get_state())
		return response

	func cancel() -> void:
		cancel_calls += 1
		_state = {"busy": false, "phase": "cancelled", "code": "CANCELLED",
			"detail": "操作已取消", "progress_bytes": 0}
		changed.emit(get_state())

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
	_temp = OS.get_temp_dir().path_join("agentluo-export-ui-" + str(Time.get_ticks_usec()))
	DirAccess.make_dir_recursive_absolute(_temp)
	var controller := FakeController.new()
	var page = load("res://scenes/ui/settings/transfer_page.tscn").instantiate()
	root.add_child(page)
	page.setup(controller)
	controller.hold = false
	await process_frame
	_check_authored_controls(page)
	await _check_scope_and_format_matrix(page, controller)
	await _check_dialog_branches(page, controller)
	await _check_cancel(page, controller)
	await _check_conflict_and_retry(page, controller)
	await _check_disk_failure(page, controller)
	await _check_backup(page, controller)
	page.queue_free()
	controller.queue_free()
	remove_folder(_temp)
	print("Data export UI: ", "PASS" if failures.is_empty() else "FAIL")
	quit(0 if failures.is_empty() else 1)


func _check_authored_controls(page: Control) -> void:
	for name in ["ExportScope", "ExportFormat", "ChooseExportLocation", "Export", "RetryExport",
			"CancelExport", "ExportProgress", "ExportStatus", "DownloadExportBackup",
			"ExportFileDialog", "ExportDirectoryDialog", "BackupFileDialog"]:
		check(page.get_node_or_null("%" + name) != null, "export control exists: " + name)
	check(page.get_node("%ExportScope").get_items().size() == 3, "export scope offers all/chat/memory")
	check(page.get_node("%ExportFormat").get_items().size() == 4, "export format offers zip/directory/markdown/txt")
	check(page.get_node("%ExportFileDialog").file_mode == FileDialog.FILE_MODE_SAVE_FILE,
		"file export uses a save dialog")
	check(page.get_node("%ExportDirectoryDialog").file_mode == FileDialog.FILE_MODE_OPEN_DIR,
		"directory export uses a directory dialog")


func _check_scope_and_format_matrix(page: Control, controller: FakeController) -> void:
	for scope in ["all", "chat", "memory"]:
		for format in ["zip", "directory", "markdown", "txt"]:
			_select_metadata(page.get_node("%ExportScope"), scope)
			_select_metadata(page.get_node("%ExportFormat"), format)
			controller.export_responses = [_ok({"path": _temp.path_join("%s-%s" % [scope, format])})]
			var result: Dictionary = await page.export_to(_temp.path_join("%s-%s" % [scope, format]))
			check(result.ok, "export completes: %s/%s" % [scope, format])
			var call: Array = controller.export_calls.back()
			check(call[0] == scope and call[1] == ("zip" if format == "directory" else format),
				"export forwards scope and wire format: %s/%s" % [scope, format])
			check(call[3] == (format == "directory"), "only directory package sets directory mode: " + format)


func _check_dialog_branches(page: Control, controller: FakeController) -> void:
	_select_metadata(page.get_node("%ExportScope"), "chat")
	_select_metadata(page.get_node("%ExportFormat"), "txt")
	controller.export_responses = [_ok({"path": _temp.path_join("chat.txt")})]
	var before := controller.export_calls.size()
	page.get_node("%ExportFileDialog").file_selected.emit(_temp.path_join("chat.txt"))
	await process_frame
	check(controller.export_calls.size() == before + 1, "file dialog selection starts an export")
	var file_call: Array = controller.export_calls.back()
	check(file_call[2] == _temp.path_join("chat.txt") and file_call[3] == false,
		"file dialog exports to the selected file")

	_select_metadata(page.get_node("%ExportFormat"), "directory")
	controller.export_responses = [_ok({"path": _temp.path_join("folder")})]
	before = controller.export_calls.size()
	page.get_node("%ExportDirectoryDialog").dir_selected.emit(_temp)
	await process_frame
	check(controller.export_calls.size() == before + 1, "directory dialog selection starts an export")
	var directory_call: Array = controller.export_calls.back()
	check(directory_call[3] == true and str(directory_call[2]).begins_with(_temp),
		"directory dialog exports an unpacked directory under the chosen parent")


func _check_cancel(page: Control, controller: FakeController) -> void:
	_select_metadata(page.get_node("%ExportFormat"), "zip")
	controller.hold = true
	controller.export_responses = [_failure("CANCELLED", "操作已取消")]
	page.export_to(_temp.path_join("cancelled.zip"))
	await create_timer(0.05).timeout
	check(page.get_node("%CancelExport").disabled == false, "cancel is available while exporting")
	page.get_node("%CancelExport").pressed.emit()
	await process_frame
	check(controller.cancel_calls == 1, "export cancel reaches the controller")
	controller.hold = false
	controller.release()
	await create_timer(0.05).timeout
	check(page.get_node("%ExportStatus").text.contains("取消"), "cancelled export is reported")
	check(page.get_node("%RetryExport").visible, "cancelled export offers retry")


func _check_conflict_and_retry(page: Control, controller: FakeController) -> void:
	_select_metadata(page.get_node("%ExportFormat"), "zip")
	controller.export_responses = [_failure("DESTINATION_EXISTS", "目录包的目标已存在", 0)]
	await page.export_to(_temp.path_join("exists.zip"))
	check(page.get_node("%RetryExport").visible, "file conflict offers retry")
	check(page.get_node("%ExportStatus").text.contains("已存在"), "file conflict explains the destination clash")
	controller.export_responses = [_ok({"path": _temp.path_join("exists.zip")})]
	page.get_node("%RetryExport").pressed.emit()
	await create_timer(0.05).timeout
	check(page.get_node("%ExportStatus").text.begins_with("已保存"), "retry after conflict succeeds")


func _check_disk_failure(page: Control, controller: FakeController) -> void:
	controller.export_responses = [_failure("IO_ERROR", "无法创建下载临时文件", 0)]
	await page.export_to(_temp.path_join("disk.zip"))
	check(page.get_node("%ExportStatus").text.contains("磁盘"), "disk failure is explained")
	check(page.get_node("%RetryExport").visible, "disk failure offers retry")


func _check_backup(page: Control, controller: FakeController) -> void:
	controller.export_responses = [_ok({"path": _temp.path_join("with-backup.zip"), "backup_id": "bk_1"})]
	await page.export_to(_temp.path_join("with-backup.zip"))
	check(page.get_node("%DownloadExportBackup").visible, "export response backup id exposes download")
	controller.backup_responses = [_ok({"path": _temp.path_join("backup.zip")})]
	page.get_node("%DownloadExportBackup").pressed.emit()
	page.get_node("%BackupFileDialog").file_selected.emit(_temp.path_join("backup.zip"))
	await create_timer(0.05).timeout
	var call: Array = controller.backup_calls.back()
	check(call[0] == "bk_1" and call[1] == _temp.path_join("backup.zip"),
		"backup button downloads the exposed backup id")


func _select_metadata(option: Control, value: String) -> void:
	if option != null and option.has_method("set_selected_id"):
		option.set_selected_id(value)
		option.activated.emit(value)


func _ok(data: Dictionary) -> Dictionary:
	return {"ok": true, "code": "OK", "status": 200, "detail": "", "data": data}


func _failure(code: String, detail: String, status: int = 0) -> Dictionary:
	return {"ok": false, "code": code, "status": status, "detail": detail, "data": {}}


func remove_folder(path: String) -> void:
	if not DirAccess.dir_exists_absolute(path):
		return
	for directory in DirAccess.get_directories_at(path):
		remove_folder(path.path_join(directory))
	for file in DirAccess.get_files_at(path):
		DirAccess.remove_absolute(path.path_join(file))
	DirAccess.remove_absolute(path)
