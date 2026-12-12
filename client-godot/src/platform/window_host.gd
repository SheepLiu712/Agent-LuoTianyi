extends Resource
## 窗口呈现与几何持久化端口；须先 attach，再 configure。

signal save_failed(error: Error)

const WindowGeometryStore = preload("res://src/storage/window_geometry_store.gd")


## 绑定目标窗口并应用登录或展开形态。
func attach(_window: Window, _is_login_mode: bool) -> void:
	pass


## 切换形态；随后调用 select_layout 恢复对应布局。
func set_login_mode(_is_login_mode: bool) -> void:
	pass


## 注入几何存储与非空布局键；必须在 attach 之后调用。
func configure(_store: WindowGeometryStore, _key: String) -> void:
	pass


## 保存旧布局并恢复指定键的布局。
func select_layout(_key: String, _size: Vector2i, _minimum: Vector2i) -> void:
	pass


## 显示窗口并恢复焦点。
func open_window() -> void:
	pass


## 从已重置的存储恢复布局，不写回旧布局。
func reset_layout(_size: Vector2i, _minimum: Vector2i) -> void:
	pass


## 恢复默认尺寸，但保留窗口当前位置。
func reset_layout_preserving_position(_size: Vector2i, _minimum: Vector2i) -> void:
	pass


## 推进布局变更后的保存防抖计时，delta 的单位为秒。
func tick(_delta: float) -> void:
	pass


## 保存当前几何；空实现返回 ERR_UNAVAILABLE。
func save() -> Error:
	return ERR_UNAVAILABLE


## 保存并断开目标窗口。
func detach() -> void:
	pass
