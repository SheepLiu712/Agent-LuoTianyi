extends "res://src/ui/settings_page_base.gd"
## 聊天与记忆迁移页：只调用 DataTransferController，以操作代际隔离迟到响应。

signal reconnect_requested

enum BackupTarget { EXPORT, IMPORT }
enum ControlRule { IDLE, PREVIEW, IMPORT_PATH, EXPORT_CANCEL, IMPORT_CANCEL, EXPORT_BACKUP, IMPORT_BACKUP }

const UnifiedDropdown = preload("res://src/ui/unified_dropdown.gd")
const DataTransferController = preload("res://src/session/data_transfer_controller.gd")
const Character = preload("res://src/domain/character.gd")
const DecisionDialog = preload("res://src/ui/decision_dialog.gd")
const StatusBanner = preload("res://src/ui/status_banner.gd")
const TransferFiles = preload("res://src/storage/transfer_files.gd")
const TransferPhase = DataTransferController.TransferPhase
const StatusKind = StatusBanner.StatusKind
const SAFE_ID_CHARACTERS := "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_-"
const BYTES_PER_KIB := 1024.0
const BYTE_UNITS: Array[String] = ["B", "KiB", "MiB", "GiB", "TiB", "PiB", "EiB"]
const PICKER_RATIO := 0.7
const PATH_PLACEHOLDER := "尚未选择"
const UNAVAILABLE_MESSAGE := "迁移服务暂不可用。"


class TransferScope:
	const ALL := "all"
	const CHAT := "chat"
	const MEMORY := "memory"


class ExportFormat:
	const ZIP := "zip"
	const DIRECTORY := "directory"
	const MARKDOWN := "markdown"
	const TEXT := "txt"


class SourceFormat:
	const AUTO := "auto"
	const NATIVE := "native"
	const CHATGPT := "chatgpt"
	const SILLYTAVERN := "sillytavern"
	const GENERIC := "generic"


class ImportMode:
	const MERGE := "merge"
	const REPLACE := "replace"


class ExtractionStatus:
	const NOT_REQUESTED := "not_requested"
	const SUCCEEDED := "succeeded"
	const FAILED := "failed"
	const UNAVAILABLE := "unavailable"


class TransferError:
	const CANCELLED := DataTransferController.CODE_CANCELLED
	const BUSY := DataTransferController.CODE_BUSY
	const INVALID_PREVIEW := DataTransferController.CODE_INVALID_PREVIEW
	const NOT_READY := "NOT_READY"
	const INVALID_SOURCE := "INVALID_SOURCE"
	const INVALID_BACKUP_ID := "INVALID_BACKUP_ID"
	const TRANSFER_CONFLICT := "TRANSFER_CONFLICT"
	const DOWNLOAD_TOO_LARGE := "DOWNLOAD_TOO_LARGE"
	const UPLOAD_TOO_LARGE := "UPLOAD_TOO_LARGE"


const FORMAT_SUFFIX := {ExportFormat.ZIP: "zip", ExportFormat.MARKDOWN: "md", ExportFormat.TEXT: "txt"}
const SCOPE_LABELS := {
	TransferScope.ALL: "聊天与记忆",
	TransferScope.CHAT: "聊天与关联媒体",
	TransferScope.MEMORY: "长期记忆、画像与聊天偏好",
}
const FORMAT_LABELS := {
	ExportFormat.ZIP: "ZIP 压缩包",
	ExportFormat.DIRECTORY: "目录包（解包到目录）",
	ExportFormat.MARKDOWN: "Markdown",
	ExportFormat.TEXT: "纯文本 TXT",
}
const SOURCE_LABELS := {
	SourceFormat.AUTO: "自动识别",
	SourceFormat.NATIVE: "本项目恢复包",
	SourceFormat.CHATGPT: "ChatGPT",
	SourceFormat.SILLYTAVERN: "SillyTavern",
	SourceFormat.GENERIC: "通用文字记录",
}
const MODE_LABELS := {ImportMode.MERGE: "合并（保留现有内容）", ImportMode.REPLACE: "替换（覆盖所选范围）"}
const EXTRACTION_LABELS := {
	ExtractionStatus.NOT_REQUESTED: "未请求",
	ExtractionStatus.SUCCEEDED: "成功",
	ExtractionStatus.FAILED: "失败（聊天保留）",
	ExtractionStatus.UNAVAILABLE: "不可用（聊天保留）",
}
const ERROR_MESSAGES := {
	"DESTINATION_EXISTS": "保存位置已存在，请选择新的文件名或目录。",
	"PARENT_MISSING": "保存位置不存在，请重新选择。",
	"IO_ERROR": "磁盘写入失败，请检查空间与权限后重试。",
	TransferError.TRANSFER_CONFLICT: "服务器正忙，请稍后重试。",
	"NOT_LOGGED_IN": "请先登录后再迁移数据。",
	"AUTH_REJECTED": "登录状态已失效，请重新登录。",
	TransferError.BUSY: "已有迁移操作正在进行。",
	TransferError.CANCELLED: "操作已取消。",
	"REDIRECT_BLOCKED": "服务器地址异常，请检查服务器设置后重试。",
	"TIMEOUT": "请求超时，请检查网络后重试。",
}

const CONTROL_RULES: Dictionary[StringName, int] = {
	&"ChooseExportLocation": ControlRule.IDLE,
	&"Export": ControlRule.IDLE,
	&"ExportScope": ControlRule.IDLE,
	&"ExportFormat": ControlRule.IDLE,
	&"ChooseImportFile": ControlRule.IDLE,
	&"SourceFormat": ControlRule.IDLE,
	&"ImportScope": ControlRule.IDLE,
	&"ImportMode": ControlRule.IDLE,
	&"ExtractMemories": ControlRule.PREVIEW,
	&"PreviewImport": ControlRule.IMPORT_PATH,
	&"CommitImport": ControlRule.PREVIEW,
	&"RetryExport": ControlRule.IDLE,
	&"RetryCommit": ControlRule.PREVIEW,
	&"RetryExtraction": ControlRule.PREVIEW,
	&"CancelExport": ControlRule.EXPORT_CANCEL,
	&"CancelImport": ControlRule.IMPORT_CANCEL,
	&"DownloadExportBackup": ControlRule.EXPORT_BACKUP,
	&"DownloadImportBackup": ControlRule.IMPORT_BACKUP,
}

var _controller: DataTransferController
var _session_provider: Callable
var _session: Dictionary = {}
var _session_identity := ""
var _operation_epoch := 0
var _last_export_destination := ""
var _is_last_export_directory := false
var _last_import_path := ""
var _export_backup_id := ""
var _import_backup_id := ""
var _backup_target: BackupTarget = BackupTarget.EXPORT
var _last_commit_mode := ImportMode.MERGE
var _was_last_commit_confirmed := false
var _should_last_commit_extract := false
var _is_replace_pending := false
var _buttons: Dictionary[StringName, BaseButton] = {}
var _status_kinds: Dictionary[Label, String] = {}

@onready var _export_scope: UnifiedDropdown = %ExportScope
@onready var _export_format: UnifiedDropdown = %ExportFormat
@onready var _export_path: Label = %ExportPath
@onready var _export_progress: ProgressBar = %ExportProgress
@onready var _export_status: Label = %ExportStatus
@onready var _import_path: Label = %ImportPath
@onready var _source_format: UnifiedDropdown = %SourceFormat
@onready var _import_scope: UnifiedDropdown = %ImportScope
@onready var _import_mode: UnifiedDropdown = %ImportMode
@onready var _character_id: LineEdit = %CharacterId
@onready var _extract_memories: CheckBox = %ExtractMemories
@onready var _import_progress: ProgressBar = %ImportProgress
@onready var _preview_status: Label = %PreviewStatus
@onready var _import_status: Label = %ImportStatus
@onready var _import_result: Label = %ImportResult
@onready var _import_warnings: Label = %ImportWarnings
@onready var _replace_dialog: DecisionDialog = %ReplaceDialog
@onready var _export_file_dialog: FileDialog = %ExportFileDialog
@onready var _export_directory_dialog: FileDialog = %ExportDirectoryDialog
@onready var _import_file_dialog: FileDialog = %ImportFileDialog
@onready var _backup_file_dialog: FileDialog = %BackupFileDialog


func _enter_tree() -> void:
	if _has_built_ui:
		_bind_controller()


func _exit_tree() -> void:
	_operation_epoch += 1
	_disconnect_controller()


func setup_transfer(controller: DataTransferController, session_provider: Callable = Callable()) -> void:
	if controller != _controller:
		_disconnect_controller()
		_operation_epoch += 1
		_controller = controller
		_session_identity = ""
		if _has_built_ui:
			_reset_transfer_view()
	_session_provider = session_provider
	if _has_built_ui and is_inside_tree():
		_bind_controller()


func set_session(session: Dictionary) -> void:
	var identity := JSON.stringify([str(session.get("server", "")), str(session.get("message_token", ""))])
	_session = session.duplicate(true)
	if identity == _session_identity:
		return
	_session_identity = identity
	_operation_epoch += 1
	if _controller != null:
		_controller.start(_session)
	if _has_built_ui:
		_reset_transfer_view()
		_refresh_controls()


func refresh_session() -> void:
	if _session_provider.is_valid():
		var session: Variant = _session_provider.call()
		if session is Dictionary:
			set_session(session)


func get_page_section() -> String:
	return "advanced"


func get_page_title() -> String:
	return "聊天与记忆迁移"


func apply_theme_palette(palette: Dictionary, is_dark: bool) -> void:
	super.apply_theme_palette(palette, is_dark)
	for label: Label in _status_kinds:
		StatusBanner.apply_surface_status(null, label, _status_kinds[label], _ui_style)


static func _as_dictionary(value: Variant) -> Dictionary:
	return value if value is Dictionary else {}


static func _as_array(value: Variant) -> Array:
	return value if value is Array else []


static func _is_safe_id(value: String) -> bool:
	if value.is_empty():
		return false
	for index: int in value.length():
		if not SAFE_ID_CHARACTERS.contains(value[index]):
			return false
	return true


func _after_build_ui() -> void:
	for control_name: StringName in CONTROL_RULES:
		_buttons[control_name] = get_node(NodePath("%" + str(control_name))) as BaseButton
	_populate_options()
	_buttons[&"ChooseExportLocation"].pressed.connect(_on_choose_export_location_pressed)
	_buttons[&"Export"].pressed.connect(_on_export_pressed_async)
	_buttons[&"RetryExport"].pressed.connect(_on_export_pressed_async)
	_buttons[&"CancelExport"].pressed.connect(_on_cancel_export_pressed)
	_buttons[&"DownloadExportBackup"].pressed.connect(_open_backup_dialog.bind(BackupTarget.EXPORT))
	_export_file_dialog.file_selected.connect(_on_export_file_selected_async)
	_export_directory_dialog.dir_selected.connect(_on_export_directory_selected_async)
	_buttons[&"ChooseImportFile"].pressed.connect(_on_choose_import_file_pressed)
	_import_file_dialog.file_selected.connect(_on_import_file_selected)
	_buttons[&"PreviewImport"].pressed.connect(_on_preview_import_pressed_async)
	_buttons[&"CommitImport"].pressed.connect(_on_commit_import_pressed_async)
	_buttons[&"RetryCommit"].pressed.connect(_on_retry_commit_pressed_async)
	_buttons[&"RetryExtraction"].pressed.connect(_on_retry_extraction_pressed_async)
	_buttons[&"CancelImport"].pressed.connect(_on_cancel_import_pressed)
	_buttons[&"DownloadImportBackup"].pressed.connect(_open_backup_dialog.bind(BackupTarget.IMPORT))
	_backup_file_dialog.file_selected.connect(_on_backup_file_selected_async)
	_replace_dialog.confirmed.connect(_on_replace_confirmed_async)
	_replace_dialog.canceled.connect(_on_replace_canceled)
	_export_format.activated.connect(_on_export_format_selected)
	visibility_changed.connect(_on_visibility_changed)
	_bind_controller()


func _populate_options() -> void:
	_configure_dropdown(_export_scope, SCOPE_LABELS, TransferScope.ALL)
	_configure_dropdown(_export_format, FORMAT_LABELS, ExportFormat.ZIP)
	_configure_dropdown(_source_format, SOURCE_LABELS, SourceFormat.AUTO)
	_configure_dropdown(_import_scope, SCOPE_LABELS, TransferScope.ALL)
	_configure_dropdown(_import_mode, MODE_LABELS, ImportMode.MERGE)
	_character_id.text = Character.DEFAULT_ID


func _configure_dropdown(dropdown: UnifiedDropdown, labels: Dictionary, selected_id: String) -> void:
	var items: Array[Dictionary] = []
	for id: String in labels:
		items.append({"id": id, "label": str(labels.get(id, id))})
	var error := dropdown.set_items(items)
	if error != OK:
		push_error("数据迁移选项无效：%s" % error_string(error))
	dropdown.set_selected_id(selected_id)


func _bind_controller() -> void:
	if not is_inside_tree():
		return
	if _controller != null:
		if not _controller.transfer_state_changed.is_connected(_on_controller_state_changed):
			_controller.transfer_state_changed.connect(_on_controller_state_changed)
		_controller.start(_session)
		refresh_session()
		_on_controller_state_changed(_controller.get_state())
	else:
		_set_status(_export_status, UNAVAILABLE_MESSAGE, StatusKind.WARNING)
		_set_status(_import_status, UNAVAILABLE_MESSAGE, StatusKind.WARNING)
		_refresh_controls()


func _disconnect_controller() -> void:
	if is_instance_valid(_controller) and _controller.transfer_state_changed.is_connected(_on_controller_state_changed):
		_controller.transfer_state_changed.disconnect(_on_controller_state_changed)


func _get_transfer_state() -> Dictionary:
	return _controller.get_state() if _controller != null else {}


func _can_start_operation() -> bool:
	return is_inside_tree() and not is_queued_for_deletion() and _controller != null and not _is_transfer_busy()


func _is_transfer_busy() -> bool:
	return bool(_get_transfer_state().get("is_busy", false))


func _is_current_operation(epoch: int) -> bool:
	return is_inside_tree() and not is_queued_for_deletion() and epoch == _operation_epoch


func _on_controller_state_changed(state: Dictionary) -> void:
	if not is_inside_tree() or is_queued_for_deletion():
		return
	_apply_busy_state(state)
	_refresh_controls()


func _apply_busy_state(state: Dictionary) -> void:
	_export_progress.visible = false
	_import_progress.visible = false
	if not bool(state.get("is_busy", false)):
		return
	var progress := _format_bytes(int(state.get("progress_bytes", 0)))
	match int(state.get("phase", TransferPhase.IDLE)):
		TransferPhase.EXPORT:
			_show_progress(_export_progress)
			_set_status(_export_status, "正在导出…已接收 %s" % progress, StatusKind.PROGRESS)
		TransferPhase.BACKUP:
			_show_progress(_export_progress)
			_set_status(_export_status, "正在下载备份…已接收 %s" % progress, StatusKind.PROGRESS)
		TransferPhase.PREVIEW:
			_show_progress(_import_progress)
			_set_status(_import_status, "正在上传并预览，不会写入聊天或记忆…", StatusKind.PROGRESS)
		TransferPhase.COMMIT:
			_show_progress(_import_progress)
			_set_status(_import_status, "正在提交导入…提交开始后无法取消，请等待结果。", StatusKind.PROGRESS)
		_:
			_set_status(_export_status, "正在迁移数据，请等待结果。", StatusKind.PROGRESS)
			_set_status(_import_status, "正在迁移数据，请等待结果。", StatusKind.PROGRESS)


func _show_progress(progress: ProgressBar) -> void:
	progress.indeterminate = true
	progress.show()


func _refresh_controls() -> void:
	var state := _get_transfer_state()
	var is_available := _controller != null
	var is_busy := bool(state.get("is_busy", false))
	var is_idle := is_available and not is_busy
	var has_preview := is_available and _controller.has_preview()
	var enabled_by_rule := {
		ControlRule.IDLE: is_idle,
		ControlRule.PREVIEW: is_idle and has_preview,
		ControlRule.IMPORT_PATH: is_idle and not _last_import_path.is_empty(),
		ControlRule.EXPORT_CANCEL: _is_cancellable_phase(state, [TransferPhase.EXPORT, TransferPhase.BACKUP]),
		ControlRule.IMPORT_CANCEL: _is_cancellable_phase(state, [TransferPhase.PREVIEW]),
		ControlRule.EXPORT_BACKUP: is_idle and not _export_backup_id.is_empty(),
		ControlRule.IMPORT_BACKUP: is_idle and not _import_backup_id.is_empty(),
	}
	for control_name: StringName in CONTROL_RULES:
		_buttons[control_name].disabled = not bool(enabled_by_rule.get(CONTROL_RULES[control_name], false))
	_character_id.editable = is_idle
	_buttons[&"DownloadExportBackup"].visible = not _export_backup_id.is_empty()
	_buttons[&"DownloadImportBackup"].visible = not _import_backup_id.is_empty()


func _is_cancellable_phase(state: Dictionary, phases: Array[int]) -> bool:
	return bool(state.get("is_busy", false)) and int(state.get("phase", TransferPhase.IDLE)) in phases


func _set_status(label: Label, text: String, kind: String = StatusKind.MUTED) -> void:
	label.text = text
	_status_kinds[label] = kind
	StatusBanner.apply_surface_status(null, label, kind, _ui_style)


func _on_visibility_changed() -> void:
	if _has_built_ui and is_visible_in_tree():
		refresh_session()


func _on_export_format_selected(_unused_id: String) -> void:
	_last_export_destination = ""
	_export_path.text = PATH_PLACEHOLDER
	_export_path.tooltip_text = ""
	var message := "导出内容将直接保存到所选目录。" if _export_format.get_selected_id() == ExportFormat.DIRECTORY else ""
	_set_status(_export_status, message)


func _on_choose_export_location_pressed() -> void:
	if not _can_start_operation():
		return
	var format := _export_format.get_selected_id()
	if format == ExportFormat.DIRECTORY:
		_export_directory_dialog.popup_centered_ratio(PICKER_RATIO)
		return
	_export_file_dialog.current_file = (
		"agentluo-%s.%s"
		% [
			_export_scope.get_selected_id(),
			FORMAT_SUFFIX.get(format, ExportFormat.ZIP),
		]
	)
	_export_file_dialog.popup_centered_ratio(PICKER_RATIO)


func _on_export_file_selected_async(path: String) -> void:
	await _export_to_async(path, false)


func _on_export_directory_selected_async(directory: String) -> void:
	var scope := _export_scope.get_selected_id()
	var stamp := Time.get_datetime_string_from_system().replace("-", "").replace(":", "").replace("T", "-")
	await _export_to_async(directory.path_join("agentluo-%s-%s" % [scope, stamp]), true)


func _on_export_pressed_async() -> void:
	if _last_export_destination.is_empty():
		_on_choose_export_location_pressed()
		return
	await _export_to_async(_last_export_destination, _is_last_export_directory)


func _export_to_async(destination: String, is_directory: bool) -> Dictionary:
	if not _can_start_operation():
		return _make_unavailable_result()
	_operation_epoch += 1
	var epoch := _operation_epoch
	var scope := _export_scope.get_selected_id()
	var selected_format := _export_format.get_selected_id()
	var format := ExportFormat.ZIP if selected_format == ExportFormat.DIRECTORY else selected_format
	_last_export_destination = destination
	_is_last_export_directory = is_directory
	_export_path.text = destination
	_export_path.tooltip_text = destination
	_buttons[&"RetryExport"].hide()
	var result := await _controller.export_async(scope, format, destination, is_directory)
	if not _is_current_operation(epoch):
		return _make_cancelled_result()
	_apply_export_result(result, epoch)
	return result


func _apply_export_result(result: Dictionary, epoch: int) -> void:
	if not _is_current_operation(epoch):
		return
	var code := str(result.get("code", ""))
	var data := _as_dictionary(result.get("data"))
	var is_ok := bool(result.get("ok", false))
	_buttons[&"RetryExport"].visible = not is_ok
	if is_ok:
		_set_status(_export_status, "已保存：%s" % str(data.get("path", _last_export_destination)), StatusKind.SUCCESS)
		_export_backup_id = _resolve_backup_id(result)
	elif code == TransferError.CANCELLED:
		_set_status(_export_status, "导出已取消。")
	else:
		_set_status(_export_status, "导出失败：%s" % _format_error_message(code), StatusKind.ERROR)
	_refresh_controls()


func _on_cancel_export_pressed() -> void:
	if _buttons[&"CancelExport"].disabled:
		return
	_operation_epoch += 1
	_controller.cancel()
	_set_status(_export_status, "导出已取消。")
	_buttons[&"RetryExport"].show()


func _on_choose_import_file_pressed() -> void:
	if _can_start_operation():
		_import_file_dialog.popup_centered_ratio(PICKER_RATIO)


func _on_import_file_selected(path: String) -> void:
	_last_import_path = path
	_import_path.text = path
	_import_path.tooltip_text = path
	_clear_preview_view()
	_refresh_controls()


func _on_preview_import_pressed_async() -> void:
	await _preview_import_async(_last_import_path)


func _preview_import_async(path: String) -> Dictionary:
	if not _can_start_operation():
		return _make_unavailable_result()
	if path.is_empty():
		_set_status(_import_status, "请选择要导入的文件。", StatusKind.WARNING)
		return _make_failure(TransferError.INVALID_SOURCE)
	_operation_epoch += 1
	var epoch := _operation_epoch
	var options := {
		"source_format": _source_format.get_selected_id(),
		"scope": _import_scope.get_selected_id(),
		"character_id": _character_id.text.strip_edges(),
	}
	_clear_preview_view()
	var result := await _controller.preview_import_async(path, options)
	if not _is_current_operation(epoch):
		return _make_cancelled_result()
	_apply_preview_result(result, epoch)
	return result


func _apply_preview_result(result: Dictionary, epoch: int) -> void:
	if not _is_current_operation(epoch):
		return
	var code := str(result.get("code", ""))
	var data := _as_dictionary(result.get("data"))
	if bool(result.get("ok", false)):
		_set_status(
			_preview_status,
			(
				"预览完成：来源 %s；范围 %s；%s。"
				% [
					SOURCE_LABELS.get(str(data.get("source_format", "")), str(data.get("source_format", "-"))),
					SCOPE_LABELS.get(str(data.get("scope", "")), str(data.get("scope", ""))),
					_format_counts_text(data.get("counts")),
				]
			),
			StatusKind.SUCCESS
		)
		var warnings := _as_array(data.get("warnings"))
		var lines: Array[String] = []
		for warning: Variant in warnings:
			lines.append(str(warning))
		_set_status(
			_import_warnings,
			"警告：\n" + "\n".join(lines) if not lines.is_empty() else "未报告警告。",
			StatusKind.WARNING if not lines.is_empty() else StatusKind.MUTED
		)
		_set_status(_import_status, "预览完成，请核对实际范围后选择合并或替换。", StatusKind.INFO)
		_extract_memories.set_pressed_no_signal(false)
		_import_backup_id = ""
	elif code == TransferError.CANCELLED:
		_set_status(_import_status, "预览已取消。")
	else:
		_set_status(_import_status, "预览失败：%s" % _format_error_message(code), StatusKind.ERROR)
	_refresh_controls()


func _on_commit_import_pressed_async() -> void:
	if not _can_start_operation() or not _controller.has_preview():
		return
	var mode := _import_mode.get_selected_id()
	if mode == ImportMode.REPLACE:
		_is_replace_pending = true
		var preview := _controller.get_preview()
		var scope := str(preview.get("scope", _import_scope.get_selected_id()))
		_replace_dialog.dialog_text = (
			("即将替换当前账号的【%s】。\n" + "服务器会先创建可下载的恢复包，再替换此范围；其他范围保持不变。\n" + "提交开始后无法取消，请暂停聊天并等待结果。是否继续？")
			% SCOPE_LABELS.get(scope, scope)
		)
		_replace_dialog.popup_centered()
		return
	await _run_commit_async(mode, false, _extract_memories.button_pressed)


func _on_replace_confirmed_async() -> void:
	if not _is_replace_pending:
		return
	_is_replace_pending = false
	await _run_commit_async(ImportMode.REPLACE, true, _extract_memories.button_pressed)


func _on_replace_canceled() -> void:
	_is_replace_pending = false


func _run_commit_async(mode: String, is_confirmed: bool, should_extract_memories: bool) -> Dictionary:
	if not _can_start_operation() or not _controller.has_preview():
		return _make_failure(TransferError.INVALID_PREVIEW)
	_operation_epoch += 1
	var epoch := _operation_epoch
	_last_commit_mode = mode
	_was_last_commit_confirmed = is_confirmed
	_should_last_commit_extract = should_extract_memories
	_buttons[&"RetryCommit"].hide()
	_buttons[&"RetryExtraction"].hide()
	var result := await _controller.commit_import_async("", mode, is_confirmed, should_extract_memories)
	if not _is_current_operation(epoch):
		return _make_cancelled_result()
	_apply_commit_result(result, epoch)
	return result


func _on_retry_commit_pressed_async() -> void:
	await _run_commit_async(_last_commit_mode, _was_last_commit_confirmed, _should_last_commit_extract)


func _on_retry_extraction_pressed_async() -> void:
	await _run_commit_async(_last_commit_mode, _was_last_commit_confirmed, true)


func _apply_commit_result(result: Dictionary, epoch: int) -> void:
	if not _is_current_operation(epoch):
		return
	var data := _as_dictionary(result.get("data"))
	var code := str(result.get("code", ""))
	var extraction := _as_dictionary(data.get("extraction"))
	var extraction_status := str(extraction.get("status", ExtractionStatus.NOT_REQUESTED))
	var has_extraction_failed := extraction_status in [ExtractionStatus.FAILED, ExtractionStatus.UNAVAILABLE]
	var is_committed := bool(data.get("committed", false))
	_import_backup_id = _resolve_backup_id(result)
	_set_status(_import_result, _format_commit_result_text(data, extraction), StatusKind.INFO)
	_buttons[&"RetryCommit"].hide()
	_buttons[&"RetryExtraction"].hide()
	if bool(result.get("ok", false)) and is_committed:
		_show_commit_success(has_extraction_failed)
	else:
		_show_commit_failure(code, has_extraction_failed)
		if (
			str(data.get("failed_phase", "")) in ["restore", "rollback"]
			or not str(data.get("rollback_error", "")).is_empty()
		):
			reconnect_requested.emit()
	_refresh_controls()


func _show_commit_success(has_extraction_failed: bool) -> void:
	if has_extraction_failed:
		_set_status(_import_status, "聊天导入成功，记忆提取未完成；可重试提取。", StatusKind.WARNING)
		_buttons[&"RetryExtraction"].show()
	else:
		_set_status(_import_status, "导入完成。已请求重新连接并刷新历史。", StatusKind.SUCCESS)
	reconnect_requested.emit()


func _show_commit_failure(code: String, has_extraction_failed: bool) -> void:
	match code:
		TransferError.TRANSFER_CONFLICT:
			_set_status(_import_status, "服务器正忙，本次导入未确认完成；可重试。", StatusKind.WARNING)
		TransferError.CANCELLED:
			_set_status(_import_status, "导入已取消。")
		_:
			_set_status(_import_status, "导入未完成：%s" % _format_error_message(code), StatusKind.ERROR)
	_buttons[&"RetryCommit"].visible = _controller != null and _controller.has_preview()
	_buttons[&"RetryExtraction"].visible = has_extraction_failed


func _format_commit_result_text(data: Dictionary, extraction: Dictionary) -> String:
	var lines: Array[String] = [
		"导入结果：%s" % ("成功" if bool(data.get("success", false)) else "未完成"),
		"已提交：%s" % ("是" if bool(data.get("committed", false)) else "否"),
		"导入：%s" % _format_counts_text(data.get("imported")),
		"跳过：%s" % _format_counts_text(data.get("skipped")),
	]
	var failed_phase := str(data.get("failed_phase", ""))
	if not failed_phase.is_empty():
		lines.append("失败阶段：%s" % failed_phase)
	var extraction_status := str(extraction.get("status", ExtractionStatus.NOT_REQUESTED))
	(
		lines
		. append(
			(
				"记忆提取：%s；生成 %d 条"
				% [
					EXTRACTION_LABELS.get(extraction_status, extraction_status),
					int(extraction.get("memories", 0)),
				]
			)
		)
	)
	var errors := {
		"提取错误": extraction.get("error", ""), "导入错误": data.get("error", ""), "恢复错误": data.get("rollback_error", "")
	}
	for label: String in errors:
		var text := str(errors.get(label, ""))
		if not text.is_empty():
			lines.append("%s：%s" % [label, text])
	if not _resolve_backup_id({"data": data}).is_empty():
		lines.append("替换前恢复备份已生成，可下载备份。")
	for warning: Variant in _as_array(data.get("warnings")):
		lines.append("警告：%s" % str(warning))
	return "\n".join(lines)


func _on_cancel_import_pressed() -> void:
	if _buttons[&"CancelImport"].disabled:
		return
	_operation_epoch += 1
	_controller.cancel()
	_set_status(_import_status, "预览已取消。")


func _open_backup_dialog(target: BackupTarget) -> void:
	if not _can_start_operation():
		return
	_backup_target = target
	_backup_file_dialog.current_file = "agentluo-backup.zip"
	_backup_file_dialog.popup_centered_ratio(PICKER_RATIO)


func _on_backup_file_selected_async(path: String) -> void:
	var backup_id := _export_backup_id if _backup_target == BackupTarget.EXPORT else _import_backup_id
	await _download_backup_async(backup_id, path)


func _download_backup_async(backup_id: String, destination: String) -> Dictionary:
	if not _can_start_operation():
		return _make_unavailable_result()
	if not _is_safe_id(backup_id):
		return _make_failure(TransferError.INVALID_BACKUP_ID)
	_operation_epoch += 1
	var epoch := _operation_epoch
	var result := await _controller.download_backup_async(backup_id, destination, false)
	if not _is_current_operation(epoch):
		return _make_cancelled_result()
	if bool(result.get("ok", false)):
		var data := _as_dictionary(result.get("data"))
		_set_status(_export_status, "备份已保存：%s" % str(data.get("path", destination)), StatusKind.SUCCESS)
	else:
		_set_status(_export_status, "备份下载失败：%s" % _format_error_message(str(result.get("code", ""))), StatusKind.ERROR)
	_refresh_controls()
	return result


func _reset_transfer_view() -> void:
	_is_replace_pending = false
	_replace_dialog.hide()
	for dialog: FileDialog in [_export_file_dialog, _export_directory_dialog, _import_file_dialog, _backup_file_dialog]:
		dialog.hide()
	_last_export_destination = ""
	_last_import_path = ""
	_export_backup_id = ""
	_import_backup_id = ""
	_export_path.text = PATH_PLACEHOLDER
	_export_path.tooltip_text = ""
	_import_path.text = PATH_PLACEHOLDER
	_import_path.tooltip_text = ""
	_export_progress.hide()
	_import_progress.hide()
	_set_status(_export_status, "")
	_set_status(_import_status, "")
	_buttons[&"RetryExport"].hide()
	_extract_memories.set_pressed_no_signal(false)
	_clear_preview_view()


func _clear_preview_view() -> void:
	_set_status(_preview_status, "")
	_set_status(_import_warnings, "")
	_set_status(_import_result, "")
	_buttons[&"RetryExtraction"].hide()
	_buttons[&"RetryCommit"].hide()


func _resolve_backup_id(result: Dictionary) -> String:
	var data := _as_dictionary(result.get("data"))
	var backup_id := str(data.get("backup_id", ""))
	return backup_id if _is_safe_id(backup_id) else ""


func _format_counts_text(value: Variant) -> String:
	var data := _as_dictionary(value)
	return (
		"记录 %d，记忆 %d，媒体 %d"
		% [
			int(data.get("conversations", 0)),
			int(data.get("memories", 0)),
			int(data.get("media", 0)),
		]
	)


func _format_bytes(bytes: int) -> String:
	var amount := float(maxi(0, bytes))
	var unit_index := 0
	while amount >= BYTES_PER_KIB and unit_index < BYTE_UNITS.size() - 1:
		amount /= BYTES_PER_KIB
		unit_index += 1
	return "%d B" % int(amount) if unit_index == 0 else "%.1f %s" % [amount, BYTE_UNITS[unit_index]]


func _format_error_message(code: String) -> String:
	if code in [TransferError.DOWNLOAD_TOO_LARGE, TransferError.UPLOAD_TOO_LARGE]:
		return "文件超过 %s 上限。" % _format_bytes(TransferFiles.MAX_UPLOAD_BYTES)
	return str(ERROR_MESSAGES.get(code, "操作未能完成，请检查网络或稍后重试。"))


func _make_unavailable_result() -> Dictionary:
	return _make_failure(TransferError.NOT_READY if _controller == null else TransferError.BUSY)


func _make_cancelled_result() -> Dictionary:
	return _make_failure(TransferError.CANCELLED)


func _make_failure(code: String) -> Dictionary:
	return {"ok": false, "code": code, "status": 0, "detail": "", "data": {}}
