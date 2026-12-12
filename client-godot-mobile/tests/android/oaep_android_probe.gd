extends Node
## Android-only OAEP login probe against the synthetic mock chat server.
##
## This is a test entry point, never part of the shipped app. Run it from a
## copied project only:
##
## 1. Copy ``client-godot-mobile`` to a disposable test copy.
## 2. Write ``res://tests/android/probe_config.json`` in the copy:
##    ``{"address": "http://127.0.0.1:8765",
##       "cases": [{"username": "probe-cjk", "password": "洛天依 ..."}]}``
##    (each password must be one of the mock's ``--account USER:PASSWORD``
##    entries).
## 3. Point ``run/main_scene`` in the copy's project.godot at
##    ``res://tests/android/oaep_android_probe.tscn``.
## 4. Build a DEBUG package of the copy (never a release package), install it
##    on the emulator, run
##    ``adb reverse tcp:8765 tcp:8765`` and start the mock server, then launch
##    the test package.
##
## The probe fetches the synthetic public key, encrypts each Unicode password
## through the Android password branch (JavaClassWrapper -> JCA OAEP
## SHA-256/MGF1-SHA256), lets the mock decrypt it and prints PASS/FAIL per
## case. Passwords and ciphertext are never printed.

const HttpClient = preload("res://src/network/http_client.gd")
const PasswordEncryption = preload("res://src/account/password_encryption.gd")

const CONFIG_PATH := "res://tests/android/probe_config.json"
const PROBE_TIMEOUT_MS := 90000

var _http: HttpClient
var _started_at_ms := 0
var _finished := false


func _ready() -> void:
	if OS.get_name() != "Android":
		print("ANDROID_OAEP SKIP (not running on Android)")
		get_tree().quit(0)
		return
	_started_at_ms = Time.get_ticks_msec()
	_run()


func _process(_delta: float) -> void:
	if (
		not _finished
		and _started_at_ms > 0
		and Time.get_ticks_msec() - _started_at_ms > PROBE_TIMEOUT_MS
	):
		printerr("ANDROID_OAEP FAIL timeout")
		_finish(1)


func _run() -> void:
	var config := _load_config()
	if config.is_empty():
		_finish(1)
		return
	var address := str(config.get("address", "")).strip_edges()
	var cases: Array = config.get("cases", [])
	if address.is_empty() or cases.is_empty():
		printerr("ANDROID_OAEP FAIL probe_config.json 缺少 address 或 cases")
		_finish(1)
		return
	_http = HttpClient.new()
	add_child(_http)
	var encryptor := PasswordEncryption.new()
	var key_result: Dictionary = await _http.request_json(
		address, "/auth/public_key", HTTPClient.METHOD_GET
	)
	if not bool(key_result.get("ok", false)):
		printerr("ANDROID_OAEP FAIL 获取合成公钥失败")
		_finish(1)
		return
	var public_key := str(key_result.get("data", {}).get("public_key", ""))
	var failures := 0
	for index in range(cases.size()):
		var case_data: Dictionary = cases[index]
		var username := str(case_data.get("username", ""))
		var password := str(case_data.get("password", ""))
		var encrypted: Dictionary = encryptor.encrypt_password(public_key, password)
		if not bool(encrypted.get("ok", false)):
			printerr(
				"ANDROID_OAEP CASE %d FAIL encrypt code=%s"
				% [index, str(encrypted.get("code", ""))]
			)
			failures += 1
			continue
		var body := {
			"username": username,
			"password": Marshalls.raw_to_base64(encrypted.get("data", PackedByteArray())),
		}
		var login_result: Dictionary = await _http.request_json(
			address, "/auth/login", HTTPClient.METHOD_POST, body
		)
		body.erase("password")
		var returned_user := str(login_result.get("data", {}).get("user_id", ""))
		var ok := bool(login_result.get("ok", false)) and returned_user == username
		print(
			"ANDROID_OAEP CASE %d %s username=%s"
			% [index, "PASS" if ok else "FAIL", username]
		)
		if not ok:
			failures += 1
	print(
		"ANDROID_OAEP %s (%d cases)"
		% ["PASS" if failures == 0 else "FAIL", cases.size()]
	)
	_finish(0 if failures == 0 else 1)


func _load_config() -> Dictionary:
	if not FileAccess.file_exists(CONFIG_PATH):
		printerr("ANDROID_OAEP FAIL 缺少 " + CONFIG_PATH)
		return {}
	var text := FileAccess.get_file_as_string(CONFIG_PATH)
	var parsed: Variant = JSON.parse_string(text)
	if not parsed is Dictionary:
		printerr("ANDROID_OAEP FAIL probe_config.json 不是 JSON 对象")
		return {}
	return parsed


func _finish(code: int) -> void:
	if _finished:
		return
	_finished = true
	get_tree().quit(code)
