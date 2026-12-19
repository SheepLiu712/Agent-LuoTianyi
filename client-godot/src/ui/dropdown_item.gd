extends Button
## 共享下拉行；尺寸与默认主题变体由本脚本统一提供。

const ROW_HEIGHT := 36.0
const DEFAULT_VARIATION := &"DropdownItem"


func _init() -> void:
	custom_minimum_size = Vector2(0, ROW_HEIGHT)
	alignment = HORIZONTAL_ALIGNMENT_LEFT
	theme_type_variation = DEFAULT_VARIATION


## item 必需键为 String 类型的 id / label，可选 disabled: bool。
func setup(item: Dictionary[String, Variant]) -> void:
	text = str(item.get("label", ""))
	set_meta("id", str(item.get("id", "")))
	disabled = bool(item.get("disabled", false))
