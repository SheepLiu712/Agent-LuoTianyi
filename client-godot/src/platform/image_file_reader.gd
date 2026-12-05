extends RefCounted
## 从文件读取图片，使用与粘贴相同的附件压缩与格式校验规则。

const Attachment = preload("res://src/media/image_attachment.gd")
const FilePicker = preload("res://src/platform/file_picker.gd")


## 返回 FilePicker 统一字段的图片结果；不按原始文件大小提前拒绝可压缩图片。
static func read(path: String) -> Dictionary:
	var file := FileAccess.open(path, FileAccess.READ)
	if file == null:
		return FilePicker.make_image_result({"ok": false, "code": FilePicker.READ_FAILED_CODE})
	var length := file.get_length()
	var bytes := file.get_buffer(length)
	file.close()
	if bytes.size() != length:
		return FilePicker.make_image_result({"ok": false, "code": FilePicker.READ_FAILED_CODE})
	return FilePicker.make_image_result(Attachment.decode_bytes(bytes, ""))
