extends MarginContainer
## 聊天与记忆迁移页：只调用 DataTransferController，不直接发 HTTP。

signal reconnect_requested

const FORMAT_SUFFIX := {"zip": "zip", "markdown": "md", "txt": "txt"}
const SCOPE_LABELS := {
	"all": "聊天与记忆",
	"chat": "聊天与关联媒体",
	"memory": "长期记忆、画像与聊天偏好",
}
const SOURCE_LABELS := {
	"auto": "自动识别",
	"native": "本项目恢复包",
	"chatgpt": "ChatGPT",
	"sillytavern": "SillyTavern",
	"generic": "通用文字记录",
}
const EXTRACTION_LABELS := {
	"not_requested": "未请求",
	"succeeded": "成功",
	"failed": "失败（聊天保留）",
	"unavailable": "不可用（聊天保留）",
}

var _controller: Node
var _session_provider: Callable
var _session_identity := ""
var _busy := false
var _busy_phase := ""
var _last_export_destination := ""
var _last_export_directory := false
var _last_import_path := ""
var _export_backup_id := ""
var _import_backup_id := ""
var _backup_target := ""
var _last_commit_mode := "merge"
var _last_commit_confirm := false
var _last_commit_extract := false
var _replace_pending := false


func setup(controller: Node, session_provider: Callable = Callable()) -> void:
	_controller = controller
	_session_provider = session_provider
	if is_node_ready():
		_bind_controller()


func set_session_provider(provider: Callable) -> void:
	_session_provider = provider
	if is_node_ready():
		refresh_session()


func set_session(session: Dictionary) -> void:
	var identity := "%s\n%s" % [
		str(session.get("server", "")),
		str(session.get("message_token", "")),
	]
	if identity == _session_identity:
		return
	_session_identity = identity
	_clear_preview_view()
	if _controller != null and _controller.has_method("start"):
		_controller.start(session)
	_refresh_controls()


func refresh_session() -> void:
	if _session_provider.is_valid():
		var session: Variant = _session_provider.call()
		if session is Dictionary:
			set_session(session)


func _ready() -> void:
	_populate_options()
	%ChooseExportLocation.pressed.connect(_choose_export_location)
	%Export.pressed.connect(func(): _export())
	%RetryExport.pressed.connect(_retry_export)
	%CancelExport.pressed.connect(_cancel_export)
	%DownloadExportBackup.pressed.connect(func(): _open_backup_dialog("export"))
	%ExportFileDialog.file_selected.connect(_on_export_file_selected)
	%ExportDirectoryDialog.dir_selected.connect(_on_export_dir_selected)
	%ChooseImportFile.pressed.connect(_choose_import_file)
	%ImportFileDialog.file_selected.connect(_on_import_file_selected)
	%PreviewImport.pressed.connect(func(): _preview_import())
	%CommitImport.pressed.connect(func(): _commit())
	%RetryCommit.pressed.connect(func(): _retry_commit())
	%RetryExtraction.pressed.connect(func(): _retry_extraction())
	%CancelImport.pressed.connect(_cancel_import)
	%DownloadImportBackup.pressed.connect(func(): _open_backup_dialog("import"))
	%BackupFileDialog.file_selected.connect(_on_backup_file_selected)
	%ReplaceDialog.confirmed.connect(_on_replace_confirmed)
	%ReplaceDialog.canceled.connect(func(): _replace_pending = false)
	%ExportFormat.item_selected.connect(func(_index): _on_export_format_changed())
	visibility_changed.connect(func():
		if is_visible_in_tree():
			refresh_session())
	_bind_controller()
	_refresh_controls()


func _populate_options() -> void:
	if %ExportScope.item_count == 0:
		for value in ["all", "chat", "memory"]:
			%ExportScope.add_item(SCOPE_LABELS[value])
			%ExportScope.set_item_metadata(%ExportScope.item_count - 1, value)
	if %ExportFormat.item_count == 0:
		for pair in [["zip", "ZIP 压缩包"], ["directory", "目录包（解包到目录）"],
				["markdown", "Markdown"], ["txt", "纯文本 TXT"]]:
			%ExportFormat.add_item(pair[1])
			%ExportFormat.set_item_metadata(%ExportFormat.item_count - 1, pair[0])
	if %SourceFormat.item_count == 0:
		for value in ["auto", "native", "chatgpt", "sillytavern", "generic"]:
			%SourceFormat.add_item(SOURCE_LABELS[value])
			%SourceFormat.set_item_metadata(%SourceFormat.item_count - 1, value)
	if %ImportScope.item_count == 0:
		for value in ["all", "chat", "memory"]:
			%ImportScope.add_item(SCOPE_LABELS[value])
			%ImportScope.set_item_metadata(%ImportScope.item_count - 1, value)
	if %ImportMode.item_count == 0:
		%ImportMode.add_item("合并（保留现有内容）")
		%ImportMode.set_item_metadata(0, "merge")
		%ImportMode.add_item("替换（覆盖所选范围）")
		%ImportMode.set_item_metadata(1, "replace")
	%ExportScope.selected = 0
	%ExportFormat.selected = 0
	%SourceFormat.selected = 0
	%ImportScope.selected = 0
	%ImportMode.selected = 0
	%CharacterId.text = "luotianyi"


func _bind_controller() -> void:
	if _controller == null:
		_set_unavailable("迁移服务暂不可用。")
		return
	if _controller.has_signal("changed") and not _controller.changed.is_connected(_on_controller_changed):
		_controller.changed.connect(_on_controller_changed)
	if is_visible_in_tree():
		refresh_session()
	_refresh_controls()


func _set_unavailable(text: String) -> void:
	_busy = false
	_busy_phase = ""
	%ExportStatus.text = text
	%ImportStatus.text = text
	%ChooseExportLocation.disabled = true
	%ChooseImportFile.disabled = true
	%Export.disabled = true
	%PreviewImport.disabled = true
	%CommitImport.disabled = true
	%CancelExport.disabled = true
	%CancelImport.disabled = true
	%RetryExport.visible = false
	%RetryCommit.visible = false
	%RetryExtraction.visible = false
	%DownloadExportBackup.visible = false
	%DownloadImportBackup.visible = false


func _on_controller_changed(state: Dictionary) -> void:
	_busy = bool(state.get("busy", false))
	_busy_phase = str(state.get("phase", ""))
	if _busy:
		_apply_busy_state()
	else:
		%ExportProgress.visible = false
		%ImportProgress.visible = false
		%CancelExport.disabled = true
		%CancelImport.disabled = true
	_refresh_controls()


func _apply_busy_state() -> void:
	var progress := int(_controller.get_state().get("progress_bytes", 0)) if _controller != null else 0
	match _busy_phase:
		"export":
			%ExportProgress.visible = true
			%ExportProgress.indeterminate = true
			%ExportStatus.text = "正在导出…已接收 %s" % _format_bytes(progress)
			%CancelExport.disabled = false
			%CancelImport.disabled = true
		"backup":
			%ExportProgress.visible = true
			%ExportProgress.indeterminate = true
			%ExportStatus.text = "正在下载备份…已接收 %s" % _format_bytes(progress)
			%CancelExport.disabled = false
			%CancelImport.disabled = true
		"preview":
			%ImportProgress.visible = true
			%ImportProgress.indeterminate = true
			%ImportStatus.text = "正在上传并预览，不会写入聊天或记忆…"
			%CancelImport.disabled = false
			%CancelExport.disabled = true
		"commit":
			%ImportProgress.visible = true
			%ImportProgress.indeterminate = true
			%ImportStatus.text = "正在提交导入…提交开始后无法取消，请等待结果。"
			%CancelImport.disabled = true
			%CancelExport.disabled = true


func _refresh_controls() -> void:
	var available := _controller != null
	var has_preview: bool = available \
		and bool(_controller.has_method("has_preview")) \
		and bool(_controller.has_preview())
	var committing := _busy and _busy_phase == "commit"
	%ChooseExportLocation.disabled = not available or _busy
	%Export.disabled = not available or _busy
	%ExportScope.disabled = not available or _busy
	%ExportFormat.disabled = not available or _busy
	%CancelExport.disabled = not available or not _busy or committing
	%ChooseImportFile.disabled = not available or _busy
	%SourceFormat.disabled = not available or _busy
	%ImportScope.disabled = not available or _busy
	%ImportMode.disabled = not available or _busy
	%CharacterId.editable = available and not _busy
	%ExtractMemories.disabled = not available or _busy or not has_preview
	%PreviewImport.disabled = not available or _busy or _last_import_path.is_empty()
	%CommitImport.disabled = not available or _busy or not has_preview
	%CancelImport.disabled = not available or not _busy or committing
	%RetryExport.disabled = not available or _busy
	%RetryCommit.disabled = not available or _busy or not has_preview
	%RetryExtraction.disabled = not available or _busy or not has_preview
	%DownloadExportBackup.disabled = not available or _busy or _export_backup_id.is_empty()
	%DownloadImportBackup.disabled = not available or _busy or _import_backup_id.is_empty()
	%DownloadExportBackup.visible = not _export_backup_id.is_empty()
	%DownloadImportBackup.visible = not _import_backup_id.is_empty()


func _on_export_format_changed() -> void:
	var format := _selected_data(%ExportFormat)
	_last_export_destination = ""
	if format == "directory":
		%ExportStatus.text = "目录包会先请求 ZIP，再在本地解包到所选目录。"
	elif format in FORMAT_SUFFIX:
		%ExportStatus.text = ""


func _choose_export_location() -> void:
	if _controller == null or _busy:
		return
	var format := _selected_data(%ExportFormat)
	if format == "directory":
		%ExportDirectoryDialog.popup_centered_ratio(0.7)
		return
	var scope := _selected_data(%ExportScope)
	%ExportFileDialog.current_file = "agentluo-%s.%s" % [scope, FORMAT_SUFFIX.get(format, "zip")]
	%ExportFileDialog.popup_centered_ratio(0.7)


func _on_export_file_selected(path: String) -> void:
	await _export_to(path, false)


func _on_export_dir_selected(directory: String) -> void:
	var scope := _selected_data(%ExportScope)
	var stamp := Time.get_datetime_string_from_system().replace("-", "").replace(":", "").replace("T", "-")
	await _export_to(directory.path_join("agentluo-%s-%s" % [scope, stamp]), true)


func _export() -> void:
	if _last_export_destination.is_empty():
		_choose_export_location()
		return
	await _export_to(_last_export_destination, _last_export_directory)


func export_to(destination: String) -> Dictionary:
	return await _export_to(destination, _selected_data(%ExportFormat) == "directory")


func _export_to(destination: String, directory: bool) -> Dictionary:
	if _controller == null:
		return _local_failure("NOT_READY", "迁移服务暂不可用。")
	var scope := _selected_data(%ExportScope)
	var selected_format := _selected_data(%ExportFormat)
	var format := "zip" if selected_format == "directory" else selected_format
	_last_export_destination = destination
	_last_export_directory = directory
	_busy = true
	_busy_phase = "export"
	%ExportProgress.visible = true
	%ExportProgress.indeterminate = true
	%ExportStatus.text = "正在导出…"
	%RetryExport.visible = false
	_refresh_controls()
	var result: Dictionary = await _controller.export(scope, format, destination, directory)
	_apply_export_result(result)
	return result


func _apply_export_result(result: Dictionary) -> void:
	_busy = false
	_busy_phase = ""
	%ExportProgress.visible = false
	var code := str(result.get("code", ""))
	var data: Dictionary = result.get("data", {})
	if bool(result.get("ok", false)):
		var path := str(data.get("path", _last_export_destination))
		%ExportStatus.text = "已保存：%s" % path
		%RetryExport.visible = false
		var backup_id := str(data.get("backup_id", ""))
		if backup_id.is_empty():
			backup_id = str(_controller.get_result().get("data", {}).get("backup_id", ""))
		_set_export_backup(backup_id)
	elif code == "CANCELLED":
		%ExportStatus.text = "导出已取消。"
		%RetryExport.visible = true
	else:
		%ExportStatus.text = "导出失败：%s" % _friendly_error(code, str(result.get("detail", "")))
		%RetryExport.visible = true
	_refresh_controls()


func _set_export_backup(backup_id: String) -> void:
	_export_backup_id = backup_id if _safe_id(backup_id) else ""
	%DownloadExportBackup.visible = not _export_backup_id.is_empty()
	_refresh_controls()


func _retry_export() -> void:
	if _last_export_destination.is_empty():
		_choose_export_location()
		return
	await _export_to(_last_export_destination, _last_export_directory)


func _cancel_export() -> void:
	if _controller == null or not _busy or _busy_phase == "commit":
		return
	_controller.cancel()
	%ExportStatus.text = "正在取消导出…"


func _choose_import_file() -> void:
	if _controller == null or _busy:
		return
	%ImportFileDialog.popup_centered_ratio(0.7)


func _on_import_file_selected(path: String) -> void:
	_last_import_path = path
	%ImportPath.text = path
	%ImportPath.tooltip_text = path
	_clear_preview_view()
	_refresh_controls()


func preview_from(path: String) -> Dictionary:
	if _controller == null:
		return _local_failure("NOT_READY", "迁移服务暂不可用。")
	if path.is_empty():
		return _local_failure("INVALID_SOURCE", "请选择要导入的文件。")
	_last_import_path = path
	%ImportPath.text = path
	%ImportPath.tooltip_text = path
	var options := {
		"source_format": _selected_data(%SourceFormat),
		"scope": _selected_data(%ImportScope),
		"character_id": %CharacterId.text.strip_edges(),
	}
	_busy = true
	_busy_phase = "preview"
	%ImportProgress.visible = true
	%ImportProgress.indeterminate = true
	%ImportStatus.text = "正在上传并预览，不会写入聊天或记忆…"
	%PreviewStatus.text = ""
	%ImportWarnings.text = ""
	%RetryExtraction.visible = false
	%RetryCommit.visible = false
	_refresh_controls()
	var result: Dictionary = await _controller.preview_import(path, options)
	_apply_preview_result(result)
	return result


func _preview_import() -> void:
	await preview_from(_last_import_path)


func _apply_preview_result(result: Dictionary) -> void:
	_busy = false
	_busy_phase = ""
	%ImportProgress.visible = false
	var code := str(result.get("code", ""))
	var data: Dictionary = result.get("data", {})
	if bool(result.get("ok", false)):
		var counts: Dictionary = data.get("counts", {})
		%PreviewStatus.text = "预览完成：来源 %s；范围 %s；%s。" % [
			SOURCE_LABELS.get(str(data.get("source_format", "")), str(data.get("source_format", "-"))),
			SCOPE_LABELS.get(str(data.get("scope", "")), str(data.get("scope", ""))),
			_counts_text(counts),
		]
		var warnings: Variant = data.get("warnings", [])
		var lines: Array[String] = []
		if warnings is Array:
			for warning in warnings:
				lines.append(str(warning))
		%ImportWarnings.text = "警告：\n" + "\n".join(lines) if not lines.is_empty() else "未报告警告。"
		%ImportStatus.text = "预览完成，请核对实际范围后选择合并或替换。"
		%CommitImport.text = "确认导入"
		%RetryCommit.visible = false
		%ExtractMemories.button_pressed = false
		_import_backup_id = ""
		%DownloadImportBackup.visible = false
	elif code == "CANCELLED":
		%ImportStatus.text = "预览已取消。"
	else:
		%ImportStatus.text = "预览失败：%s" % _friendly_error(code, str(result.get("detail", "")))
		%PreviewStatus.text = ""
	_refresh_controls()


func _commit() -> void:
	if _controller == null or not _controller.has_preview():
		%ImportStatus.text = "请先预览要导入的文件。"
		return
	var mode := _selected_data(%ImportMode)
	if mode == "replace":
		_replace_pending = true
		var scope := _selected_data(%ImportScope)
		%ReplaceDialog.dialog_text = (
			"即将替换当前账号的【%s】。\n"
			+ "服务器会先创建可下载的恢复包，再替换此范围；其他范围保持不变。\n"
			+ "提交开始后无法取消，请暂停聊天并等待结果。是否继续？"
		) % SCOPE_LABELS.get(scope, scope)
		%ReplaceDialog.popup_centered()
		return
	await _run_commit(mode, false, %ExtractMemories.button_pressed)


func _on_replace_confirmed() -> void:
	if not _replace_pending:
		return
	_replace_pending = false
	await _run_commit("replace", true, %ExtractMemories.button_pressed)


func _run_commit(mode: String, confirm: bool, extract: bool) -> Dictionary:
	_last_commit_mode = mode
	_last_commit_confirm = confirm
	_last_commit_extract = extract
	_busy = true
	_busy_phase = "commit"
	%ImportProgress.visible = true
	%ImportProgress.indeterminate = true
	%ImportStatus.text = "正在提交导入…提交开始后无法取消，请等待结果。"
	%RetryCommit.visible = false
	%RetryExtraction.visible = false
	%CancelImport.disabled = true
	_refresh_controls()
	var result: Dictionary = await _controller.commit_import("", mode, confirm, extract)
	_apply_commit_result(result)
	return result


func commit_now() -> Dictionary:
	if _controller == null or not _controller.has_preview():
		%ImportStatus.text = "请先预览要导入的文件。"
		return _local_failure("INVALID_PREVIEW", "请先预览要导入的文件。")
	var mode := _selected_data(%ImportMode)
	if mode == "replace":
		_commit()
		return {"ok": false, "code": "CONFIRMATION_PENDING", "status": 0, "detail": "", "data": {}}
	return await _run_commit(mode, false, %ExtractMemories.button_pressed)


func _retry_commit() -> void:
	await _run_commit(_last_commit_mode, _last_commit_confirm, _last_commit_extract)


func _retry_extraction() -> void:
	if _controller == null or not _controller.has_preview():
		%ImportStatus.text = "无法重试提取：请重新预览后再导入。"
		%RetryExtraction.visible = false
		return
	await _run_commit(_last_commit_mode, _last_commit_confirm, true)


func _apply_commit_result(result: Dictionary) -> void:
	_busy = false
	_busy_phase = ""
	%ImportProgress.visible = false
	var data: Dictionary = result.get("data", {})
	var code := str(result.get("code", ""))
	var success := bool(data.get("success", false))
	var committed := bool(data.get("committed", false))
	var failed_phase := str(data.get("failed_phase", ""))
	var extraction: Dictionary = data.get("extraction", {}) if data.get("extraction") is Dictionary else {}
	var extraction_status := str(extraction.get("status", "not_requested"))
	var backup_id := str(data.get("backup_id", ""))
	if backup_id.is_empty() and _controller != null:
		backup_id = str(_controller.get_result().get("data", {}).get("backup_id", ""))
	_import_backup_id = backup_id if _safe_id(backup_id) else ""
	%ImportResult.text = _commit_result_text(data, success, committed, failed_phase, extraction, extraction_status)
	if bool(result.get("ok", false)) and committed:
		if extraction_status in ["failed", "unavailable"]:
			%ImportStatus.text = "聊天导入成功，记忆提取未完成；可重试提取。"
			%RetryExtraction.visible = true
		else:
			%ImportStatus.text = "导入完成。已请求重新连接并刷新历史。"
			%RetryExtraction.visible = false
		%RetryCommit.visible = false
		%CommitImport.text = "确认导入"
		reconnect_requested.emit()
	elif code == "TRANSFER_CONFLICT":
		%ImportStatus.text = "服务器正忙（409），本次导入未确认完成；可重试。"
		%RetryCommit.visible = _controller != null and _controller.has_preview()
	elif code == "CANCELLED":
		%ImportStatus.text = "导入已取消。"
		%RetryCommit.visible = _controller != null and _controller.has_preview()
	else:
		%ImportStatus.text = "导入未完成：%s" % _friendly_error(code, str(result.get("detail", "")))
		%RetryCommit.visible = _controller != null and _controller.has_preview()
		%RetryExtraction.visible = extraction_status in ["failed", "unavailable"]
		if failed_phase in ["restore", "rollback"] or not str(data.get("rollback_error", "")).is_empty():
			reconnect_requested.emit()
	%DownloadImportBackup.visible = not _import_backup_id.is_empty()
	_refresh_controls()


func _commit_result_text(
	data: Dictionary,
	success: bool,
	committed: bool,
	failed_phase: String,
	extraction: Dictionary,
	extraction_status: String
) -> String:
	var lines: Array[String] = []
	lines.append("导入结果：%s" % ("成功" if success else "未完成"))
	lines.append("已提交：%s" % ("是" if committed else "否"))
	lines.append("导入：%s" % _counts_text(data.get("imported", {})))
	lines.append("跳过：%s" % _counts_text(data.get("skipped", {})))
	if not failed_phase.is_empty():
		lines.append("失败阶段：%s" % failed_phase)
	lines.append("记忆提取：%s；生成 %d 条" % [
		EXTRACTION_LABELS.get(extraction_status, extraction_status),
		int(extraction.get("memories", 0)),
	])
	if not str(extraction.get("error", "")).is_empty():
		lines.append("提取错误：%s" % str(extraction.get("error", "")))
	if not str(data.get("error", "")).is_empty():
		lines.append("导入错误：%s" % str(data.get("error", "")))
	if not str(data.get("rollback_error", "")).is_empty():
		lines.append("恢复错误：%s" % str(data.get("rollback_error", "")))
	if not str(data.get("backup_id", "")).is_empty():
		lines.append("替换前恢复备份已生成，可下载本人备份。")
	var warnings: Variant = data.get("warnings", [])
	if warnings is Array:
		for warning in warnings:
			lines.append("警告：%s" % str(warning))
	return "\n".join(lines)


func _cancel_import() -> void:
	if _controller == null or not _busy or _busy_phase == "commit":
		return
	_controller.cancel()
	%ImportStatus.text = "正在取消导入预览…"


func _open_backup_dialog(target: String) -> void:
	_backup_target = target
	%BackupFileDialog.current_file = "agentluo-backup.zip"
	%BackupFileDialog.popup_centered_ratio(0.7)


func _on_backup_file_selected(path: String) -> void:
	var target_id := _export_backup_id if _backup_target == "export" else _import_backup_id
	if target_id.is_empty():
		target_id = _export_backup_id if not _export_backup_id.is_empty() else _import_backup_id
	await download_backup_to(target_id, path)


func download_backup_to(backup_id: String, destination: String) -> Dictionary:
	if _controller == null:
		return _local_failure("NOT_READY", "迁移服务暂不可用。")
	if not _safe_id(backup_id):
		return _local_failure("INVALID_BACKUP_ID", "备份标识无效。")
	_busy = true
	_busy_phase = "backup"
	%ExportProgress.visible = true
	%ExportProgress.indeterminate = true
	%ExportStatus.text = "正在下载备份…"
	_refresh_controls()
	var result: Dictionary = await _controller.download_backup(backup_id, destination, false)
	_busy = false
	_busy_phase = ""
	%ExportProgress.visible = false
	if bool(result.get("ok", false)):
		%ExportStatus.text = "备份已保存：%s" % str(result.get("data", {}).get("path", destination))
	else:
		%ExportStatus.text = "备份下载失败：%s" % _friendly_error(
			str(result.get("code", "")), str(result.get("detail", "")))
	_refresh_controls()
	return result


func _clear_preview_view() -> void:
	%PreviewStatus.text = ""
	%ImportWarnings.text = ""
	%ImportResult.text = ""
	%RetryExtraction.visible = false
	%RetryCommit.visible = false


func _selected_data(option: OptionButton) -> String:
	if option.selected < 0:
		return ""
	return str(option.get_item_metadata(option.selected))


func _counts_text(value: Variant) -> String:
	var data: Dictionary = value if value is Dictionary else {}
	return "记录 %d，记忆 %d，媒体 %d" % [
		int(data.get("conversations", 0)),
		int(data.get("memories", 0)),
		int(data.get("media", 0)),
	]


func _friendly_error(code: String, detail: String) -> String:
	var text := detail if not detail.is_empty() else code
	match code:
		"DESTINATION_EXISTS":
			return "保存位置已存在，请选择新的文件名或目录。"
		"PARENT_MISSING":
			return "保存位置不存在，请重新选择。"
		"IO_ERROR":
			return "磁盘写入失败，请检查空间与权限后重试。"
		"TRANSFER_CONFLICT":
			return "服务器正忙（409），请稍后重试。"
		"NOT_LOGGED_IN":
			return "请先登录后再迁移数据。"
		"AUTH_REJECTED":
			return "登录状态已失效，请重新登录。"
		"BUSY":
			return "已有迁移操作正在进行。"
		"CANCELLED":
			return "操作已取消。"
		"DOWNLOAD_TOO_LARGE":
			return "文件超过 1 GiB 上限。"
		"UPLOAD_TOO_LARGE":
			return "文件超过 1 GiB 上传上限。"
		"REDIRECT_BLOCKED":
			return "服务器返回了重定向，已拒绝跟随。"
		"TIMEOUT":
			return "请求超时，请检查网络后重试。"
		_:
			return text


func _format_bytes(bytes: int) -> String:
	if bytes < 1024:
		return "%d bytes" % bytes
	var amount := float(bytes)
	for unit in ["KiB", "MiB", "GiB", "TiB"]:
		amount /= 1024.0
		if amount < 1024.0:
			return "%.1f %s" % [amount, unit]
	return "%d bytes" % bytes


static func _safe_id(value: String) -> bool:
	if value.is_empty():
		return false
	for index in value.length():
		var character := value[index]
		if not ((character >= "a" and character <= "z")
			or (character >= "A" and character <= "Z")
			or (character >= "0" and character <= "9")
			or character == "_" or character == "-"):
			return false
	return true


func _local_failure(code: String, detail: String) -> Dictionary:
	var response := {"ok": false, "code": code, "status": 0, "detail": detail, "data": {}}
	%ImportStatus.text = detail
	return response
