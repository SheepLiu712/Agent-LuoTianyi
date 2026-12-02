extends RefCounted
const Defaults = preload("res://src/network/network_defaults.gd")
## 无登录 TLS / WSS 诊断：只读探测，不登录、不读取凭据、不写档案、不发送鉴权。
##
## 正式连接仍由 WebSocketPeer / HTTPRequest 使用默认严格证书校验；这里的 TLS 预检
## 与证书采样只用于定位失败阶段，不改变任何正式连接的信任配置。

const ServerAddress = preload("res://src/domain/server_address.gd")
const TlsTrust = preload("res://src/network/tls_trust.gd")
const ConnectivityProbe = preload("res://src/network/connectivity_probe.gd")

const DEFAULT_SERVER := Defaults.DEFAULT_SERVER
const HTTP_ROUTE := "/auth/public_key"
const WS_ROUTE := "/chat_ws"
const DNS_TIMEOUT_MS := Defaults.DNS_TIMEOUT_MS
const TCP_TIMEOUT_MS := Defaults.TCP_TIMEOUT_MS
const TLS_TIMEOUT_MS := Defaults.TLS_TIMEOUT_MS
const WS_TIMEOUT_MS := Defaults.WS_TIMEOUT_MS
const CERT_TIMEOUT_MS := Defaults.CERT_TIMEOUT_MS
const MAX_TLS_RECORD := 64 * 1024

const OID_LABELS := {
	"2.5.4.3":"CN", "2.5.4.5":"serialNumber", "2.5.4.6":"C", "2.5.4.7":"L",
	"2.5.4.8":"ST", "2.5.4.10":"O", "2.5.4.11":"OU", "2.5.4.15":"businessCategory",
	"1.2.840.113549.1.9.1":"emailAddress",
}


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
			return {"ok":false, "code":"INVALID_BASE_URL", "base_url":value, "source":"argument",
				"detail":"服务器地址必须是 https://host[:port][/path] 或回环 http://"}
		return {"ok":true, "code":"OK", "base_url":normalized, "source":"argument", "detail":""}
	var saved := ServerAddress.normalize(saved_server)
	if not saved.is_empty():
		return {"ok":true, "code":"OK", "base_url":saved, "source":"saved_profile", "detail":""}
	var fallback := ServerAddress.normalize(DEFAULT_SERVER)
	if fallback.is_empty():
		return {"ok":false, "code":"NO_DEFAULT_SERVER", "base_url":"", "source":"default",
			"detail":"默认服务器地址无效"}
	return {"ok":true, "code":"OK", "base_url":fallback, "source":"default", "detail":""}


## 参数或内部错误使用 1；证书/信任失败使用 2；其余 WSS 失败使用 3。
static func exit_code_for(report: Dictionary) -> int:
	if bool(report.get("ok", false)):
		return 0
	var wss: Dictionary = report.get("wss", {})
	var stage := str(wss.get("stage", ""))
	if stage in ["ARGUMENT", "INTERNAL", "INVALID"]:
		return 1
	if stage == "TLS":
		return 2
	if not bool(wss.get("ok", false)):
		return 3
	return 1


static func failure_report(base_url: String, code: String, detail: String) -> Dictionary:
	var stage := "INVALID" if code == "INVALID_BASE_URL" else "INTERNAL"
	return {
		"ok":false, "base_url":base_url,
		"http":{"ok":false, "status":0, "code":code},
		"wss":{"ok":false, "stage":stage, "code":code},
		"trust_source":"unknown", "bundle_present":false,
		"cert_subject":"", "cert_issuer":"", "cert_sha256":"",
		"detail":detail,
	}


func run(base_url: String, host: Node, reader: Resource = null) -> Dictionary:
	var snapshot: Dictionary = TlsTrust.snapshot(reader)
	var http: Dictionary = await _probe_http(base_url, host)
	var wss: Dictionary = await probe_wss(base_url, host)
	var cert := {"available":false, "subject":"", "issuer":"", "sha256":"", "detail":"skipped"}
	if str(wss.get("stage", "")) in ["TLS", "HANDSHAKE", "OK"]:
		cert = await probe_certificate(base_url, host)
	var detail := "http.stage=%s; http.code=%s; http.status=%d; wss.stage=%s; wss.code=%s; " \
		% [str(http.stage), str(http.code), int(http.status), str(wss.stage), str(wss.code)]
	detail += "trust_source=%s; bundle_present=%s; cert_capture=%s" % [
		str(snapshot.get("trust_source", "unknown")), bool(snapshot.get("bundle_present", false)),
		str(cert.get("detail", ""))]
	if not str(wss.get("detail", "")).is_empty():
		detail += "; wss.detail=" + str(wss.detail)
	return {
		"ok":bool(http.ok) and bool(wss.ok), "base_url":base_url,
		"http":{"ok":bool(http.ok), "status":int(http.status), "code":str(http.code)},
		"wss":{"ok":bool(wss.ok), "stage":str(wss.stage), "code":str(wss.code)},
		"trust_source":str(snapshot.get("trust_source", "unknown")),
		"bundle_present":bool(snapshot.get("bundle_present", false)),
		"cert_subject":str(cert.get("subject", "")),
		"cert_issuer":str(cert.get("issuer", "")),
		"cert_sha256":str(cert.get("sha256", "")),
		"detail":detail,
	}


## 单端点 HTTP 探测，复用正式连接的 HTTPRequest/TLS 栈。
func _probe_http(base_url: String, host: Node) -> Dictionary:
	var probe := ConnectivityProbe.new(null)
	host.add_child(probe)
	var result: Dictionary = await probe.probe_one(base_url + HTTP_ROUTE)
	probe.queue_free()
	return {
		"ok":bool(result.get("ok", false)), "stage":str(result.get("stage", "UNKNOWN")),
		"status":int(result.get("http_status", 0)),
		"code":str(result.get("code", "NETWORK_ERROR")), "detail":str(result.get("detail", "")),
	}


## 先按 DNS -> TCP -> TLS 逐段预检，再用 WebSocketPeer 完成真正的 WSS 握手。
## tls_options 仅供测试注入本地受信链；正式调用保持 null，即默认严格证书校验。
func probe_wss(base_url: String, host: Node, tls_options: TLSOptions = null,
		timeout_ms: int = 0) -> Dictionary:
	var target := _parse_target(base_url)
	if not bool(target.get("ok", false)):
		return _wss_failure("INVALID", "INVALID_URL", str(target.get("detail", "")))
	var resolved: Dictionary = await _resolve(str(target.host), host, timeout_ms)
	if not bool(resolved.get("ok", false)):
		var dns_stage := "TIMEOUT" if bool(resolved.get("timeout", false)) else "DNS"
		return _wss_failure(dns_stage, "DNS_FAILED", str(resolved.get("detail", "")))
	var tcp: Dictionary = await _connect_tcp(str(resolved.address), int(target.port), host, timeout_ms)
	if not bool(tcp.get("ok", false)):
		return _wss_failure(str(tcp.stage), str(tcp.code), str(tcp.detail))
	var options := tls_options if tls_options != null else TLSOptions.client()
	var tls := StreamPeerTLS.new()
	var error := tls.connect_to_stream(tcp.peer, str(target.host), options)
	if error != OK:
		tcp.peer.disconnect_from_host()
		return _wss_failure("TLS", "TLS_HANDSHAKE_FAILED", "connect_to_stream error=%d" % error)
	var tls_result: Dictionary = await _poll_tls(tls, host, timeout_ms)
	tls.disconnect_from_stream()
	tcp.peer.disconnect_from_host()
	if not bool(tls_result.get("ok", false)):
		return _wss_failure(str(tls_result.stage), str(tls_result.code), str(tls_result.detail))
	return await _probe_websocket(str(target.url), host, options, timeout_ms)


## 独立读取服务端叶子证书。该连接不验证信任、不发送任何业务数据，只用于填充诊断字段。
func probe_certificate(base_url: String, host: Node, timeout_ms: int = 0) -> Dictionary:
	var target := _parse_target(base_url)
	if not bool(target.get("ok", false)) or not bool(target.get("secure", false)):
		return _cert_result(false, "", "", "", "skipped")
	var resolved: Dictionary = await _resolve(str(target.host), host, timeout_ms)
	if not bool(resolved.get("ok", false)):
		return _cert_result(false, "", "", "", "dns_failed")
	var tcp: Dictionary = await _connect_tcp(str(resolved.address), int(target.port), host, timeout_ms)
	if not bool(tcp.get("ok", false)):
		return _cert_result(false, "", "", "", "tcp_failed")
	var der: PackedByteArray = await _read_peer_certificate(tcp.peer, str(target.host), host, timeout_ms)
	tcp.peer.disconnect_from_host()
	if der.is_empty():
		return _cert_result(false, "", "", "", "unavailable")
	var parsed := parse_certificate(der)
	return _cert_result(true, str(parsed.subject), str(parsed.issuer), str(parsed.sha256),
		str(parsed.detail))


static func _wss_failure(stage: String, code: String, detail: String) -> Dictionary:
	return {"ok":false, "stage":stage, "code":code, "detail":detail}


static func _cert_result(available: bool, subject: String, issuer: String, sha256: String,
		detail: String) -> Dictionary:
	return {"available":available, "subject":subject, "issuer":issuer, "sha256":sha256,
		"detail":detail}


static func _parse_target(base_url: String) -> Dictionary:
	var base := ServerAddress.normalize(base_url)
	if base.is_empty() or not ServerAddress.allows_insecure(base):
		return {"ok":false, "detail":"服务器地址无效或不是 HTTPS/回环 HTTP"}
	var secure := base.begins_with("https://")
	var authority_path := base.substr(8 if secure else 7)
	var slash := authority_path.find("/")
	var authority := authority_path if slash < 0 else authority_path.left(slash)
	var host := authority
	var port := 443 if secure else 80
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
	var url := ("wss://" + base.substr(8) if secure else "ws://" + base.substr(7)) + WS_ROUTE
	return {"ok":true, "host":host, "port":port, "url":url, "secure":secure, "detail":""}


func _resolve(host: String, node: Node, timeout_ms: int) -> Dictionary:
	var limit := Defaults.effective_timeout_ms(DNS_TIMEOUT_MS) if timeout_ms <= 0 else timeout_ms
	var id := IP.resolve_hostname_queue_item(host, IP.TYPE_ANY)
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
		await node.get_tree().process_frame
	IP.erase_resolve_item(id)
	return {"ok":false, "timeout":true, "detail":"resolve timeout"}


func _connect_tcp(address: String, port: int, node: Node, timeout_ms: int) -> Dictionary:
	var limit := Defaults.effective_timeout_ms(TCP_TIMEOUT_MS) if timeout_ms <= 0 else timeout_ms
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
		await node.get_tree().process_frame
	peer.disconnect_from_host()
	return {"ok":false, "stage":"TIMEOUT", "code":"TIMEOUT", "detail":"tcp timeout"}


func _poll_tls(tls: StreamPeerTLS, node: Node, timeout_ms: int) -> Dictionary:
	var limit := Defaults.effective_timeout_ms(TLS_TIMEOUT_MS) if timeout_ms <= 0 else timeout_ms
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
		await node.get_tree().process_frame
	return {"ok":false, "stage":"TIMEOUT", "code":"TIMEOUT", "detail":"tls timeout"}


func _probe_websocket(url: String, node: Node, options: TLSOptions, timeout_ms: int) -> Dictionary:
	var peer := WebSocketPeer.new()
	var error := peer.connect_to_url(url, options)
	if error != OK:
		return _wss_failure("HANDSHAKE", "WS_CONNECT_FAILED", "connect_to_url error=%d" % error)
	var limit := Defaults.effective_timeout_ms(WS_TIMEOUT_MS) if timeout_ms <= 0 else timeout_ms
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
		await node.get_tree().process_frame
	peer.close()
	return _wss_failure("TIMEOUT", "TIMEOUT", "websocket timeout")


func _read_peer_certificate(peer: StreamPeerTCP, host_name: String, node: Node,
		timeout_ms: int) -> PackedByteArray:
	if peer.put_data(_client_hello(host_name)) != OK:
		return PackedByteArray()
	var limit := Defaults.effective_timeout_ms(CERT_TIMEOUT_MS) if timeout_ms <= 0 else timeout_ms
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
			buffer = consumed.buffer
			handshake = consumed.handshake
			if not consumed.der.is_empty():
				return consumed.der
		await node.get_tree().process_frame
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
		if record_type == 22:
			messages.append_array(payload)
		elif record_type == 21:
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
		if message_type == 11:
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
	var signature_data := _u16(14) + _u16(0x0401) + _u16(0x0403) + _u16(0x0804) \
		+ _u16(0x0501) + _u16(0x0503) + _u16(0x0201) + _u16(0x0203)
	extensions += _u16(0x000D) + _u16(signature_data.size()) + signature_data
	var suites := _u16(16) + _u16(0xC02F) + _u16(0xC030) + _u16(0xC02B) + _u16(0xC02C) \
		+ _u16(0x009C) + _u16(0x009D) + _u16(0x002F) + _u16(0x0035)
	var body := _u16(0x0303) + random + _bytes([0]) + suites + _bytes([1, 0]) \
		+ _u16(extensions.size()) + extensions
	var handshake := _bytes([1]) + _u24(body.size()) + body
	return _bytes([0x16, 0x03, 0x01]) + _u16(handshake.size()) + handshake


## 从 DER 证书中读取 subject/issuer 并计算完整证书的 SHA-256。
static func parse_certificate(der: PackedByteArray) -> Dictionary:
	var result := {"ok":false, "subject":"", "issuer":"", "sha256":"", "detail":""}
	if der.is_empty():
		result.detail = "empty certificate"
		return result
	result.sha256 = _sha256_hex(der)
	var position := [0]
	var root := _der_tlv(der, position)
	if root.is_empty() or int(root.get("tag", 0)) != 0x30:
		result.detail = "certificate is not a DER sequence"
		return result
	var fields := _der_children(der, root)
	if fields.is_empty():
		result.detail = "certificate body missing"
		return result
	var tbs := _der_children(der, fields[0])
	var offset := 1 if not tbs.is_empty() and int(tbs[0].get("tag", 0)) == 0xA0 else 0
	if tbs.size() < offset + 5:
		result.detail = "tbsCertificate truncated"
		return result
	result.issuer = _der_name(der, tbs[offset + 2])
	result.subject = _der_name(der, tbs[offset + 4])
	result.ok = true
	return result


static func _der_tlv(data: PackedByteArray, position: Array) -> Dictionary:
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


static func _der_children(data: PackedByteArray, node: Dictionary) -> Array:
	var result := []
	var cursor := int(node.get("content_start", 0))
	var end := int(node.get("end", 0))
	while cursor < end:
		var position := [cursor]
		var child := _der_tlv(data, position)
		if child.is_empty():
			break
		result.append(child)
		cursor = int(child.end)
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
	var first_arc := mini(first / 40, 2)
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
	if tag == 0x1E:
		return _utf16be(bytes)
	if tag in [0x0C, 0x13, 0x14, 0x16, 0x1A, 0x1B]:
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


static func _bytes(values: Array) -> PackedByteArray:
	var result := PackedByteArray()
	result.resize(values.size())
	for index in values.size():
		result[index] = int(values[index]) & 0xFF
	return result
