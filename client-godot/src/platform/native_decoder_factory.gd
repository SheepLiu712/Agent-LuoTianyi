extends "res://src/media/decoder_factory.gd"
## GDExtension 音频工厂；未注册或实例化失败返回 null。
## 原生对象没有 GDScript 类型，动态调用只留在代理边界。

const PCM_DECODER_CLASS := "PcmStreamDecoder"
const M4A_DECODER_CLASS := "M4aDecoder"


class NativeDecoderProxy extends RefCounted:
	var _decoder: Object


	func _init(decoder: Object) -> void:
		_decoder = decoder


	func _notification(what: int) -> void:
		if what == NOTIFICATION_PREDELETE:
			if is_instance_valid(_decoder) and not _decoder is RefCounted:
				_decoder.free()
			_decoder = null


	func get_status() -> Dictionary:
		var result: Dictionary = _decoder.call(&"get_status")
		return result


	func read_frames(count: int) -> PackedVector2Array:
		var frames: PackedVector2Array = _decoder.call(&"read_frames", count)
		return frames


	func invoke(method: StringName, arguments: Array = []) -> Variant:
		return _decoder.callv(method, arguments)


class PcmStreamDecoderAdapter extends StreamDecoder:
	var _proxy: NativeDecoderProxy


	func _init(proxy: NativeDecoderProxy) -> void:
		_proxy = proxy


	func append(bytes: PackedByteArray) -> Dictionary:
		var result: Dictionary = _proxy.invoke(&"append", [bytes])
		return result


	func finish() -> Dictionary:
		var result: Dictionary = _proxy.invoke(&"finish")
		return result


	func read_frames(count: int) -> PackedVector2Array:
		return _proxy.read_frames(count)


	func get_status() -> Dictionary:
		return _proxy.get_status()


	func get_amplitude(index: int) -> float:
		return float(_proxy.invoke(&"get_amplitude", [index]))


	func get_waveform(buckets: int = DEFAULT_WAVEFORM_BUCKETS) -> PackedFloat32Array:
		var waveform: PackedFloat32Array = _proxy.invoke(&"get_waveform", [buckets])
		return waveform


class M4aAdapter extends M4aDecoderPort:
	var _proxy: NativeDecoderProxy


	func _init(proxy: NativeDecoderProxy) -> void:
		_proxy = proxy


	func open(bytes: PackedByteArray) -> bool:
		return bool(_proxy.invoke(&"open", [bytes]))


	func get_status() -> Dictionary:
		return _proxy.get_status()


	func read_frames(count: int) -> PackedVector2Array:
		return _proxy.read_frames(count)


	func close() -> void:
		_proxy.invoke(&"close")


func create_decoder() -> StreamDecoder:
	var proxy := _create_proxy(PCM_DECODER_CLASS)
	return PcmStreamDecoderAdapter.new(proxy) if proxy != null else null


func create_m4a() -> M4aDecoderPort:
	var proxy := _create_proxy(M4A_DECODER_CLASS)
	return M4aAdapter.new(proxy) if proxy != null else null


func _create_proxy(native_class: StringName) -> NativeDecoderProxy:
	if not ClassDB.class_exists(native_class):
		return null
	var decoder: Object = ClassDB.instantiate(native_class)
	return NativeDecoderProxy.new(decoder) if decoder != null else null
