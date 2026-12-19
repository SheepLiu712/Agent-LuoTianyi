extends "res://src/platform/password_encryption.gd"
## WindowsSecurity 加密适配器；原生动态调用仅限此边界，结果统一为端口契约。


func is_available() -> bool:
	return ClassDB.class_exists(NATIVE_SECURITY_CLASS)


func encrypt_password(public_key: String, password: String) -> Dictionary:
	var security: Object = _create_security()
	if security == null:
		return super.encrypt_password(public_key, password)
	var raw: Variant = security.call("encrypt_password", public_key, password)
	if not security is RefCounted:
		security.free()
	if not raw is Dictionary:
		return {"ok": false, "code": ERROR_CODE, "detail": "Invalid encryption result.", "data": PackedByteArray()}
	var result: Dictionary = raw
	var data: Variant = result.get("data", PackedByteArray())
	var is_ok := bool(result.get("ok", false)) and data is PackedByteArray
	return {
		"ok": is_ok, "code": "OK" if is_ok else ERROR_CODE,
		"detail": "" if is_ok else str(result.get("detail", result.get("error", "Password encryption failed."))),
		"data": data if is_ok else PackedByteArray(),
	}


func _create_security() -> Object:
	if not ClassDB.class_exists(NATIVE_SECURITY_CLASS):
		return null
	return ClassDB.instantiate(NATIVE_SECURITY_CLASS) as Object
