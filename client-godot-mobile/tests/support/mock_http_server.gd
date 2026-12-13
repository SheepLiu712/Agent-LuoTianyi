extends Node
## Minimal loopback HTTP/1.1 server for client integration tests.
##
## One connection is tracked at a time and advanced from `_process`, so the
## client's awaited HTTPRequest and the fixture server share the same frame
## loop without threads or nested coroutines.

var port := 0
var requests: Array[Dictionary] = []
var handler: Callable
var response_delay_ms := 0

var _pending_response := {}
var _pending_due_ms := 0

var _server := TCPServer.new()
var _stream: StreamPeerTCP = null
var _buffer := PackedByteArray()
var _header_end := -1
var _content_length := 0


func start() -> bool:
	var error := _server.listen(0, "127.0.0.1")
	if error != OK:
		return false
	port = _server.get_local_port()
	return port > 0


func stop() -> void:
	if _stream != null:
		_stream.disconnect_from_host()
		_stream = null
	_server.stop()


func _process(_delta: float) -> void:
	if not _pending_response.is_empty():
		if Time.get_ticks_msec() < _pending_due_ms:
			return
		var pending := _pending_response
		_pending_response = {}
		_write_response(pending)
		return
	if _stream == null:
		if not _server.is_connection_available():
			return
		_stream = _server.take_connection()
		_buffer = PackedByteArray()
		_header_end = -1
		_content_length = 0
	_stream.poll()
	var available := _stream.get_available_bytes()
	if available > 0:
		_buffer.append_array(_stream.get_data(available)[1])
	if _header_end < 0:
		_header_end = _buffer.get_string_from_utf8().find("\r\n\r\n")
		if _header_end < 0:
			return
		var header_text := _buffer.slice(0, _header_end).get_string_from_utf8()
		for line in header_text.split("\r\n"):
			var separator := line.find(":")
			if separator > 0 and line.left(separator).strip_edges().to_lower() == "content-length":
				_content_length = int(line.substr(separator + 1).strip_edges())
	var body_start := _header_end + 4
	if _buffer.size() - body_start < _content_length:
		if _stream.get_status() != StreamPeerTCP.STATUS_CONNECTED:
			_respond()
		return
	_respond()


func _respond() -> void:
	var header_text := _buffer.slice(0, _header_end).get_string_from_utf8()
	var lines := header_text.split("\r\n")
	var request_line := lines[0].split(" ")
	if request_line.size() < 2:
		_close()
		return
	var method := request_line[0]
	var path := request_line[1]
	var headers := {}
	for index in range(1, lines.size()):
		var line := lines[index]
		var separator := line.find(":")
		if separator > 0:
			headers[line.left(separator).strip_edges().to_lower()] = line.substr(
				separator + 1
			).strip_edges()
	var body := _buffer.slice(_header_end + 4, _header_end + 4 + _content_length)
	requests.append({
		"method": method,
		"path": path,
		"headers": headers,
		"body": body.get_string_from_utf8(),
	})
	var response: Dictionary = handler.call(requests.back()) if handler.is_valid() else {}
	if response_delay_ms > 0:
		_pending_response = response
		_pending_due_ms = Time.get_ticks_msec() + response_delay_ms
		return
	_write_response(response)


func _write_response(response: Dictionary) -> void:
	if _stream == null:
		return
	var status := int(response.get("status", 200))
	var payload := str(response.get("body", "{}"))
	var status_text := "OK" if status >= 200 and status < 300 else "Error"
	var head := (
		"HTTP/1.1 %d %s\r\n"
		+ "Content-Type: application/json\r\n"
		+ "Content-Length: %d\r\n"
		+ "Connection: close\r\n\r\n"
	) % [status, status_text, payload.to_utf8_buffer().size()]
	_stream.put_data(head.to_utf8_buffer())
	_stream.put_data(payload.to_utf8_buffer())
	_stream.disconnect_from_host()
	_stream = null


func _close() -> void:
	if _stream != null:
		_stream.disconnect_from_host()
		_stream = null
