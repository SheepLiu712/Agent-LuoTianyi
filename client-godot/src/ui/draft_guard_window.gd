extends Window
## 草稿关闭守卫。场景须含唯一节点 %Chrome（WindowHostAdapter）与 %DiscardDialog（DecisionDialog）。
## 子类 _ready() 须调用 super._ready()，并覆写 is_dirty / flush_drafts / clear_drafts。

const DecisionDialog = preload("res://src/ui/decision_dialog.gd")
const WindowHostAdapter = preload("res://src/ui/window_host_adapter.gd")

@onready var _discard: DecisionDialog = %DiscardDialog
@onready var _chrome: WindowHostAdapter = %Chrome


func _init() -> void:
	visible = false


func _ready() -> void:
	_discard.title = "放弃未保存的修改？"
	_discard.dialog_text = "关闭后，本窗口未保存的内容将被丢弃。"
	_discard.ok_button_text = "放弃修改"
	_discard.cancel_button_text = "取消"
	_discard.confirmed.connect(_on_discard_confirmed)
	close_requested.connect(_on_window_close_requested)


func open() -> void:
	_chrome.open_window()


## 子类覆写：报告未提交编辑，默认无编辑。
func is_dirty() -> bool:
	return false


## 子类必须覆写：同步刷新草稿并报告写入是否成功。
func flush_drafts() -> bool:
	assert(false, "DraftGuardWindow subclasses must override flush_drafts().")
	return false


## 子类可扩展：返回关闭后会丢失的内容说明。
func loss_warnings() -> Array[String]:
	var warnings: Array[String] = []
	if is_dirty():
		warnings.append("未保存的修改")
	return warnings


## 子类必须覆写：用户确认放弃后清除草稿。
func clear_drafts() -> void:
	assert(false, "DraftGuardWindow subclasses must override clear_drafts().")


func _on_window_close_requested() -> void:
	if _discard.visible:
		return
	var has_saved := flush_drafts()
	var warnings := loss_warnings()
	if not has_saved:
		warnings.append("草稿保存失败")
	if warnings.is_empty():
		queue_free()
		return
	_discard.dialog_text = "以下内容尚未保存，关闭后将丢失：\n• " + "\n• ".join(warnings)
	_discard.popup_centered()
	_discard.get_cancel_button().grab_focus()


func _on_discard_confirmed() -> void:
	clear_drafts()
	queue_free()
