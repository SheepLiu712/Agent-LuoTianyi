extends Node
## OpenAI-compatible SSE request. Runs on HTTPClient so deltas reach the caller
## before the response completes; cancellation closes only this request.

signal delta(text: String)
signal completed

var _http: HTTPClient
var _buffer := PackedByteArray()
var _content := ""
var _usage: Dictionary = {}
var _result: Dictionary = {}
var _active := false
var _request_sent := false
var _deadline := 0
var _path := ""


func run(url: String, body: String, headers: PackedStringArray, timeout_seconds: float = 120.0) -> Dictionary:
	stop()
	var parsed := _parse_url(url)
	if parsed.is_empty():
		return {"ok":false, "code":"INVALID_URL"}
	_path = parsed.path
	_http = HTTPClient.new()
	var error := _http.connect_to_host(parsed.host, parsed.port,
		TLSOptions.client() if parsed.tls else null)
	if error != OK:
		return {"ok":false, "code":"CONNECT_FAILED", "detail":error_string(error)}
	_active = true
	_request_sent = false
	_buffer.clear()
	_content = ""
	_usage = {}
	_result = {}
	_deadline = Time.get_ticks_msec() + int(timeout_seconds * 1000.0)
	_headers = headers
	_body = body
	set_process(true)
	await completed
	return _result


var _headers := PackedStringArray()
var _body := ""


func cancel() -> void:
	if not _active:
		return
	_finish(false, "CANCELLED")


func stop() -> void:
	cancel()


func _process(_delta: float) -> void:
	if not _active:
		return
	if Time.get_ticks_msec() >= _deadline:
		_finish(false, "TIMEOUT")
		return
	_http.poll()
	var status := _http.get_status()
	if status in [HTTPClient.STATUS_CANT_CONNECT, HTTPClient.STATUS_CANT_RESOLVE,
			HTTPClient.STATUS_CONNECTION_ERROR, HTTPClient.STATUS_TLS_HANDSHAKE_ERROR]:
		_finish(false, "CONNECTION_FAILED")
		return
	if status == HTTPClient.STATUS_CONNECTED:
		if _request_sent:
			_finish(true, "OK")
		else:
			_send()
		return
	if status == HTTPClient.STATUS_REQUESTING or status == HTTPClient.STATUS_RESOLVING \
			or status == HTTPClient.STATUS_CONNECTING:
		return
	if status == HTTPClient.STATUS_BODY:
		_consume(_http.read_response_body_chunk())
		return


func _send() -> void:
	_request_sent = true
	var error := _http.request(HTTPClient.METHOD_POST, _path, _headers, _body)
	if error != OK:
		_finish(false, "REQUEST_FAILED")
		return


func _consume(chunk: PackedByteArray) -> void:
	if chunk.is_empty():
		return
	_buffer.append_array(chunk)
	while true:
		var marker := _find_event_boundary()
		if marker < 0:
			return
		var raw := _buffer.slice(0, marker).get_string_from_utf8().replace("\r\n", "\n")
		_buffer = _buffer.slice(marker + 2)
		_handle_event(raw)


func _find_event_boundary() -> int:
	for index in range(0, maxi(0, _buffer.size() - 1)):
		if _buffer[index] == 10 and _buffer[index + 1] == 10:
			return index
		if index + 3 < _buffer.size() and _buffer[index] == 13 and _buffer[index + 1] == 10 \
				and _buffer[index + 2] == 13 and _buffer[index + 3] == 10:
			_buffer.remove_at(index)
			return index + 1
	return -1


func _handle_event(raw: String) -> void:
	var data_lines: Array[String] = []
	for line in raw.split("\n"):
		if line.begins_with("data:"):
			data_lines.append(line.substr(5).strip_edges())
	if data_lines.is_empty():
		return
	var payload := "\n".join(data_lines)
	if payload == "[DONE]":
		return
	var parsed: Variant = JSON.parse_string(payload)
	if not parsed is Dictionary:
		return
	if parsed.get("usage") is Dictionary:
		_usage = parsed.usage.duplicate()
	var choices: Variant = parsed.get("choices")
	if choices is Array and not choices.is_empty() and choices[0] is Dictionary:
		var piece: Variant = choices[0].get("delta", {}).get("content")
		if piece is String and not piece.is_empty():
			_content += piece
			delta.emit(piece)
	elif parsed.get("delta") is String and not parsed.delta.is_empty():
		_content += parsed.delta
		delta.emit(parsed.delta)


func _finish(ok: bool, code: String) -> void:
	if not _active:
		return
	_active = false
	set_process(false)
	if _http != null:
		_http.close()
	_result = {"ok": ok, "code": code, "content": _content, "usage": _usage}
	completed.emit()


static func _parse_url(url: String) -> Dictionary:
	var tls := url.begins_with("https://")
	if not tls and not url.begins_with("http://"):
		return {}
	var rest := url.substr(8 if tls else 7)
	var slash := rest.find("/")
	if slash < 0:
		return {}
	var authority := rest.substr(0, slash)
	var path := rest.substr(slash)
	var host := authority.get_slice(":", 0)
	var port := 443 if tls else 80
	if authority.contains(":"):
		port = int(authority.get_slice(":", 1))
	return {"host":host, "port":port, "path":path, "tls":tls}
