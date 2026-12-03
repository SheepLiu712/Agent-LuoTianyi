extends Resource
## 跨平台系统输入端口；默认无系统输入能力，TextEdit 自身组合态由视图判定。


## 密码输入语言控制器；平台实现负责原生对象的释放。
class ImeController extends RefCounted:
	## true 临时切换英文输入，false 恢复之前的输入模式。
	func set_english(_is_english: bool) -> void:
		pass


## 查询系统 IME 是否有尚未提交的组合文本。
func is_composing() -> bool:
	return false


## 查询剪贴板当前是否包含图片。
func has_clipboard_image() -> bool:
	return false


## 无图片或平台不支持时返回 null。
func get_clipboard_image() -> Image:
	return null


## 未提供剪贴板能力时返回 ERR_UNAVAILABLE。
func copy_text(_text: String) -> Error:
	return ERR_UNAVAILABLE


## 平台不支持语言控制时返回 null。
func create_ime_controller() -> ImeController:
	return null


## 仅控制主窗口的 IME 激活状态。
func set_ime_active(_is_active: bool) -> void:
	pass
