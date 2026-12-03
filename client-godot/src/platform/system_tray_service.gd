extends Resource
## 系统托盘端口；空实现声明请求信号但不创建图标。

signal restore_requested
signal quit_requested


## 查询平台是否支持系统托盘。
func is_supported() -> bool:
	return false


## 在父节点下安装图标；失败时返回 false。
func attach(_parent: Node, _icon: Texture2D, _tooltip: String) -> bool:
	return false


## 设置托盘图标可见性。
func set_active(_is_active: bool) -> void:
	pass


## 移除托盘并释放相关资源。
func detach() -> void:
	pass
