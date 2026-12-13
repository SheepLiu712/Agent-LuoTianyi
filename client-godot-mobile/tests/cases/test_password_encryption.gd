extends "res://tests/support/test_case.gd"

const Fixtures = preload("res://tests/support/test_fixtures.gd")
const PasswordEncryption = preload("res://src/account/password_encryption.gd")


class FakeWrapper:
	var exception: Variant = null
	var wrap_value: Variant = null

	func wrap(_java_class_name: String) -> Variant:
		return wrap_value

	func get_exception() -> Variant:
		return exception


func case_name() -> String:
	return "password_encryption"


func run() -> void:
	var fixture: Variant = Fixtures.load_json("auth.json")
	if not (fixture is Dictionary):
		check(false, "auth.json fixture missing")
		return
	var pem := str(fixture.get("public_key_pem", ""))
	check(not pem.is_empty(), "fixture provides a public key")

	# Java void methods return null on success; only the exception state matters.
	var wrapper := FakeWrapper.new()
	check(PasswordEncryption._void_call_ok(wrapper), "void call without exception succeeds")
	wrapper.exception = "boom"
	check(not PasswordEncryption._void_call_ok(wrapper), "void call with exception fails")
	check(
		not PasswordEncryption._call_ok(wrapper, null), "null object result fails closed"
	)

	# Constructors must be called by their class-name method; 4.7.1 exposes no
	# JavaClass.new(). The source guard catches a regression that headless tests
	# cannot execute on non-Android platforms.
	var source := FileAccess.get_file_as_string(
		"res://src/account/password_encryption.gd"
	)
	check(not source.is_empty(), "password encryption source is readable")
	check(not source.contains(".new("), "Java classes are not constructed with new()")
	check(
		source.contains(".X509EncodedKeySpec("),
		"X509EncodedKeySpec uses its class-name constructor"
	)
	check(
		source.contains(".MGF1ParameterSpec("),
		"MGF1ParameterSpec uses its class-name constructor"
	)
	check(
		source.contains('call("PSource$PSpecified"'),
		"nested PSpecified uses its binary constructor name"
	)
	check(
		source.contains(".OAEPParameterSpec("),
		"OAEPParameterSpec uses its class-name constructor"
	)

	wrapper.exception = null
	wrapper.wrap_value = "class"
	check(
		PasswordEncryption._wrap_class(wrapper, "example.Class") == "class",
		"wrap success returns the class"
	)
	wrapper.wrap_value = null
	wrapper.exception = "boom"
	check(
		PasswordEncryption._wrap_class(wrapper, "example.Class") == null,
		"wrap failure consumes and rejects the exception"
	)

	var encryptor := PasswordEncryption.new()
	if OS.get_name() != "Android":
		check(not encryptor.is_available(), "desktop has no Android Java bridge")
		var unavailable: Dictionary = encryptor.encrypt_password(pem, "secret")
		equal(str(unavailable.get("code", "")), "ENCRYPTION_UNAVAILABLE", "fails closed")
		check(
			(unavailable.get("data", PackedByteArray()) as PackedByteArray).is_empty(),
			"no ciphertext on unavailable platforms"
		)
		return

	# Android-only branch: the platform provider performs the actual OAEP
	# operation, so this checks the bridge and ciphertext shape rather than
	# re-deriving RSA in GDScript.
	check(encryptor.is_available(), "Android exposes JavaClassWrapper")
	var first: Dictionary = encryptor.encrypt_password(pem, "测试密码")
	check(bool(first.get("ok", false)), "Android encryption succeeds")
	var first_data: PackedByteArray = first.get("data", PackedByteArray())
	equal(first_data.size(), 256, "RSA-2048 ciphertext size")
	var second: Dictionary = encryptor.encrypt_password(pem, "测试密码")
	check(bool(second.get("ok", false)), "Android encryption is repeatable")
	check(
		first_data != (second.get("data", PackedByteArray()) as PackedByteArray),
		"OAEP randomness produces distinct ciphertexts"
	)
	var invalid: Dictionary = encryptor.encrypt_password("not a pem", "secret")
	equal(str(invalid.get("code", "")), "ENCRYPTION_ERROR", "invalid key fails closed")
