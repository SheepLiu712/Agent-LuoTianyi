extends Control
## 场景侧窗口宿主适配器；呈现、布局持久化与平台差异由 WindowHost 实现。

const WindowHost = preload("res://src/platform/window_host.gd")
const WindowGeometryStore = preload("res://src/storage/window_geometry_store.gd")
const ClientLog = preload("res://src/logging/client_log.gd")
const ModuleLogger = preload("res://src/logging/module_logger.gd")
const DEFAULT_HOST := preload("res://resources/platform/platform_desktop_window_host.tres")
const NODE_NAME := &"Chrome"
const LOG_MODULE := "app"
const EVENT_WINDOW_STATE_CHANGED := "window_state_changed"
const PHASE_CLOSE := "close"
const CODE_SAVE_FAILED := "SAVE_FAILED"

@export var is_login_mode := false
@export var host: WindowHost

var _log: ModuleLogger


func _init() -> void:
	name = NODE_NAME
	visible = false
	mouse_filter = MOUSE_FILTER_IGNORE
	if host == null:
		host = DEFAULT_HOST.duplicate()


func _enter_tree() -> void:
	if host == null:
		host = DEFAULT_HOST.duplicate()
	if host.get_script() == WindowHost:
		push_warning("Window adapter is using the null window host; layout persistence is unavailable.")
	host.attach(get_window(), is_login_mode)
	if not host.save_failed.is_connected(_on_host_save_failed):
		host.save_failed.connect(_on_host_save_failed)


func _process(delta: float) -> void:
	host.tick(delta)


func _exit_tree() -> void:
	host.detach()
	if host.save_failed.is_connected(_on_host_save_failed):
		host.save_failed.disconnect(_on_host_save_failed)


func set_logger(logger: ClientLog) -> void:
	_log = logger.create_module_logger(LOG_MODULE) if logger != null else null


func set_login_mode(is_enabled: bool) -> void:
	is_login_mode = is_enabled
	host.set_login_mode(is_enabled)


func configure(store: WindowGeometryStore, key: String) -> void:
	host.configure(store, key)


func select_layout(key: String, size: Vector2i, minimum: Vector2i) -> void:
	host.select_layout(key, size, minimum)


func reset_layout(size: Vector2i, minimum: Vector2i) -> void:
	host.reset_layout(size, minimum)


func reset_layout_preserving_position(size: Vector2i, minimum: Vector2i) -> void:
	host.reset_layout_preserving_position(size, minimum)


func is_bound_to(window: Window) -> bool:
	return is_instance_valid(window) and is_instance_valid(get_window()) and get_window() == window


func open_window() -> void:
	host.open_window()


func _on_host_save_failed(error: Error) -> void:
	if _log != null:
		(
			_log
			. warn(
				EVENT_WINDOW_STATE_CHANGED,
				{
					"phase": PHASE_CLOSE,
					"code": CODE_SAVE_FAILED,
					"detail": error_string(error),
				}
			)
		)
