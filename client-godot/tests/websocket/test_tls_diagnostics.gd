extends SceneTree

const TlsDiagnostics = preload("res://src/network/tls_diagnostics.gd")

const FIXTURE_DIR := "res://tests/fixtures/tls/"
const TRUSTED_CERT := FIXTURE_DIR + "trusted_server.pem"
const TRUSTED_KEY := FIXTURE_DIR + "trusted_server.key"
const TRUSTED_CA := FIXTURE_DIR + "ca.pem"
const UNTRUSTED_CERT := FIXTURE_DIR + "untrusted_server.pem"
const UNTRUSTED_KEY := FIXTURE_DIR + "untrusted_server.key"

var failures: Array[String] = []
var _host: Node
var _wss: TCPServer
var _wss_broken: TCPServer
var _plain: TCPServer
var _trusted_options: TLSOptions
var _untrusted_options: TLSOptions
var _running := true


func _initialize() -> void:
	call_deferred("run")


func check(ok: bool, label: String) -> void:
	if not ok:
		failures.append(label)
		print("FAIL: ", label)


func run() -> void:
	_check_arguments()
	_check_mapping()
	_host = Node.new()
	root.add_child(_host)
	var fixtures := _load_fixtures()
	check(bool(fixtures.get("ok", false)), "static TLS fixtures load")
	if bool(fixtures.get("ok", false)):
		_wss = _start_server(_trusted_options)
		_wss_broken = _start_server(_trusted_options)
		_plain = _start_server(null)
		var fixture_ok := _wss != null and _wss_broken != null and _plain != null
		check(fixture_ok, "loopback TLS/HTTP fixtures listen")
		if fixture_ok:
			_spawn_loop(_wss, "websocket", _trusted_options)
			_spawn_loop(_wss_broken, "http400", _trusted_options)
			_spawn_loop(_plain, "http200", null)
			var url := "https://127.0.0.1:%d" % _wss.get_local_port()
			var broken_url := "https://127.0.0.1:%d" % _wss_broken.get_local_port()
			var plain_url := "http://127.0.0.1:%d" % _plain.get_local_port()
			await _check_untrusted_certificate(url)
			await _check_trusted_certificate(url)
			await _check_certificate_capture(url)
			await _check_handshake_stage(broken_url)
			await _check_http_and_wss_separation(plain_url)
	_check_cli_integration()
	_check_untrusted_fixture()
	_running = false
	await process_frame
	_stop_servers()
	_host.queue_free()
	await process_frame
	print("TLS diagnostics: ", "PASS" if failures.is_empty() else "FAIL")
	quit(0 if failures.is_empty() else 1)


func _check_arguments() -> void:
	var attached: Dictionary = TlsDiagnostics.parse_arguments(
		PackedStringArray(["--diagnose-tls=https://example.com"]))
	check(str(attached.get("base_url", "")) == "https://example.com", "attached URL parses")
	var separated: Dictionary = TlsDiagnostics.parse_arguments(
		PackedStringArray(["--diagnose-tls", "https://example.com"]))
	check(str(separated.get("base_url", "")) == "https://example.com", "separated URL parses")
	var bare: Dictionary = TlsDiagnostics.parse_arguments(PackedStringArray(["--diagnose-tls"]))
	check(str(bare.get("base_url", "x")) == "", "bare flag keeps saved/default server")
	var absent: Dictionary = TlsDiagnostics.parse_arguments(PackedStringArray(["--preview"]))
	check(not bool(absent.get("requested", true)), "diagnose requires its own flag")


func _check_mapping() -> void:
	check(TlsDiagnostics.exit_code_for({"ok":true, "wss":{"ok":true, "stage":"OK"}}) == 0,
		"success exits 0")
	check(TlsDiagnostics.exit_code_for({"ok":false, "wss":{"ok":false, "stage":"TLS"}}) == 2,
		"trust failure exits 2")
	check(TlsDiagnostics.exit_code_for({"ok":false, "wss":{"ok":false, "stage":"HANDSHAKE"}}) == 3,
		"WSS handshake failure exits 3")
	check(TlsDiagnostics.exit_code_for(
		TlsDiagnostics.failure_report("x", "INVALID_BASE_URL", "")) == 1,
		"argument failure exits 1")


func _load_fixtures() -> Dictionary:
	var ca := X509Certificate.new()
	if ca.load(TRUSTED_CA) != OK:
		return {"ok":false}
	var trusted := X509Certificate.new()
	if trusted.load(TRUSTED_CERT) != OK:
		return {"ok":false}
	var trusted_key := CryptoKey.new()
	if trusted_key.load(TRUSTED_KEY) != OK:
		return {"ok":false}
	var untrusted := X509Certificate.new()
	if untrusted.load(UNTRUSTED_CERT) != OK:
		return {"ok":false}
	var untrusted_key := CryptoKey.new()
	if untrusted_key.load(UNTRUSTED_KEY) != OK:
		return {"ok":false}
	_trusted_options = TLSOptions.server(trusted_key, trusted)
	_untrusted_options = TLSOptions.server(untrusted_key, untrusted)
	return {"ok":true, "ca":ca, "trusted":trusted, "untrusted":untrusted}


func _start_server(options: TLSOptions) -> TCPServer:
	var server := TCPServer.new()
	if server.listen(0, "127.0.0.1") != OK:
		return null
	return server


## 每个夹具端口只按一种方式应答：完整 WebSocket、TLS 上返回 HTTP 400、或纯 HTTP 200。
func _spawn_loop(server: TCPServer, mode: String, options: TLSOptions) -> void:
	while _running and is_instance_valid(server) and server.is_listening():
		if server.is_connection_available():
			var tcp := server.take_connection()
			if tcp != null:
				_handle_connection(tcp, options, mode)
		await process_frame


func _handle_connection(tcp: StreamPeerTCP, options: TLSOptions, mode: String) -> void:
	if options == null:
		await _answer_http(tcp)
		return
	var tls := StreamPeerTLS.new()
	if tls.accept_stream(tcp, options) != OK:
		tcp.disconnect_from_host()
		return
	var deadline := Time.get_ticks_msec() + 4000
	while Time.get_ticks_msec() < deadline and _running:
		tls.poll()
		var status := tls.get_status()
		if status == StreamPeerTLS.STATUS_CONNECTED:
			if mode == "websocket":
				await _accept_websocket(tls)
			else:
				await _read_http_request(tls)
				if tls.get_status() == StreamPeerTLS.STATUS_CONNECTED:
					tls.put_data(("HTTP/1.1 400 Bad Request\r\nContent-Type: application/json\r\n" +
						"Content-Length: 2\r\nConnection: close\r\n\r\n{}").to_utf8_buffer())
			break
		if status == StreamPeerTLS.STATUS_ERROR or status == StreamPeerTLS.STATUS_ERROR_HOSTNAME_MISMATCH:
			break
		await process_frame
	tls.disconnect_from_stream()
	tcp.disconnect_from_host()


func _accept_websocket(tls: StreamPeerTLS) -> void:
	var peer := WebSocketPeer.new()
	if peer.accept_stream(tls) != OK:
		return
	var deadline := Time.get_ticks_msec() + 3000
	while Time.get_ticks_msec() < deadline and _running:
		peer.poll()
		var state := peer.get_ready_state()
		if state == WebSocketPeer.STATE_OPEN:
			await process_frame
			peer.close()
			return
		if state == WebSocketPeer.STATE_CLOSED:
			return
		await process_frame
	peer.close()


func _read_http_request(tls: StreamPeerTLS) -> void:
	var deadline := Time.get_ticks_msec() + 1000
	var buffer := PackedByteArray()
	while Time.get_ticks_msec() < deadline and _running:
		var status := tls.get_status()
		if status != StreamPeerTLS.STATUS_CONNECTED and status != StreamPeerTLS.STATUS_HANDSHAKING:
			return
		tls.poll()
		if tls.get_status() != StreamPeerTLS.STATUS_CONNECTED:
			return
		var available := tls.get_available_bytes()
		if available > 0:
			var chunk := tls.get_partial_data(available)
			if int(chunk[0]) == OK:
				buffer.append_array(chunk[1])
			if buffer.get_string_from_utf8().contains("\r\n\r\n"):
				return
		await process_frame


func _answer_http(tcp: StreamPeerTCP) -> void:
	var deadline := Time.get_ticks_msec() + 2000
	var buffer := PackedByteArray()
	while Time.get_ticks_msec() < deadline and _running:
		tcp.poll()
		if tcp.get_status() != StreamPeerTCP.STATUS_CONNECTED:
			break
		var available := tcp.get_available_bytes()
		if available > 0:
			var chunk := tcp.get_partial_data(available)
			if int(chunk[0]) == OK:
				buffer.append_array(chunk[1])
			if not buffer.is_empty() and int(buffer[0]) == 0x16:
				break
			if buffer.get_string_from_utf8().contains("\r\n\r\n"):
				break
		await process_frame
	if is_instance_valid(tcp) and tcp.get_status() == StreamPeerTCP.STATUS_CONNECTED:
		var payload := "{}".to_utf8_buffer()
		var head := "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: %d\r\nConnection: close\r\n\r\n" % payload.size()
		tcp.put_data(head.to_utf8_buffer() + payload)
	tcp.disconnect_from_host()


func _check_untrusted_certificate(url: String) -> void:
	var result: Dictionary = await TlsDiagnostics.new().probe_wss(url, _host)
	check(not bool(result.get("ok", true)), "untrusted local certificate is rejected")
	check(str(result.get("stage", "")) == "TLS", "untrusted certificate fails at TLS stage: %s" % result)
	check(TlsDiagnostics.exit_code_for({"ok":false, "wss":result}) == 2,
		"untrusted certificate maps to exit 2")


func _check_trusted_certificate(url: String) -> void:
	var trusted := X509Certificate.new()
	trusted.load(TRUSTED_CA)
	var result: Dictionary = await TlsDiagnostics.new().probe_wss(
		url, _host, TLSOptions.client(trusted))
	check(bool(result.get("ok", false)), "trusted local certificate completes WSS handshake: %s" % result)
	check(str(result.get("stage", "")) == "OK", "trusted WSS handshake stops at OK stage")
	check(TlsDiagnostics.exit_code_for({"ok":true, "wss":result}) == 0,
		"trusted WSS handshake maps to exit 0")


func _check_certificate_capture(url: String) -> void:
	var result: Dictionary = await TlsDiagnostics.new().probe_certificate(url, _host)
	check(bool(result.get("available", false)), "local certificate can be sampled: %s" % result)
	check(str(result.get("subject", "")).contains("CN=t20.local"),
		"sampled certificate carries its subject")
	check(str(result.get("issuer", "")).contains("CN=T20 Test Root CA"),
		"sampled certificate carries its issuer")
	check(str(result.get("sha256", "")) == _sha256_hex(_pem_der(TRUSTED_CERT)),
		"sampled SHA-256 matches the static fixture DER")


## TLS 通得过但 WebSocket 升级返回 400：阶段必须是 HANDSHAKE，而不是 TLS。
func _check_handshake_stage(url: String) -> void:
	var trusted := X509Certificate.new()
	trusted.load(TRUSTED_CA)
	var result: Dictionary = await TlsDiagnostics.new().probe_wss(
		url, _host, TLSOptions.client(trusted))
	check(not bool(result.get("ok", true)), "HTTP-400 peer fails the WSS handshake")
	check(str(result.get("stage", "")) == "HANDSHAKE",
		"certificate-trusted peer failing upgrade reports HANDSHAKE: %s" % result)
	check(TlsDiagnostics.exit_code_for({"ok":false, "wss":result}) == 3,
		"WSS handshake failure maps to exit 3")


## 纯 HTTP 端口可连通；同一地址的 WSS/TLS 预检失败。报告必须把两者分开。
func _check_http_and_wss_separation(plain_url: String) -> void:
	var report: Dictionary = await TlsDiagnostics.new().run(plain_url, _host)
	check(bool(report.get("http", {}).get("ok", false)), "plain HTTP fixture is reachable: %s" % report)
	check(int(report.get("http", {}).get("status", 0)) == 200, "HTTP probe records status 200")
	check(not bool(report.get("wss", {}).get("ok", true)), "WSS probe fails where only plain HTTP listens")
	check(str(report.get("wss", {}).get("stage", "")) == "TLS",
		"plain-HTTP peer fails at the TLS stage: %s" % report.get("wss", {}))
	check(not bool(report.get("ok", true)), "overall report is a failure while HTTP is up")
	check(TlsDiagnostics.exit_code_for(report) == 2, "HTTP-up/TLS-down maps to exit 2")
	check(JSON.parse_string(JSON.stringify(report)) is Dictionary, "report round-trips through JSON")
	check(not JSON.stringify(report).contains("token"), "report never carries tokens")


func _check_untrusted_fixture() -> void:
	var report: Dictionary = TlsDiagnostics.failure_report(
		"https://127.0.0.1:1", "TCP_CONNECT_FAILED", "refused")
	for key in ["ok", "base_url", "http", "wss", "trust_source", "bundle_present",
			"cert_subject", "cert_issuer", "cert_sha256", "detail"]:
		check(report.has(key), "diagnostic report carries " + key)
	check(_untrusted_options != null, "untrusted self-signed fixture is installed")


func _check_cli_integration() -> void:
	var output: Array = []
	var project := ProjectSettings.globalize_path("res://")
	var args := PackedStringArray(["--headless", "--path", project, "--",
		"--diagnose-tls=https://127.0.0.1:65500"])
	var code := OS.execute(OS.get_executable_path(), args, output, true)
	check(code == 3, "CLI maps a WSS TCP failure to exit 3 (got %d)" % code)
	var report := _extract_report(output)
	check(not report.is_empty(), "CLI prints a machine-readable JSON report")
	check(str(report.get("base_url", "")) == "https://127.0.0.1:65500",
		"CLI report carries the requested base URL")
	check(not bool(report.get("ok", true)), "CLI report marks the probe as failed")
	check(not JSON.stringify(report).contains("token"), "CLI report never carries tokens")
	var invalid_output: Array = []
	var invalid_code := OS.execute(OS.get_executable_path(), PackedStringArray([
		"--headless", "--path", project, "--", "--diagnose-tls=not a url"]), invalid_output, true)
	check(invalid_code == 1, "CLI maps an invalid base URL to exit 1 (got %d)" % invalid_code)
	var invalid_report := _extract_report(invalid_output)
	check(not invalid_report.is_empty(), "CLI prints JSON for an invalid base URL")
	check(str(invalid_report.get("http", {}).get("code", "")) == "INVALID_BASE_URL",
		"invalid base URL report names INVALID_BASE_URL")


func _extract_report(lines: Array) -> Dictionary:
	var flat: Array[String] = []
	for entry in lines:
		flat.append_array(str(entry).split("\n"))
	for index in range(flat.size() - 1, -1, -1):
		var line := flat[index].strip_edges()
		if line.begins_with("{") and line.ends_with("}"):
			var parsed: Variant = JSON.parse_string(line)
			if parsed is Dictionary:
				return parsed
	return {}


func _pem_der(path: String) -> PackedByteArray:
	var body := ""
	for line in FileAccess.get_file_as_string(path).split("\n"):
		if not line.begins_with("-----"):
			body += line.strip_edges()
	return Marshalls.base64_to_raw(body)


func _sha256_hex(bytes: PackedByteArray) -> String:
	var context := HashingContext.new()
	context.start(HashingContext.HASH_SHA256)
	context.update(bytes)
	return context.finish().hex_encode()


func _stop_servers() -> void:
	for server in [_wss, _wss_broken, _plain]:
		if is_instance_valid(server):
			server.stop()
	_wss = null
	_wss_broken = null
	_plain = null
