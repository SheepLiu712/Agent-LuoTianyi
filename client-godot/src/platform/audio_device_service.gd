extends Resource
## 音频输出设备端口；默认空实现不访问引擎音频单例。

const DEFAULT_OUTPUT_DEVICE := "Default"


## 枚举输出设备，包含跟随系统默认的哨兵值。
func list_output_devices() -> Array[String]:
	return [DEFAULT_OUTPUT_DEVICE]


## 返回当前输出设备名称。
func get_output_device() -> String:
	return DEFAULT_OUTPUT_DEVICE


## 选择输出设备；未提供平台实现时返回 false。
func set_output_device(_device_name: String) -> bool:
	return false


## 在父节点下播放试听音；返回是否已开始播放，pitch_scale 为播放音高倍率。
func play_test_tone(_parent: Node, _volume_linear: float, _pitch_scale: float = 1.0) -> bool:
	return false
