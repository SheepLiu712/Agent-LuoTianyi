extends RefCounted
## Android-only RSAES-OAEP password encryption.
##
## The wire contract is RSAES-OAEP with SHA-256 for both the digest and MGF1 and
## an empty label, matching the server's RSA-OAEP expectation. The
## implementation delegates to the platform's javax.crypto provider through
## JavaClassWrapper. `RSA/ECB/OAEPPadding` is used together with an explicit
## OAEPParameterSpec so the provider cannot fall back to SHA-1 defaults.
## Non-Android platforms fail closed: there is deliberately no pure-GDScript RSA
## fallback, because a hand-written bignum implementation is too risky for
## credential handling.

const KEY_ALGORITHM := "RSA"
const TRANSFORMATION := "RSA/ECB/OAEPPadding"
const DIGEST_ALGORITHM := "SHA-256"
const MGF_ALGORITHM := "MGF1"
const ENCRYPT_MODE := 1 # javax.crypto.Cipher.ENCRYPT_MODE


func is_available() -> bool:
	return OS.has_feature("android") and Engine.has_singleton("JavaClassWrapper")


func encrypt_password(public_key_pem: String, password: String) -> Dictionary:
	if not is_available():
		return _failure("ENCRYPTION_UNAVAILABLE", "当前平台不支持密码加密")
	var der := _decode_pem(public_key_pem)
	if der.is_empty():
		return _failure("ENCRYPTION_ERROR", "服务器公钥无效")
	var wrapper: Variant = Engine.get_singleton("JavaClassWrapper")
	if wrapper == null:
		return _failure("ENCRYPTION_UNAVAILABLE", "Java 环境不可用")
	_drain_exception(wrapper)
	var key := _build_public_key(wrapper, der)
	if not bool(key.get("ok", false)):
		return _failure(
			str(key.get("code", "ENCRYPTION_ERROR")), str(key.get("detail", ""))
		)
	var oaep := _build_oaep(wrapper)
	if not bool(oaep.get("ok", false)):
		return _failure(
			str(oaep.get("code", "ENCRYPTION_ERROR")), str(oaep.get("detail", ""))
		)
	return _run_cipher(wrapper, key["value"], oaep["value"], password)


func _build_public_key(wrapper: Variant, der: PackedByteArray) -> Dictionary:
	var key_factory_class: Variant = _wrap_class(wrapper, "java.security.KeyFactory")
	if key_factory_class == null:
		return _failure("ENCRYPTION_ERROR", "无法加载 RSA 实现")
	var key_factory: Variant = key_factory_class.getInstance(KEY_ALGORITHM)
	if not _call_ok(wrapper, key_factory):
		return _failure("ENCRYPTION_ERROR", "无法初始化 RSA 实现")
	var key_spec_class: Variant = _wrap_class(wrapper, "java.security.spec.X509EncodedKeySpec")
	if key_spec_class == null:
		return _failure("ENCRYPTION_ERROR", "无法加载服务器公钥格式")
	var key_spec: Variant = key_spec_class.X509EncodedKeySpec(der)
	if not _call_ok(wrapper, key_spec):
		return _failure("ENCRYPTION_ERROR", "服务器公钥格式无效")
	var public_key: Variant = key_factory.generatePublic(key_spec)
	if not _call_ok(wrapper, public_key):
		return _failure("ENCRYPTION_ERROR", "服务器公钥格式无效")
	return {"ok": true, "value": public_key}


func _build_oaep(wrapper: Variant) -> Dictionary:
	var mgf_class: Variant = _wrap_class(wrapper, "java.security.spec.MGF1ParameterSpec")
	var label_class: Variant = _wrap_class(wrapper, "javax.crypto.spec.PSource$PSpecified")
	var oaep_class: Variant = _wrap_class(wrapper, "javax.crypto.spec.OAEPParameterSpec")
	if mgf_class == null or label_class == null or oaep_class == null:
		return _failure("ENCRYPTION_ERROR", "无法加载 OAEP 参数")
	var mgf_spec: Variant = mgf_class.MGF1ParameterSpec(DIGEST_ALGORITHM)
	if not _call_ok(wrapper, mgf_spec):
		return _failure("ENCRYPTION_ERROR", "无法配置 OAEP 参数")
	# Nested classes use their binary name for the constructor method, so this
	# is invoked dynamically rather than through a dotted method expression.
	var label: Variant = label_class.call("PSource$PSpecified", PackedByteArray())
	if not _call_ok(wrapper, label):
		return _failure("ENCRYPTION_ERROR", "无法配置 OAEP 标签")
	var oaep: Variant = oaep_class.OAEPParameterSpec(
		DIGEST_ALGORITHM, MGF_ALGORITHM, mgf_spec, label
	)
	if not _call_ok(wrapper, oaep):
		return _failure("ENCRYPTION_ERROR", "无法配置 OAEP 参数")
	return {"ok": true, "value": oaep}


func _run_cipher(
	wrapper: Variant, public_key: Variant, oaep: Variant, password: String
) -> Dictionary:
	var cipher_class: Variant = _wrap_class(wrapper, "javax.crypto.Cipher")
	if cipher_class == null:
		return _failure("ENCRYPTION_ERROR", "无法加载加密实现")
	var cipher: Variant = cipher_class.getInstance(TRANSFORMATION)
	if not _call_ok(wrapper, cipher):
		return _failure("ENCRYPTION_ERROR", "无法初始化加密实现")
	cipher.init(ENCRYPT_MODE, public_key, oaep)
	if not _void_call_ok(wrapper):
		return _failure("ENCRYPTION_ERROR", "服务器公钥不受支持")
	var encrypted: Variant = cipher.doFinal(password.to_utf8_buffer())
	if not _call_ok(wrapper, encrypted) or not encrypted is PackedByteArray:
		return _failure("ENCRYPTION_ERROR", "密码加密失败")
	var data: PackedByteArray = encrypted
	if data.is_empty():
		return _failure("ENCRYPTION_ERROR", "密码加密失败")
	return {"ok": true, "code": "", "detail": "", "data": data}


## Resolves a Java class and clears any wrapper exception. The exception is
## consumed even when wrap() returns a non-null empty class, so the next call
## cannot inherit stale error state.
static func _wrap_class(wrapper: Variant, java_class_name: String) -> Variant:
	var klass: Variant = wrapper.wrap(java_class_name)
	var exception: Variant = wrapper.get_exception()
	if klass == null or exception != null:
		return null
	return klass


## Called after every Java invocation. get_exception() also clears the wrapper
## error state, so a failure aborts the whole login attempt instead of leaking
## a partially configured cipher.
static func _call_ok(wrapper: Variant, value: Variant) -> bool:
	return value != null and wrapper.get_exception() == null


## Java void methods return null even on success, so only the exception state
## distinguishes success from failure (see JavaClass::_call_method in 4.7.1).
static func _void_call_ok(wrapper: Variant) -> bool:
	return wrapper.get_exception() == null


static func _drain_exception(wrapper: Variant) -> void:
	wrapper.get_exception()


static func _decode_pem(pem: String) -> PackedByteArray:
	var body := ""
	for line in pem.split("\n"):
		var trimmed := line.strip_edges()
		if trimmed.is_empty() or trimmed.begins_with("-----"):
			continue
		body += trimmed
	if body.is_empty():
		return PackedByteArray()
	return Marshalls.base64_to_raw(body)


static func _failure(code: String, detail: String) -> Dictionary:
	return {"ok": false, "code": code, "detail": detail, "data": PackedByteArray()}
