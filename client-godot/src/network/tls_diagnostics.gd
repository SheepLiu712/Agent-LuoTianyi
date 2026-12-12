extends RefCounted
## 无登录 TLS / WSS 诊断：只读探测，不登录、不读取凭据、不写档案、不发送鉴权。
## 正式连接仍由 WebSocketPeer / HTTPRequest 使用默认严格证书校验；这里的 TLS 预检
## 与证书采样只用于定位失败阶段，不改变任何正式连接的信任配置。

const Defaults = preload("res://src/network/network_defaults.gd")
const CaBundleReader = preload("res://src/network/ca_bundle_reader.gd")
const ServerAddress = preload("res://src/domain/server_address.gd")
const TlsTrust = preload("res://src/network/tls_trust.gd")
const ConnectivityProbe = preload("res://src/network/connectivity_probe.gd")

enum ExitCode { OK = 0, USAGE = 1, TLS_TRUST = 2, NETWORK = 3 }

const HTTP_ROUTE := "/auth/public_key"
const WS_ROUTE := "/chat_ws"
const DNS_TIMEOUT_MS := Defaults.DNS_TIMEOUT_MS
const TCP_TIMEOUT_MS := Defaults.TCP_TIMEOUT_MS
const TLS_TIMEOUT_MS := Defaults.TLS_TIMEOUT_MS
const WS_TIMEOUT_MS := Defaults.WS_TIMEOUT_MS
const CERT_TIMEOUT_MS := Defaults.CERT_TIMEOUT_MS
const MAX_TLS_RECORD := 64 * 1024
const TLS_RECORD_HANDSHAKE := 22
const TLS_RECORD_ALERT := 21
const TLS_HANDSHAKE_CERTIFICATE := 11
const DER_SEQUENCE := 0x30
const DER_CONTEXT_0 := 0xA0
const DER_BMP_STRING := 0x1E
const DER_STRING_TAGS: Array[int] = [0x0C, 0x13, 0x14, 0x16, 0x1A, 0x1B]
const CODE_INVALID_BASE_URL := "INVALID_BASE_URL"

const OID_LABELS := {
	"2.5.4.3": "CN",
	"2.5.4.5": "serialNumber",
	"2.5.4.6": "C",
	"2.5.4.7": "L",
	"2.5.4.8": "ST",
	"2.5.4.10": "O",
	"2.5.4.11": "OU",
	"2.5.4.15": "businessCategory",
	"1.2.840.113549.1.9.1": "emailAddress",
}

var _tls_options: TLSOptions


## 解析 `--diagnose-tls`、`--diagnose-tls=URL` 与 `--diagnose-tls URL` 三种写法。
static func parse_arguments(args: PackedStringArray) -> Dictionary:
	for index in args.size():
		var value := str(args[index])
		if value == "--diagnose-tls":
			var base_url := ""
			if index + 1 < args.size() and not str(args[index + 1]).begins_with("--"):
				base_url = str(args[index + 1]).strip_edges()
			return {"requested":true, "base_url":base_url}
		if value.begins_with("--diagnose-tls="):
			var attached := value.substr("--diagnose-tls=".length()).strip_edges()
			return {"requested":true, "base_url":attached}
	return {"requested":false, "base_url":""}


## 显式参数优先；否则使用已保存服务器；再否则回到默认服务器。
static func resolve_base_url(explicit: String = "", saved_server: String = "") -> Dictionary:
	var value := explicit.strip_edges()
	if not value.is_empty():
		var normalized := ServerAddress.normalize(value)
		if normalized.is_empty():
			return {"ok":false, "code":CODE_INVALID_BASE_URL, "base_url":value, "source":"argument",
				"detail":"服务器地址必须是 https://host[:port][/path] 或回环 http://"}
		return {"ok":true, "code":"OK", "base_url":normalized, "source":"argument", "detail":""}
	var saved := ServerAddress.normalize(saved_server)
	if not saved.is_empty():
		return {"ok":true, "code":"OK", "base_url":saved, "source":"saved_profile", "detail":""}
	var fallback := ServerAddress.normalize(Defaults.get_default_server())
	if fallback.is_empty():
		return {"ok":false, "code":"NO_DEFAULT_SERVER", "base_url":"", "source":"default",
			"detail":"默认服务器地址无效"}
	return {"ok":true, "code":"OK", "base_url":fallback, "source":"default", "detail":""}


## 参数或内部错误使用 1；证书/信任失败使用 2；其余 WSS 失败使用 3。
static func compute_exit_code(report: Dictionary) -> int:
	if bool(report.get("ok", false)):
		return ExitCode.OK
	var wss: Dictionary = report.get("wss", {})
	var stage := str(wss.get("stage", ""))
	if stage in ["ARGUMENT", "INTERNAL", "INVALID"]:
		return ExitCode.USAGE
	if stage == "TLS":
		return ExitCode.TLS_TRUST
	if not bool(wss.get("ok", false)):
		return ExitCode.NETWORK
	return ExitCode.USAGE


static func create_failure_report(
	base_url: String, code: String, detail: String
) -> Dictionary:
	var stage := "INVALID" if code == CODE_INVALID_BASE_URL else "INTERNAL"
	return {
		"ok": false,
		"base_url": base_url,
		"http": {"ok": false, "status": 0, "code": code},
		"wss": {"ok": false, "stage": stage, "code": code},
		"trust_source": "unknown",
		"bundle_present": false,
		"cert_subject": "",
		"cert_issuer": "",
		"cert_sha256": "",
		"detail": detail,
	}


func run_async(
	base_url: String, parent: Node, reader: CaBundleReader = null
) -> Dictionary:
	var snapshot: Dictionary = TlsTrust.create_snapshot(reader)
	var http: Dictionary = await _probe_http_async(base_url, parent)
	var wss: Dictionary = await probe_wss_async(base_url, parent)
	var cert := {
		"available": false,
		"subject": "",
		"issuer": "",
		"sha256": "",
		"detail": "skipped",
	}
	if str(wss.get("stage", "")) in ["TLS", "HANDSHAKE", "OK"]:
		cert = await probe_certificate_async(base_url, parent)
	var detail := (
		"http.stage=%s; http.code=%s; http.status=%d; "
		+ "wss.stage=%s; wss.code=%s; "
	) % [
		str(http.get("stage", "")),
		str(http.get("code", "")),
		int(http.get("status", 0)),
		str(wss.get("stage", "")),
		str(wss.get("code", "")),
	]
	detail += "trust_source=%s; bundle_present=%s; cert_capture=%s" % [
		str(snapshot.get("trust_source", "unknown")),
		bool(snapshot.get("bundle_present", false)),
		str(cert.get("detail", "")),
	]
	if not str(wss.get("detail", "")).is_empty():
		detail += "; wss.detail=" + str(wss.get("detail", ""))
	return {
		"ok": bool(http.get("ok", false)) and bool(wss.get("ok", false)),
		"base_url": base_url,
		"http": {
			"ok": bool(http.get("ok", false)),
			"status": int(http.get("status", 0)),
			"code": str(http.get("code", "")),
		},
		"wss": {
			"ok": bool(wss.get("ok", false)),
			"stage": str(wss.get("stage", "")),
			"code": str(wss.get("code", "")),
		},
		"trust_source": str(snapshot.get("trust_source", "unknown")),
		"bundle_present": bool(snapshot.get("bundle_present", false)),
		"cert_subject": str(cert.get("subject", "")),
		"cert_issuer": str(cert.get("issuer", "")),
		"cert_sha256": str(cert.get("sha256", "")),
		"detail": detail,
	}


## 单端点 HTTP 探测，复用正式连接的 HTTPRequest/TLS 栈。
func _probe_http_async(base_url: String, parent: Node) -> Dictionary:
	var probe := ConnectivityProbe.new(null)
	parent.add_child(probe)
	var result: Dictionary = await probe.probe_one_async(
		base_url + HTTP_ROUTE
	)
	var is_parent_valid := is_instance_valid(parent) and parent.is_inside_tree()
	if is_instance_valid(probe):
		probe.queue_free()
	if not is_parent_valid:
		return {
			"ok": false,
			"stage": "CANCELLED",
			"status": 0,
			"code": "CANCELLED",
			"detail": "parent left the tree",
		}
	return {
		"ok":bool(result.get("ok", false)), "stage":str(result.get("stage", "UNKNOWN")),
		"status":int(result.get("http_status", 0)),
		"code":str(result.get("code", "NETWORK_ERROR")), "detail":str(result.get("detail", "")),
	}


## 先按 DNS -> TCP -> TLS 逐段预检，再用 WebSocketPeer 完成真正的 WSS 握手。
## `_tls_options` 仅供本地受信链注入；正式调用保持 null，即默认严格证书校验。
func probe_wss_async(
	base_url: String, parent: Node, timeout_ms: int = -1
) -> Dictionary:
	var target := _parse_target(base_url)
	if not bool(target.get("ok", false)):
		return _wss_failure("INVALID", "INVALID_URL", str(target.get("detail", "")))
	var resolved: Dictionary = await _resolve_async(
		str(target.get("host", "")), parent, timeout_ms
	)
	if not is_instance_valid(parent) or not parent.is_inside_tree():
		return _wss_failure("CANCELLED", "CANCELLED", "parent left the tree")
	if not bool(resolved.get("ok", false)):
		var dns_stage := "TIMEOUT" if bool(resolved.get("timeout", false)) else "DNS"
		return _wss_failure(dns_stage, "DNS_FAILED", str(resolved.get("detail", "")))
	var tcp: Dictionary = await _connect_tcp_async(
		str(resolved.get("address", "")),
		int(target.get("port", 443)),
		parent,
		timeout_ms,
	)
	if not is_instance_valid(parent) or not parent.is_inside_tree():
		return _wss_failure("CANCELLED", "CANCELLED", "parent left the tree")
	if not bool(tcp.get("ok", false)):
		return _wss_failure(
			str(tcp.get("stage", "")),
			str(tcp.get("code", "")),
			str(tcp.get("detail", "")),
		)
	var options := _tls_options if _tls_options != null else TLSOptions.client()
	var tls := StreamPeerTLS.new()
	var peer: StreamPeerTCP = tcp.get("peer")
	var error := tls.connect_to_stream(
		peer, str(target.get("host", "")), options
	)
	if error != OK:
		peer.disconnect_from_host()
		return _wss_failure("TLS", "TLS_HANDSHAKE_FAILED", "connect_to_stream error=%d" % error)
	var tls_result: Dictionary = await _poll_tls_async(
		tls, parent, timeout_ms
	)
	if not is_instance_valid(parent) or not parent.is_inside_tree():
		tls.disconnect_from_stream()
		peer.disconnect_from_host()
		return _wss_failure("CANCELLED", "CANCELLED", "parent left the tree")
	tls.disconnect_from_stream()
	peer.disconnect_from_host()
	if not bool(tls_result.get("ok", false)):
		return _wss_failure(
			str(tls_result.get("stage", "")),
			str(tls_result.get("code", "")),
			str(tls_result.get("detail", "")),
		)
	return await _probe_websocket_async(
		str(target.get("url", "")), parent, options, timeout_ms
	)


## 独立读取服务端叶子证书。该连接不验证信任、不发送任何业务数据，只用于填充诊断字段。
func probe_certificate_async(
	base_url: String, parent: Node, timeout_ms: int = -1
) -> Dictionary:
	var target := _parse_target(base_url)
	if not bool(target.get("ok", false)) or not bool(target.get("secure", false)):
		return _cert_result(false, "", "", "", "skipped")
	var resolved: Dictionary = await _resolve_async(
		str(target.get("host", "")), parent, timeout_ms
	)
	if not is_instance_valid(parent) or not parent.is_inside_tree():
		return _cert_result(false, "", "", "", "cancelled")
	if not bool(resolved.get("ok", false)):
		return _cert_result(false, "", "", "", "dns_failed")
	var tcp: Dictionary = await _connect_tcp_async(
		str(resolved.get("address", "")),
		int(target.get("port", 443)),
		parent,
		timeout_ms,
	)
	if not is_instance_valid(parent) or not parent.is_inside_tree():
		return _cert_result(false, "", "", "", "cancelled")
	if not bool(tcp.get("ok", false)):
		return _cert_result(false, "", "", "", "tcp_failed")
	var peer: StreamPeerTCP = tcp.get("peer")
	var der: PackedByteArray = await _read_peer_certificate_async(
		peer, str(target.get("host", "")), parent, timeout_ms
	)
	peer.disconnect_from_host()
	if der.is_empty():
		return _cert_result(false, "", "", "", "unavailable")
	var parsed := parse_certificate(der)
	return _cert_result(
		true,
		str(parsed.get("subject", "")),
		str(parsed.get("issuer", "")),
		str(parsed.get("sha256", "")),
		str(parsed.get("detail", "")),
	)


static func _wss_failure(stage: String, code: String, detail: String) -> Dictionary:
	return {"ok":false, "stage":stage, "code":code, "detail":detail}


static func _cert_result(
	is_available: bool,
	subject: String,
	issuer: String,
	sha256: String,
	detail: String
) -> Dictionary:
	return {
		"available": is_available,
		"subject": subject,
		"issuer": issuer,
		"sha256": sha256,
		"detail": detail,
	}


static func _parse_target(base_url: String) -> Dictionary:
	var base := ServerAddress.normalize(base_url)
	if base.is_empty() or not ServerAddress.allows_insecure(base):
		return {"ok":false, "detail":"服务器地址无效或不是 HTTPS/回环 HTTP"}
	var is_secure := base.begins_with("https://")
	var authority_path := base.substr(8 if is_secure else 7)
	var slash := authority_path.find("/")
	var authority := authority_path if slash < 0 else authority_path.left(slash)
	var host := authority
	var port := (
		ServerAddress.DEFAULT_HTTPS_PORT
		if is_secure
		else ServerAddress.DEFAULT_HTTP_PORT
	)
	if authority.begins_with("["):
		var close := authority.find("]")
		if close < 0:
			return {"ok":false, "detail":"IPv6 地址缺少右括号"}
		host = authority.substr(1, close - 1)
		var tail := authority.substr(close + 1)
		if tail.begins_with(":") and tail.substr(1).is_valid_int():
			port = int(tail.substr(1))
	else:
		var colon := authority.rfind(":")
		if colon >= 0:
			host = authority.left(colon)
			if authority.substr(colon + 1).is_valid_int():
				port = int(authority.substr(colon + 1))
	var url := (
		"wss://" + base.substr(8) if is_secure else "ws://" + base.substr(7)
	) + WS_ROUTE
	return {
		"ok": true,
		"host": host,
		"port": port,
		"url": url,
		"secure": is_secure,
		"detail": "",
	}


func _resolve_async(
	host_name: String, parent: Node, timeout_ms: int
) -> Dictionary:
	var limit := (
		Defaults.effective_timeout_ms(DNS_TIMEOUT_MS)
		if timeout_ms < 0
		else timeout_ms
	)
	var id := IP.resolve_hostname_queue_item(host_name, IP.TYPE_ANY)
	if id == IP.RESOLVER_INVALID_ID:
		return {"ok":false, "timeout":false, "detail":"resolver rejected"}
	var deadline := Time.get_ticks_msec() + limit
	while Time.get_ticks_msec() < deadline:
		var status := IP.get_resolve_item_status(id)
		if status == IP.RESOLVER_STATUS_DONE:
			var address := IP.get_resolve_item_address(id)
			IP.erase_resolve_item(id)
			return {"ok":true, "address":address, "timeout":false, "detail":""}
		if status == IP.RESOLVER_STATUS_ERROR:
			IP.erase_resolve_item(id)
			return {"ok":false, "timeout":false, "detail":"resolve error"}
		if not is_instance_valid(parent) or not parent.is_inside_tree():
			IP.erase_resolve_item(id)
			return {"ok": false, "timeout": false, "detail": "parent left the tree"}
		await parent.get_tree().process_frame
		if not is_instance_valid(parent) or not parent.is_inside_tree():
			IP.erase_resolve_item(id)
			return {"ok": false, "timeout": false, "detail": "parent left the tree"}
	IP.erase_resolve_item(id)
	return {"ok":false, "timeout":true, "detail":"resolve timeout"}


func _connect_tcp_async(
	address: String, port: int, parent: Node, timeout_ms: int
) -> Dictionary:
	var limit := (
		Defaults.effective_timeout_ms(TCP_TIMEOUT_MS)
		if timeout_ms < 0
		else timeout_ms
	)
	var peer := StreamPeerTCP.new()
	var error := peer.connect_to_host(address, port)
	if error != OK:
		return {"ok":false, "stage":"TCP", "code":"TCP_CONNECT_FAILED",
			"detail":"connect_to_host error=%d" % error}
	var deadline := Time.get_ticks_msec() + limit
	while Time.get_ticks_msec() < deadline:
		peer.poll()
		var status := peer.get_status()
		if status == StreamPeerTCP.STATUS_CONNECTED:
			peer.set_no_delay(true)
			return {"ok":true, "peer":peer, "detail":""}
		if status == StreamPeerTCP.STATUS_ERROR:
			return {"ok":false, "stage":"TCP", "code":"TCP_CONNECT_FAILED",
				"detail":"tcp status error"}
		if not is_instance_valid(parent) or not parent.is_inside_tree():
			peer.disconnect_from_host()
			return {
				"ok": false,
				"stage": "CANCELLED",
				"code": "CANCELLED",
				"detail": "parent left the tree",
			}
		await parent.get_tree().process_frame
		if not is_instance_valid(parent) or not parent.is_inside_tree():
			peer.disconnect_from_host()
			return {
				"ok": false,
				"stage": "CANCELLED",
				"code": "CANCELLED",
				"detail": "parent left the tree",
			}
	peer.disconnect_from_host()
	return {"ok":false, "stage":"TIMEOUT", "code":"TIMEOUT", "detail":"tcp timeout"}


func _poll_tls_async(
	tls: StreamPeerTLS, parent: Node, timeout_ms: int
) -> Dictionary:
	var limit := (
		Defaults.effective_timeout_ms(TLS_TIMEOUT_MS)
		if timeout_ms < 0
		else timeout_ms
	)
	var deadline := Time.get_ticks_msec() + limit
	while Time.get_ticks_msec() < deadline:
		tls.poll()
		var status := tls.get_status()
		if status == StreamPeerTLS.STATUS_CONNECTED:
			return {"ok":true, "stage":"OK", "code":"OK", "detail":""}
		if status == StreamPeerTLS.STATUS_ERROR_HOSTNAME_MISMATCH:
			return {"ok":false, "stage":"TLS", "code":"TLS_HOSTNAME_MISMATCH",
				"detail":"tls status hostname mismatch"}
		if status == StreamPeerTLS.STATUS_ERROR:
			return {"ok":false, "stage":"TLS", "code":"TLS_HANDSHAKE_FAILED",
				"detail":"tls status error"}
		if not is_instance_valid(parent) or not parent.is_inside_tree():
			return {
				"ok": false,
				"stage": "CANCELLED",
				"code": "CANCELLED",
				"detail": "parent left the tree",
			}
		await parent.get_tree().process_frame
		if not is_instance_valid(parent) or not parent.is_inside_tree():
			return {
				"ok": false,
				"stage": "CANCELLED",
				"code": "CANCELLED",
				"detail": "parent left the tree",
			}
	return {"ok":false, "stage":"TIMEOUT", "code":"TIMEOUT", "detail":"tls timeout"}


func _probe_websocket_async(
	url: String, parent: Node, options: TLSOptions, timeout_ms: int
) -> Dictionary:
	var peer := WebSocketPeer.new()
	var error := peer.connect_to_url(url, options)
	if error != OK:
		return _wss_failure("HANDSHAKE", "WS_CONNECT_FAILED", "connect_to_url error=%d" % error)
	var limit := (
		Defaults.effective_timeout_ms(WS_TIMEOUT_MS)
		if timeout_ms < 0
		else timeout_ms
	)
	var deadline := Time.get_ticks_msec() + limit
	while Time.get_ticks_msec() < deadline:
		peer.poll()
		var state := peer.get_ready_state()
		if state == WebSocketPeer.STATE_OPEN:
			peer.close()
			return {"ok":true, "stage":"OK", "code":"OK", "detail":""}
		if state == WebSocketPeer.STATE_CLOSED:
			return _wss_failure("HANDSHAKE", "WS_HANDSHAKE_FAILED",
				"close_code=%d; reason=%s" % [peer.get_close_code(), peer.get_close_reason()])
		if not is_instance_valid(parent) or not parent.is_inside_tree():
			peer.close()
			return _wss_failure("CANCELLED", "CANCELLED", "parent left the tree")
		await parent.get_tree().process_frame
		if not is_instance_valid(parent) or not parent.is_inside_tree():
			peer.close()
			return _wss_failure("CANCELLED", "CANCELLED", "parent left the tree")
	peer.close()
	return _wss_failure("TIMEOUT", "TIMEOUT", "websocket timeout")


func _read_peer_certificate_async(
	peer: StreamPeerTCP,
	host_name: String,
	parent: Node,
	timeout_ms: int
) -> PackedByteArray:
	if peer.put_data(_client_hello(host_name)) != OK:
		return PackedByteArray()
	var limit := (
		Defaults.effective_timeout_ms(CERT_TIMEOUT_MS)
		if timeout_ms < 0
		else timeout_ms
	)
	var deadline := Time.get_ticks_msec() + limit
	var buffer := PackedByteArray()
	var handshake := PackedByteArray()
	while Time.get_ticks_msec() < deadline:
		peer.poll()
		if peer.get_status() != StreamPeerTCP.STATUS_CONNECTED:
			return PackedByteArray()
		var available := peer.get_available_bytes()
		if available > 0:
			var chunk := peer.get_partial_data(available)
			if int(chunk[0]) == OK:
				buffer.append_array(chunk[1])
			var consumed := _consume_records(buffer, handshake)
			buffer = consumed.get("buffer", PackedByteArray())
			handshake = consumed.get("handshake", PackedByteArray())
			var der: PackedByteArray = consumed.get("der", PackedByteArray())
			if not der.is_empty():
				return der
		if not is_instance_valid(parent) or not parent.is_inside_tree():
			return PackedByteArray()
		await parent.get_tree().process_frame
		if not is_instance_valid(parent) or not parent.is_inside_tree():
			return PackedByteArray()
	return PackedByteArray()


static func _consume_records(buffer: PackedByteArray, handshake: PackedByteArray) -> Dictionary:
	var pending := buffer
	var messages := handshake
	while pending.size() >= 5:
		var length := (int(pending[3]) << 8) | int(pending[4])
		if length <= 0 or length > MAX_TLS_RECORD:
			break
		if pending.size() < 5 + length:
			break
		var record_type := int(pending[0])
		var payload := pending.slice(5, 5 + length)
		pending = pending.slice(5 + length)
		if record_type == TLS_RECORD_HANDSHAKE:
			messages.append_array(payload)
		elif record_type == TLS_RECORD_ALERT:
			return {"der":PackedByteArray(), "buffer":pending, "handshake":messages}
	return _consume_handshake(messages, pending)


static func _consume_handshake(handshake: PackedByteArray, buffer: PackedByteArray) -> Dictionary:
	var pending := handshake
	while pending.size() >= 4:
		var length := (int(pending[1]) << 16) | (int(pending[2]) << 8) | int(pending[3])
		if pending.size() < 4 + length:
			break
		var message_type := int(pending[0])
		var body := pending.slice(4, 4 + length)
		pending = pending.slice(4 + length)
		if message_type == TLS_HANDSHAKE_CERTIFICATE:
			return {"der":_first_certificate(body), "buffer":buffer, "handshake":pending}
	return {"der":PackedByteArray(), "buffer":buffer, "handshake":pending}


static func _first_certificate(body: PackedByteArray) -> PackedByteArray:
	if body.size() < 6:
		return PackedByteArray()
	var list_length := _read_u24(body, 0)
	if list_length <= 0 or body.size() < 3 + list_length:
		return PackedByteArray()
	var cert_length := _read_u24(body, 3)
	if cert_length <= 0 or body.size() < 6 + cert_length:
		return PackedByteArray()
	return body.slice(6, 6 + cert_length)


## TLS 1.2 ClientHello：不提供 supported_versions，服务端只能选择 TLS 1.2，
## Certificate 消息因此保持明文，可只读取叶子证书而不参与信任判定。
static func _client_hello(host_name: String) -> PackedByteArray:
	var random := Crypto.new().generate_random_bytes(32)
	var name := host_name.to_utf8_buffer()
	var sni_entry := _bytes([0]) + _u16(name.size()) + name
	var sni_data := _u16(sni_entry.size()) + sni_entry
	var extensions := _u16(0x0000) + _u16(sni_data.size()) + sni_data
	var groups_data := _u16(6) + _u16(0x001D) + _u16(0x0017) + _u16(0x0018)
	extensions += _u16(0x000A) + _u16(groups_data.size()) + groups_data
	extensions += _u16(0x000B) + _u16(2) + _bytes([1, 0])
	var signature_data := (
		_u16(14)
		+ _u16(0x0401) + _u16(0x0403) + _u16(0x0804)
		+ _u16(0x0501) + _u16(0x0503) + _u16(0x0201) + _u16(0x0203)
	)
	extensions += _u16(0x000D) + _u16(signature_data.size()) + signature_data
	var suites := (
		_u16(16)
		+ _u16(0xC02F) + _u16(0xC030) + _u16(0xC02B) + _u16(0xC02C)
		+ _u16(0x009C) + _u16(0x009D) + _u16(0x002F) + _u16(0x0035)
	)
	var body := (
		_u16(0x0303) + random + _bytes([0]) + suites + _bytes([1, 0])
		+ _u16(extensions.size()) + extensions
	)
	var handshake := _bytes([1]) + _u24(body.size()) + body
	return _bytes([0x16, 0x03, 0x01]) + _u16(handshake.size()) + handshake


## 从 DER 证书中读取 subject/issuer 并计算完整证书的 SHA-256。
static func parse_certificate(der: PackedByteArray) -> Dictionary:
	var result := {
		"ok": false,
		"subject": "",
		"issuer": "",
		"sha256": "",
		"detail": "",
	}
	if der.is_empty():
		result["detail"] = "empty certificate"
		return result
	result["sha256"] = _sha256_hex(der)
	var position: Array[int] = [0]
	var root := _der_tlv(der, position)
	if root.is_empty() or int(root.get("tag", 0)) != DER_SEQUENCE:
		result["detail"] = "certificate is not a DER sequence"
		return result
	var fields := _der_children(der, root)
	if fields.is_empty():
		result["detail"] = "certificate body missing"
		return result
	var tbs := _der_children(der, fields[0])
	var offset := (
		1
		if not tbs.is_empty() and int(tbs[0].get("tag", 0)) == DER_CONTEXT_0
		else 0
	)
	if tbs.size() < offset + 5:
		result["detail"] = "tbsCertificate truncated"
		return result
	result["issuer"] = _der_name(der, tbs[offset + 2])
	result["subject"] = _der_name(der, tbs[offset + 4])
	result["ok"] = true
	return result


static func _der_tlv(
	data: PackedByteArray, position: Array[int]
) -> Dictionary:
	var start := int(position[0])
	if start + 2 > data.size():
		return {}
	var tag := int(data[start])
	var length := int(data[start + 1])
	var cursor := start + 2
	if length & 0x80:
		var count := length & 0x7F
		if count == 0 or count > 4 or cursor + count > data.size():
			return {}
		length = 0
		for index in count:
			length = (length << 8) | int(data[cursor + index])
		cursor += count
	if length < 0 or cursor + length > data.size():
		return {}
	position[0] = cursor + length
	return {"tag":tag, "content_start":cursor, "length":length, "end":cursor + length}


static func _der_children(
	data: PackedByteArray, node: Dictionary
) -> Array[Dictionary]:
	var result: Array[Dictionary] = []
	var cursor := int(node.get("content_start", 0))
	var end := int(node.get("end", 0))
	while cursor < end:
		var position: Array[int] = [cursor]
		var child := _der_tlv(data, position)
		if child.is_empty():
			break
		result.append(child)
		cursor = int(child.get("end", 0))
	return result


static func _der_name(data: PackedByteArray, node: Dictionary) -> String:
	var parts := PackedStringArray()
	for rdn in _der_children(data, node):
		for attribute in _der_children(data, rdn):
			var pair := _der_children(data, attribute)
			if pair.size() < 2:
				continue
			var oid := _der_oid(data, pair[0])
			var value := _der_string(data, pair[1])
			if value.is_empty():
				continue
			parts.append("%s=%s" % [OID_LABELS.get(oid, oid), value])
	return ", ".join(parts)


static func _der_oid(data: PackedByteArray, node: Dictionary) -> String:
	var start := int(node.get("content_start", 0))
	var end := int(node.get("end", 0))
	if start >= end:
		return ""
	var first := int(data[start])
	var first_arc := mini(floori(float(first) / 40.0), 2)
	var arcs := PackedStringArray([str(first_arc), str(first - first_arc * 40)])
	var value := 0
	for index in range(start + 1, end):
		value = (value << 7) | (int(data[index]) & 0x7F)
		if int(data[index]) & 0x80:
			continue
		arcs.append(str(value))
		value = 0
	return ".".join(arcs)


static func _der_string(data: PackedByteArray, node: Dictionary) -> String:
	var tag := int(node.get("tag", 0))
	var bytes := data.slice(int(node.get("content_start", 0)), int(node.get("end", 0)))
	if tag == DER_BMP_STRING:
		return _utf16be(bytes)
	if tag in DER_STRING_TAGS:
		return bytes.get_string_from_utf8().strip_edges()
	return bytes.hex_encode()


static func _utf16be(bytes: PackedByteArray) -> String:
	var text := ""
	var index := 0
	while index + 1 < bytes.size():
		var code := (int(bytes[index]) << 8) | int(bytes[index + 1])
		text += String.chr(code)
		index += 2
	return text


static func _sha256_hex(bytes: PackedByteArray) -> String:
	var context := HashingContext.new()
	context.start(HashingContext.HASH_SHA256)
	context.update(bytes)
	return context.finish().hex_encode()


static func _read_u24(data: PackedByteArray, offset: int) -> int:
	if offset + 3 > data.size():
		return -1
	return (int(data[offset]) << 16) | (int(data[offset + 1]) << 8) | int(data[offset + 2])


static func _u16(value: int) -> PackedByteArray:
	return _bytes([(value >> 8) & 0xFF, value & 0xFF])


static func _u24(value: int) -> PackedByteArray:
	return _bytes([(value >> 16) & 0xFF, (value >> 8) & 0xFF, value & 0xFF])


static func _bytes(values: Array[int]) -> PackedByteArray:
	var result := PackedByteArray()
	result.resize(values.size())
	for index in values.size():
		result[index] = int(values[index]) & 0xFF
	return result
