extends "res://src/platform/secret_protection.gd"
## WindowsSecurity 凭据保护实现；原生对象和非标准结果不泄漏到存储层。


func is_available() -> bool:
	return ClassDB.class_exists(NATIVE_SECURITY_CLASS)


func protect_secret(plain: PackedByteArray, scope: PackedByteArray) -> Dictionary:
	return _call_security(&"protect_secret", plain, scope, PROTECT_FAILED_CODE)


func unprotect_secret(cipher: PackedByteArray, scope: PackedByteArray) -> Dictionary:
	return _call_security(&"unprotect_secret", cipher, scope, UNPROTECT_FAILED_CODE)


func _create_security() -> Object:
	if not ClassDB.class_exists(NATIVE_SECURITY_CLASS):
		return null
	return ClassDB.instantiate(NATIVE_SECURITY_CLASS) as Object


func _call_security(method: StringName, data: PackedByteArray, scope: PackedByteArray, code: String) -> Dictionary:
	var security: Object = _create_security()
	if security == null:
		return _make_unavailable_result()
	var raw: Variant = security.call(method, data, scope)
	if not security is RefCounted:
		security.free()
	if not raw is Dictionary:
		return {"ok": false, "code": code, "detail": "Invalid secret protection result.", "data": PackedByteArray()}
	var result: Dictionary = raw
	var bytes: Variant = result.get("data", PackedByteArray())
	var is_ok := bool(result.get("ok", false)) and bytes is PackedByteArray
	return {
		"ok": is_ok, "code": "OK" if is_ok else code,
		"detail": "" if is_ok else str(result.get("detail", result.get("error", code))),
		"data": bytes if is_ok else PackedByteArray(),
	}
