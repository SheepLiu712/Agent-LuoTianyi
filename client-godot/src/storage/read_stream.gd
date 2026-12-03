extends RefCounted
## 字节流端口：音频缓存解码器只依赖本契约。
## 空返回值代表端口默认值；具体实现负责定义 null 文件与 EOF 的行为。


func get_buffer(_size: int) -> PackedByteArray:
	return PackedByteArray()


func get_length() -> int:
	return 0


func get_position() -> int:
	return 0


func close() -> void:
	pass
