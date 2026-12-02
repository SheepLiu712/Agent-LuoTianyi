extends "res://src/platform/system_tray_service.gd"
var _indicator: StatusIndicator
var _menu: PopupMenu

func is_supported() -> bool:
	return DisplayServer.get_name() != "headless" and DisplayServer.has_feature(DisplayServer.FEATURE_STATUS_INDICATOR)

func attach(host: Node, icon: Texture2D, tooltip: String) -> bool:
	detach()
	if not is_supported() or not is_instance_valid(host):
		return false
	if not host.is_inside_tree() or icon == null:
		return false
	_indicator = StatusIndicator.new()
	_indicator.icon = icon
	_indicator.tooltip = tooltip
	_indicator.visible = false
	_menu = PopupMenu.new()
	_menu.name = "TrayMenu"
	_menu.add_item("显示主窗口", 0)
	_menu.add_separator()
	_menu.add_item("退出 AgentLuo", 1)
	_indicator.add_child(_menu)
	_indicator.menu = NodePath("TrayMenu")
	_menu.id_pressed.connect(_on_menu_pressed)
	_indicator.pressed.connect(_on_pressed)
	host.add_child(_indicator)
	set_active(true)
	return true

func set_active(enabled: bool) -> void:
	if is_instance_valid(_indicator):
		_indicator.visible = enabled and is_supported()

func detach() -> void:
	if is_instance_valid(_indicator):
		_indicator.visible = false
		_indicator.free()
	_indicator = null
	_menu = null

func _on_menu_pressed(id: int) -> void:
	if id == 0:
		restore_requested.emit()
	elif id == 1:
		quit_requested.emit()

func _on_pressed(button: int, _position: Vector2i) -> void:
	if button == MOUSE_BUTTON_LEFT:
		restore_requested.emit()
