extends Resource
## 文件选择端口；失败与用户取消是不同结果，空对象不创建对话框。

## 图片结果固定包含 ok/code/bytes/mime/texture/visual；失败时内容为空。
signal image_selected(result: Dictionary)
## 用户选中的日志导出目标。
signal export_selected(target: ExportTarget)
## 导出环境不可用；code 为已登记的客户端错误码。
signal export_failed(code: String)
signal canceled

const ExportTarget = preload("res://src/platform/log_export_target.gd")
const UNAVAILABLE_CODE := "FILE_PICKER_UNAVAILABLE"
const READ_FAILED_CODE := "IMAGE_READ_FAILED"


## 绑定平台对话框；空实现不持有节点。
func bind(_dialog: FileDialog) -> void:
	pass


## 选择图片，解码结果通过 image_selected 返回。
func select_image() -> void:
	image_selected.emit(make_image_result({"ok": false, "code": UNAVAILABLE_CODE}))


## 选择导出路径；不可用时发 export_failed，而不是 canceled。
func select_export(_filename: String) -> void:
	export_failed.emit(UNAVAILABLE_CODE)


## 空对象没有待取消的操作，不模拟用户取消。
func cancel() -> void:
	pass


## 统一图片选择结果的字段集合，供所有消费方安全读取。
static func make_image_result(result: Dictionary) -> Dictionary:
	return {
		"ok": bool(result.get("ok", false)), "code": str(result.get("code", READ_FAILED_CODE)),
		"bytes": result.get("bytes", PackedByteArray()), "mime": str(result.get("mime", "")),
		"texture": result.get("texture"), "visual": result.get("visual"),
	}
