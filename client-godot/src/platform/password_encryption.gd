extends Resource
## 密码加密端口；结果固定包含 ok、code（字符串）、detail 与 data（字节）。

const ERROR_CODE := "ENCRYPTION_ERROR"
const NATIVE_SECURITY_CLASS := "WindowsSecurity"


## 平台是否提供密码加密能力。
func is_available() -> bool:
	return false


## 不可用时返回可观测的 ENCRYPTION_ERROR，不保留密码原文。
func encrypt_password(_public_key: String, _password: String) -> Dictionary:
	return {"ok": false, "code": ERROR_CODE, "detail": "Password encryption is unavailable.", "data": PackedByteArray()}
