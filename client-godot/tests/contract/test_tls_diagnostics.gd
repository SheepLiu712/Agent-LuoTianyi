extends "res://tests/support/test_harness.gd"

const Diagnostics = preload("res://src/network/tls_diagnostics.gd")


func _run_all() -> void:
	var trusted: String = OS.get_environment("GODOT_TEST_TLS_SERVER")
	var untrusted: String = OS.get_environment("GODOT_TEST_TLS_UNTRUSTED_SERVER")
	var ca_path: String = OS.get_environment("GODOT_TEST_TLS_CA")
	if not trusted.begins_with("https://127.0.0.1:") or not untrusted.begins_with("https://127.0.0.1:"):
		_fail("missing loopback TLS fixture addresses")
		return
	var certificate: X509Certificate = X509Certificate.new()
	_eq(certificate.load(ca_path), OK, "fixture CA loaded")
	var options: TLSOptions = TLSOptions.client(certificate)
	_check(not options.is_unsafe_client(), "strict TLS client validates fixture CA")
	var diagnostics: Diagnostics = Diagnostics.new()
	diagnostics.set("_tls_options", options)
	var result: Dictionary = await diagnostics.probe_wss_async(trusted, root, 2000)
	_eq(result.get("ok", false), true, "trusted TLS and WebSocket handshakes")
	_eq(result.get("code", ""), "OK", "trusted diagnostic code")
	_eq(result.get("stage", ""), "OK", "trusted diagnostic stage")
	_eq(Diagnostics.compute_exit_code({"ok": result.get("ok", false), "wss": result}), 0,
		"trusted diagnostic exit code")
	await _http(trusted, options, true)
	var print_errors: bool = Engine.print_error_messages
	Engine.print_error_messages = false
	result = await diagnostics.probe_wss_async(untrusted, root, 2000)
	Engine.print_error_messages = print_errors
	_eq(result.get("ok", true), false, "untrusted TLS handshake denied")
	_eq(result.get("stage", ""), "TLS", "untrusted failure at certificate validation")
	_eq(result.get("code", ""), "TLS_HANDSHAKE_FAILED", "untrusted diagnostic code")
	_eq(Diagnostics.compute_exit_code({"ok": false, "wss": result}), 2, "TLS trust failure exit code")
	await _http(untrusted, options, false)
	_check(not options.is_unsafe_client(), "negative handshake keeps strict TLS options")
	_check(not _read_text("res://src/network/tls_diagnostics.gd").contains("client_unsafe"),
		"production diagnostic contains no client_unsafe fallback")
	result = await diagnostics.probe_wss_async(trusted, root, 2000)
	_eq(result.get("ok", false), true, "trusted endpoint still works after rejected certificate")


func _http(base: String, options: TLSOptions, expected_success: bool) -> void:
	var http: HTTPRequest = HTTPRequest.new()
	http.timeout = 3.0
	root.add_child(http)
	http.set_tls_options(options)
	var print_errors: bool = Engine.print_error_messages
	if not expected_success:
		Engine.print_error_messages = false
	var error: Error = http.request(base + "/auth/public_key")
	_eq(error, OK, "TLS HTTP request starts")
	if error == OK:
		var response: Array[Variant] = await http.request_completed
		if expected_success:
			_eq(response[0], HTTPRequest.RESULT_SUCCESS, "trusted HTTP succeeds")
			_eq(response[1], 200, "trusted HTTPS status")
		else:
			_eq(response[0], HTTPRequest.RESULT_TLS_HANDSHAKE_ERROR, "untrusted HTTP certificate error")
			_eq(response[1], 0, "untrusted TLS sends no HTTP request")
	Engine.print_error_messages = print_errors
	http.queue_free()
	await _frames(2)
