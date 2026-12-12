extends ColorRect
## 发布浮层的磨砂材质门控；用户关闭或平台不支持模糊时移除材质。

const RuntimeEnvironment = preload("res://src/platform/runtime_environment.gd")
const DEFAULT_RUNTIME := preload("res://resources/platform/platform_runtime_environment.tres")

@export var runtime: RuntimeEnvironment
@export var is_blur_enabled := true


func _ready() -> void:
	if runtime == null:
		runtime = DEFAULT_RUNTIME
	if not is_blur_enabled or not runtime.supports_blur():
		material = null
