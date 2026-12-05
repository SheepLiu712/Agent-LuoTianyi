extends "res://src/network/ca_bundle_reader.gd"
## Godot 平台实现：读取 CA 文件并让引擎解析信任链。

const Defaults = preload("res://src/network/network_defaults.gd")
const MAX_BUNDLE_BYTES := Defaults.TLS_MAX_BUNDLE_BYTES


func read(path: String) -> Dictionary:
	if path.is_empty() or not FileAccess.file_exists(path):
		return {"present": false, "bytes": PackedByteArray(), "loaded": false}
	var file := FileAccess.open(path, FileAccess.READ)
	if file == null or file.get_length() > MAX_BUNDLE_BYTES:
		return {"present": true, "bytes": PackedByteArray(), "loaded": false}
	var length := file.get_length()
	var bytes := file.get_buffer(length)
	file.close()
	# X509Certificate.load 仅接受路径；二次 IO 是 API 限制，bytes 用于证书计数与 SHA256。
	return {
		"present": true, "bytes": bytes,
		"loaded": bytes.size() == length and X509Certificate.new().load(path) == OK,
	}
