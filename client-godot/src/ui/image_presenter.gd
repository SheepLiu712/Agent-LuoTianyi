extends Node
## 创建和复用图片窗口，仅通过窗口的公共接口协调展示与关闭。

const WindowSystem = preload("res://src/platform/window_system.gd")
const WindowGeometryStore = preload("res://src/storage/window_geometry_store.gd")
const UiStyleController = preload("res://src/application/ui_style_controller.gd")
const ImageWindow = preload("res://src/ui/image_window.gd")
const ImageWindowScene = preload("res://scenes/ui/windows/image_window.tscn")
const IMAGE_LAYOUT_KEY := "image"
const WINDOW_ICONS := {
	"ZoomIn": "zoom_in",
	"ZoomOut": "zoom_out",
	"FitImage": "zoom_fit",
	"OriginalSize": "zoom_1to1",
	"CloseImage": "action_close",
	"ConfirmImage": "action_send",
}

var _window: ImageWindow
var _geometry: WindowGeometryStore
var _window_system: WindowSystem
var _ui_style: UiStyleController


func _init(geometry: WindowGeometryStore = null, window_system: WindowSystem = null) -> void:
	_geometry = geometry
	_window_system = window_system if window_system != null else WindowSystem.new()


func _exit_tree() -> void:
	if is_instance_valid(_window):
		_window.queue_free()
	_window = null


func set_ui_style(style: UiStyleController) -> void:
	_ui_style = style
	if is_instance_valid(_window):
		_style_window()


func open_image(source: Window, provider: Callable, confirm: Callable = Callable()) -> Window:
	if not is_instance_valid(_window):
		_window = ImageWindowScene.instantiate() as ImageWindow
		_window.window_system = _window_system
		_style_window()
		source.add_child(_window)
		_window.configure_chrome(_geometry, IMAGE_LAYOUT_KEY)
	elif _window.get_parent() != source:
		_window_system.reparent_window(_window, source)
	_window.present(source, provider, confirm)
	return _window


func close_confirmation(source: Window) -> void:
	if is_instance_valid(_window) and _window.get_parent() == source and _window.has_pending_confirmation():
		_window.request_close()


func close_image_window() -> void:
	if is_instance_valid(_window):
		_window.close_image()
		_window.queue_free()
		_window = null


func _style_window() -> void:
	if _ui_style != null:
		_ui_style.apply_view(_window, WINDOW_ICONS)
