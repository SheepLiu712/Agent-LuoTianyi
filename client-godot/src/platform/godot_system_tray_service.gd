extends "res://src/platform/system_tray_service.gd"
## 通过 StatusIndicator 提供桌面托盘，异步释放信号发送节点。

enum TrayAction { RESTORE, QUIT }

const HEADLESS_DISPLAY_SERVER := "headless"
const MENU_NODE_NAME := "TrayMenu"
const ACTION_LABELS := {
	TrayAction.RESTORE: "显示主窗口",
	TrayAction.QUIT: "退出 AgentLuo",
}

var _indicator: StatusIndicator
var _menu: PopupMenu


func is_supported() -> bool:
	return (
		DisplayServer.get_name() != HEADLESS_DISPLAY_SERVER
		and DisplayServer.has_feature(DisplayServer.FEATURE_STATUS_INDICATOR)
	)


func attach(parent: Node, icon: Texture2D, tooltip: String) -> bool:
	detach()
	if not is_supported() or not is_instance_valid(parent):
		return false
	if not parent.is_inside_tree() or icon == null:
		return false
	_indicator = StatusIndicator.new()
	_indicator.icon = icon
	_indicator.tooltip = tooltip
	_indicator.visible = false
	_menu = PopupMenu.new()
	_menu.name = MENU_NODE_NAME
	_menu.add_item(ACTION_LABELS[TrayAction.RESTORE], TrayAction.RESTORE)
	_menu.add_separator()
	_menu.add_item(ACTION_LABELS[TrayAction.QUIT], TrayAction.QUIT)
	_indicator.add_child(_menu)
	_indicator.menu = NodePath(MENU_NODE_NAME)
	_menu.id_pressed.connect(_on_menu_pressed)
	_indicator.pressed.connect(_on_pressed)
	parent.add_child(_indicator)
	set_active(true)
	return true


func set_active(is_active: bool) -> void:
	if is_instance_valid(_indicator):
		_indicator.visible = is_active and is_supported()


func detach() -> void:
	if is_instance_valid(_indicator):
		_indicator.visible = false
		_indicator.pressed.disconnect(_on_pressed)
		if is_instance_valid(_menu):
			_menu.id_pressed.disconnect(_on_menu_pressed)
		_indicator.queue_free()
	_indicator = null
	_menu = null


func _on_menu_pressed(id: int) -> void:
	if id == TrayAction.RESTORE:
		restore_requested.emit()
	elif id == TrayAction.QUIT:
		quit_requested.emit()


func _on_pressed(button: int, _position: Vector2i) -> void:
	if button == MOUSE_BUTTON_LEFT:
		restore_requested.emit()
