extends Resource
## CA bundle 读取端口：network 只消费探测结果，不直接触碰文件系统。

const KEY_PRESENT := "present"
const KEY_BYTES := "bytes"
const KEY_LOADED := "loaded"


## 返回 {present: bool, bytes: PackedByteArray, loaded: bool}。
func read(_path: String) -> Dictionary:
	return {
		KEY_PRESENT: false,
		KEY_BYTES: PackedByteArray(),
		KEY_LOADED: false,
	}
