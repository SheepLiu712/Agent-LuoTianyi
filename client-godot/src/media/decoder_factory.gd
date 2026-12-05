extends Resource
## Audio decoder factory port. The base implementation supports no formats and
## returns null; adapters override both factories. Returned decoders implement
## append/finish/read_frames/get_status/get_amplitude/get_waveform (PCM) or
## open/close/read_frames/get_status (M4A).

const DEFAULT_WAVEFORM_BUCKETS := 24


## 解码器公共能力；平台适配器负责原生对象的所有权。
class Decoder:
	extends RefCounted

	func get_status() -> Dictionary:
		return {}

	func read_frames(_count: int) -> PackedVector2Array:
		return PackedVector2Array()


## 增量 PCM/WAV 流接口。
class StreamDecoder:
	extends Decoder

	func append(_bytes: PackedByteArray) -> Dictionary:
		return {}

	func finish() -> Dictionary:
		return {}

	func get_amplitude(_index: int) -> float:
		return 0.0

	func get_waveform(_buckets: int = DEFAULT_WAVEFORM_BUCKETS) -> PackedFloat32Array:
		return PackedFloat32Array()


## 完整 M4A 文件接口。
class M4aDecoderPort:
	extends Decoder

	func open(_bytes: PackedByteArray) -> bool:
		return false

	func close() -> void:
		pass


## 创建增量解码器；不可用时返回 null。
func create_decoder() -> StreamDecoder:
	return null


## 创建 M4A 解码器；不可用时返回 null。
func create_m4a() -> M4aDecoderPort:
	return null
