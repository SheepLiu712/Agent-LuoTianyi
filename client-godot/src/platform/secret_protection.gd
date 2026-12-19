extends Resource
## 凭据保护端口；结果固定为 {ok, code: String, detail: String, data: PackedByteArray}。

const UNAVAILABLE_CODE := "SECURITY_UNAVAILABLE"
const PROTECT_FAILED_CODE := "PROTECT_FAILED"
const UNPROTECT_FAILED_CODE := "UNPROTECT_FAILED"
const NATIVE_SECURITY_CLASS := "WindowsSecurity"


## 平台是否提供凭据保护能力。
func is_available() -> bool:
	return false


## scope 是账号作用域；不可用时不返回明文数据。
func protect_secret(_plain: PackedByteArray, _scope: PackedByteArray) -> Dictionary:
	return _make_unavailable_result()


## 使用与保护时相同的 scope 还原凭据。
func unprotect_secret(_cipher: PackedByteArray, _scope: PackedByteArray) -> Dictionary:
	return _make_unavailable_result()


func _make_unavailable_result() -> Dictionary:
	return {
		"ok": false, "code": UNAVAILABLE_CODE,
		"detail": "Secret protection is unavailable.", "data": PackedByteArray(),
	}
