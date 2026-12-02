extends SceneTree
const ServerAddress = preload("res://src/domain/server_address.gd")
const Api = preload("res://src/network/account_api.gd")
var failures: Array[String] = []
var _pending: Dictionary = {}

func check(ok: bool, message: String) -> void:
	if not ok:
		failures.append(message)
		print("FAIL: ", message)

func _initialize() -> void:
	call_deferred("run")

func start_slow(api, server: String) -> void:
	_pending = await api.request("login", server + "/slow", {"username":"test", "password":"synthetic-password"})

func start_slow_post(api, server: String) -> void:
	_pending = await api.request("auto_login", server + "/slowpost", {"username":"test", "token":"login-test"})

func run() -> void:
	var server := OS.get_environment("GODOT_TEST_SERVER")
	if server.is_empty() or not ClassDB.class_exists("WindowsSecurity"):
		print("ENVIRONMENT: local HTTP fixture and WindowsSecurity required")
		quit(2)
		return
	check(ServerAddress.normalize(" EXAMPLE.org:443/api/ ") == "https://example.org/api", "server canonicalization")
	check(ServerAddress.normalize("http://127.0.0.1:80") == "http://127.0.0.1", "default HTTP port removed")
	check(ServerAddress.normalize("https://[::1]:8443/") == "https://[::1]:8443", "IPv6 supported")
	for invalid in ["", "ftp://host", "https://user:pass@host", "https://host?token=x", "https://host:99999", "https://host/a b", "https://999.1.1.1", "https://1.2.3.999", "https://1.2.3.4.5"]:
		check(ServerAddress.normalize(invalid).is_empty(), "unsafe address rejected")
	var logger = preload("res://tests/support/recording_logger.gd").new()
	var api = Api.new(ClassDB.instantiate("WindowsSecurity"), 15.0, logger)
	root.add_child(api)
	var insecure: Dictionary = await api.request("login", "http://example.com", {"username":"test", "password":"synthetic-password"})
	check(not insecure.ok and insecure.code == "INSECURE_SERVER", "non-loopback plaintext HTTP is rejected")
	var login: Dictionary = await api.request("login", server, {"username":"test", "password":"synthetic-password", "ignored":"field"})
	check(login.ok and login.data.get("message_token") == "message-test", "encrypted password login succeeds")
	var registered: Dictionary = await api.request("register", server, {"username":"test", "password":"synthetic-password", "invite_code":"invite-test"})
	check(registered.ok, "registration fields accepted")
	var reset: Dictionary = await api.request("reset", server, {"new_username":"test", "new_password":"synthetic-password", "invite_code":"invite-test"})
	check(reset.ok, "account reset fields accepted")
	var automatic: Dictionary = await api.request("auto_login", server, {"username":"test", "token":"login-test"})
	check(automatic.ok, "auto login uses login token")
	await _check_unicode(api, server)
	await _check_structured_errors(api, server)
	await _check_key_rotation(api, server)
	for pair in [["reject", "AUTH_REJECTED"], ["empty_token", "INVALID_RESPONSE"], ["busy", "HTTP_ERROR"]]:
		var response: Dictionary = await api.request("login", server, {"username":pair[0], "password":"synthetic-password"})
		check(response.code == pair[1], "failure classification: " + pair[0])
	for pair in [["/badkey", "ENCRYPTION_ERROR"], ["/badjson", "PUBLIC_KEY_ERROR"], ["/redirect", "PUBLIC_KEY_ERROR"]]:
		var response: Dictionary = await api.request("login", server + pair[0], {"username":"test", "password":"synthetic-password"})
		check(response.code == pair[1], "public key failure: " + pair[0])
	await _check_request_timeout(server)
	start_slow(api, server)
	await create_timer(0.02).timeout
	var parallel: Dictionary = await api.request("login", server, {"username":"test", "password":"synthetic-password"})
	check(parallel.code == "BUSY", "concurrent account operation refused")
	api.cancel()
	api.cancel()
	await process_frame
	check(_pending.get("code") == "CANCELLED", "cancel resolves pending operation")
	var recovered: Dictionary = await api.request("login", server, {"username":"test", "password":"synthetic-password"})
	check(recovered.ok, "new request after cancel uses current server")
	_pending = {}
	start_slow_post(api, server)
	await create_timer(0.03).timeout
	api.cancel()
	await create_timer(0.6).timeout
	check(_pending.get("code") == "CANCELLED", "late POST success cannot restore cancelled session")
	api.queue_free()
	await process_frame
	print("Account API: ", "PASS" if failures.is_empty() else "FAIL")
	quit(0 if failures.is_empty() else 1)

func _check_unicode(api: Node, server: String) -> void:
	var fields := {"username":"unicode-account", "password":"密碼🌙éPass"}
	var response: Dictionary = await api.request("login", server, fields)
	check(response.ok, "Unicode password reaches real server RSA UTF-8 decryption for login")
	fields.invite_code = "invite-test"
	response = await api.request("register", server, fields)
	check(response.ok, "Unicode password reaches real server RSA UTF-8 decryption for registration")

func _check_structured_errors(api: Node, server: String) -> void:
	var nested: Dictionary = await api.request("login", server, {"username":"structured-nested", "password":"synthetic-password"})
	check(nested.code == "AGREEMENT_REQUIRED" and nested.agreement_version == "terms-v1", "nested business code and version survive non-200 response")
	check(nested.data.detail.message == "请阅读协议", "controlled structured detail survives")
	check(not JSON.stringify(nested).contains("MUST-NOT-ESCAPE"), "response does not expose credential or runtime fields")
	var flat: Dictionary = await api.request("login", server, {"username":"structured-flat", "password":"synthetic-password"})
	check(flat.code == "AGREEMENT_REQUIRED" and flat.error_code == "AGREEMENT_REQUIRED", "error_code alias remains available")
	check(flat.agreement.version == "terms-v1" and flat.agreement.required, "controlled agreement metadata survives")
	check(not flat.data.has("token"), "uncontrolled error fields are excluded")
	var validation: Dictionary = await api.request("login", server, {"username":"structured-validation", "password":"synthetic-password"})
	check(validation.data.detail[0].loc == ["body", "password"], "controlled validation error list survives non-200 response")
	check(not JSON.stringify(validation).contains("MUST-NOT-ESCAPE"), "validation input echo is not exposed")

func _check_key_rotation(api: Node, server: String) -> void:
	var fields := {"username":"rotated", "password":"synthetic-password", "invite_code":"invite-test",
		"registration_request_id":"rotation-request", "agreement_version":"terms-v1", "accepted":true}
	var response: Dictionary = await api.request("register", server + "/rotate", fields)
	check(response.ok, "PASSWORD_DECRYPT_FAILED refreshes public key and retries successfully")
	fields.username = "decrypt-twice"
	fields.registration_request_id = "rotation-limit"
	response = await api.request("register", server + "/rotate-fail", fields)
	check(response.code == "PASSWORD_DECRYPT_FAILED", "second decryption error is returned without unbounded retry")
	var accepted: Dictionary = await api.accept_agreement(server + "/rotate-agree", "terms-v1",
		{"kind":"password", "username":"rotated", "password":"synthetic-password"})
	check(accepted.ok, "agreement accept refreshes public key and retries after decryption failure")
	var http = preload("res://src/network/json_request.gd").new(15.0, 8*1024*1024, preload("res://tests/support/recording_logger.gd").new())
	root.add_child(http)
	var stats: Dictionary = await http.send(server + "/__fixture/stats", HTTPClient.METHOD_GET)
	var rotated: Array = stats.data.submissions.filter(func(item): return item.id == "rotation-request")
	var failed: Array = stats.data.submissions.filter(func(item): return item.id == "rotation-limit")
	check(rotated.size() == 2 and failed.size() == 2, "each key refresh keeps the same request identity and sends at most twice")
	http.queue_free()

func _check_request_timeout(server: String) -> void:
	var timeout_api = Api.new(ClassDB.instantiate("WindowsSecurity"), 0.15, preload("res://tests/support/recording_logger.gd").new())
	root.add_child(timeout_api)
	var response: Dictionary = await timeout_api.request("login", server + "/slow", {"username":"test", "password":"synthetic-password"})
	check(response.code == "TIMEOUT", "public key failure: /slow")
	timeout_api.queue_free()
	await process_frame
