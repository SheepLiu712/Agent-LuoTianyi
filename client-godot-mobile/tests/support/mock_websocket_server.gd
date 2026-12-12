extends Node
## Minimal RFC 6455 loopback server for the headless chat socket tests.
##
## It accepts one client at a time, performs the HTTP upgrade, decodes masked
## client frames and sends unmasked text frames. It is test-only and never
## leaves 127.0.0.1.

signal frame_received(type: String, payload: Dictionary, client_msg_id: String)
signal connected

const GUID := "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
const OPCODE_TEXT := 0x1
const OPCODE_CLOSE := 0x8
const OPCODE_PING := 0x9
const OPCODE_PONG := 0xA

var port := 0
var _server := TCPServer.new()
var _client: StreamPeerTCP = null
var _rx := PackedByteArray()
var _handshake_done := false


func start() -> bool:
	var error := _server.listen(0, "127.0.0.1")
	if error != OK:
		return false
	port = _server.get_local_port()
	return port > 0


func stop() -> void:
	if _client != null:
		_client.disconnect_from_host()
		_client = null
	_server.stop()
	_rx.clear()
	_handshake_done = false


func send_json(frame: Dictionary) -> void:
	_send_frame(OPCODE_TEXT, JSON.stringify(frame).to_utf8_buffer())


## Force a transport close so the client exercises its reconnect path.
func drop_client() -> void:
	if _client != null:
		_client.disconnect_from_host()
		_client = null
	_rx.clear()
	_handshake_done = false


func _process(_delta: float) -> void:
	if _client == null:
		if _server.is_connection_available():
			_client = _server.take_connection()
			_rx.clear()
			_handshake_done = false
		return
	_client.poll()
	if _client.get_status() != StreamPeerTCP.STATUS_CONNECTED:
		_client = null
		_rx.clear()
		_handshake_done = false
		return
	var available := _client.get_available_bytes()
	if available > 0:
		var chunk: Array = _client.get_data(available)
		if int(chunk[0]) != OK:
			_client = null
			return
		_rx.append_array(chunk[1] as PackedByteArray)
	if not _handshake_done:
		_try_handshake()
		return
	_parse_frames()


func _try_handshake() -> void:
	var header := _rx.get_string_from_utf8()
	var boundary := header.find("\r\n\r\n")
	if boundary < 0:
		return
	var key := ""
	for line in header.substr(0, boundary).split("\r\n"):
		var lower := line.to_lower()
		if lower.begins_with("sec-websocket-key:"):
			key = line.substr(line.find(":") + 1).strip_edges()
	if key.is_empty():
		_client.disconnect_from_host()
		_client = null
		return
	var context := HashingContext.new()
	context.start(HashingContext.HASH_SHA1)
	context.update((key + GUID).to_utf8_buffer())
	var accept := Marshalls.raw_to_base64(context.finish())
	var response := (
		"HTTP/1.1 101 Switching Protocols\r\n"
		+ "Upgrade: websocket\r\n"
		+ "Connection: Upgrade\r\n"
		+ "Sec-WebSocket-Accept: %s\r\n\r\n" % accept
	)
	_client.put_data(response.to_utf8_buffer())
	_rx = _rx.slice(boundary + 4)
	_handshake_done = true
	connected.emit()


func _parse_frames() -> void:
	while _rx.size() >= 2:
		var first := int(_rx[0])
		var second := int(_rx[1])
		var masked := (second & 0x80) != 0
		var length := second & 0x7F
		var offset := 2
		if length == 126:
			if _rx.size() < 4:
				return
			length = (int(_rx[2]) << 8) | int(_rx[3])
			offset = 4
		elif length == 127:
			if _rx.size() < 10:
				return
			length = 0
			for index in range(2, 10):
				length = (length << 8) | int(_rx[index])
			offset = 10
		var mask := PackedByteArray()
		if masked:
			if _rx.size() < offset + 4:
				return
			mask = _rx.slice(offset, offset + 4)
			offset += 4
		if _rx.size() < offset + length:
			return
		var payload := _rx.slice(offset, offset + length)
		_rx = _rx.slice(offset + length)
		if masked:
			for index in payload.size():
				payload[index] = payload[index] ^ mask[index % 4]
		var opcode := first & 0x0F
		if opcode == OPCODE_CLOSE:
			_send_frame(OPCODE_CLOSE, PackedByteArray())
			_client.disconnect_from_host()
			_client = null
			return
		if opcode == OPCODE_PING:
			_send_frame(OPCODE_PONG, payload)
			continue
		if opcode != OPCODE_TEXT:
			continue
		var parsed: Variant = JSON.parse_string(payload.get_string_from_utf8())
		if not (parsed is Dictionary):
			continue
		frame_received.emit(
			str(parsed.get("type", "")),
			parsed.get("payload", {}) as Dictionary,
			str(parsed.get("client_msg_id", ""))
		)


func _send_frame(opcode: int, payload: PackedByteArray) -> void:
	if _client == null:
		return
	var header := PackedByteArray()
	header.append(0x80 | opcode)
	var size := payload.size()
	if size <= 125:
		header.append(size)
	elif size <= 0xFFFF:
		header.append(126)
		header.append((size >> 8) & 0xFF)
		header.append(size & 0xFF)
	else:
		header.append(127)
		for shift in range(56, -1, -8):
			header.append((size >> shift) & 0xFF)
	header.append_array(payload)
	_client.put_data(header)
