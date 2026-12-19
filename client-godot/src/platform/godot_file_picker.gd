extends "res://src/platform/file_picker.gd"
## 场景独占的 FileDialog 协作资源；弱引用避免持有已退出场景的节点。

enum PendingKind { NONE, IMAGE, EXPORT }

const Images = preload("res://src/platform/image_file_reader.gd")
const PICKER_POPUP_RATIO := 0.7

var _dialog_ref: WeakRef
var _pending: PendingKind = PendingKind.NONE


func bind(dialog: FileDialog) -> void:
	var previous := _get_dialog()
	if previous == dialog:
		return
	cancel()
	if previous != null:
		if previous.file_selected.is_connected(_on_picker_file_selected):
			previous.file_selected.disconnect(_on_picker_file_selected)
		if previous.canceled.is_connected(_on_picker_canceled):
			previous.canceled.disconnect(_on_picker_canceled)
	_dialog_ref = weakref(dialog) if is_instance_valid(dialog) else null
	if is_instance_valid(dialog):
		dialog.file_selected.connect(_on_picker_file_selected)
		dialog.canceled.connect(_on_picker_canceled)


func select_image() -> void:
	var dialog := _get_dialog()
	if dialog == null:
		super.select_image()
		return
	_pending = PendingKind.IMAGE
	dialog.current_file = ""
	dialog.popup_centered_ratio(PICKER_POPUP_RATIO)


func select_export(filename: String) -> void:
	var dialog := _get_dialog()
	if dialog == null:
		super.select_export(filename)
		return
	_pending = PendingKind.EXPORT
	dialog.current_file = filename
	dialog.popup_centered_ratio(PICKER_POPUP_RATIO)


func cancel() -> void:
	_pending = PendingKind.NONE
	var dialog := _get_dialog()
	if dialog != null:
		dialog.hide()


func _get_dialog() -> FileDialog:
	return _dialog_ref.get_ref() as FileDialog if _dialog_ref != null else null


func _on_picker_canceled() -> void:
	_pending = PendingKind.NONE
	canceled.emit()


func _on_picker_file_selected(path: String) -> void:
	var kind := _pending
	_pending = PendingKind.NONE
	match kind:
		PendingKind.IMAGE:
			image_selected.emit(Images.read(path))
		PendingKind.EXPORT:
			export_selected.emit(ExportTarget.new(path))
