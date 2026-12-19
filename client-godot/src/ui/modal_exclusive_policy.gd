extends RefCounted
## 同一父窗口只允许一个 exclusive child；后开的模态降级为非 exclusive，
## 避免 Godot 直接拒绝 setter 并让弹窗完全不可用。


static func activate(window: Window) -> void:
	if not is_instance_valid(window) or not window.visible:
		return
	var parent := window.get_parent()
	if parent == null:
		return
	var host := parent.get_window()
	if host == null:
		return
	window.exclusive = false
	if find_exclusive_child(host, window) != null:
		return
	window.exclusive = true


## 只查当前宿主的控件子树，遇到其他 Window 时不深入其独立模态域。
static func find_exclusive_child(node: Node, ignore: Window) -> Window:
	for child in node.get_children():
		if child is Window:
			if child != ignore and child.visible and child.exclusive:
				return child
			continue
		var nested := find_exclusive_child(child, ignore)
		if nested != null:
			return nested
	return null
