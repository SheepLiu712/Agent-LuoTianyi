extends "res://src/platform/input_service.gd"
## DisplayServer 输入适配器；Windows 语言控制由可选 GDExtension 提供。

const DESKTOP_IME_DISPLAY_SERVERS: Array[String] = ["windows", "macos", "x11", "wayland"]
const NATIVE_IME_CLASS := "WindowsInputMethod"
const SET_ENGLISH_METHOD := &"set_english"


## 原生扩展没有脚本类型声明，在此封装动态边界与所有权。
class NativeImeController extends ImeController:
	var _native_controller: Object


	func _init(native_controller: Object) -> void:
		_native_controller = native_controller


	func set_english(is_english: bool) -> void:
		_native_controller.call(SET_ENGLISH_METHOD, is_english)


	func _notification(what: int) -> void:
		if what == NOTIFICATION_PREDELETE:
			if is_instance_valid(_native_controller) and not _native_controller is RefCounted:
				_native_controller.free()
			_native_controller = null


func is_composing() -> bool:
	return DisplayServer.has_feature(DisplayServer.FEATURE_IME) and not DisplayServer.ime_get_text().is_empty()


func has_clipboard_image() -> bool:
	return DisplayServer.has_feature(DisplayServer.FEATURE_CLIPBOARD) and DisplayServer.clipboard_has_image()


func get_clipboard_image() -> Image:
	return DisplayServer.clipboard_get_image() if has_clipboard_image() else null


func copy_text(text: String) -> Error:
	if not DisplayServer.has_feature(DisplayServer.FEATURE_CLIPBOARD):
		return ERR_UNAVAILABLE
	DisplayServer.clipboard_set(text)
	return OK


func create_ime_controller() -> ImeController:
	if not ClassDB.class_exists(NATIVE_IME_CLASS):
		return null
	var controller: Object = ClassDB.instantiate(NATIVE_IME_CLASS)
	if controller == null:
		push_warning("Windows IME controller could not be instantiated.")
		return null
	if not controller.has_method(SET_ENGLISH_METHOD):
		push_warning("Windows IME controller does not implement set_english(bool).")
		if not controller is RefCounted:
			controller.free()
		return null
	return NativeImeController.new(controller)


func set_ime_active(is_active: bool) -> void:
	var display_server := DisplayServer.get_name().to_lower()
	if display_server in DESKTOP_IME_DISPLAY_SERVERS and DisplayServer.has_feature(DisplayServer.FEATURE_IME):
		DisplayServer.window_set_ime_active(is_active)
