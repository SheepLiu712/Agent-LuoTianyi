extends Node
const Defaults = preload("res://src/network/network_defaults.gd")
## OpenAI-compatible SSE request. Runs on HTTPClient so deltas reach the caller
## before the response completes; cancellation closes only this request.

const Result = preload("res://src/domain/result.gd")
const Schema = preload("res://src/logging/log_schema.gd")
const LogEvents = preload("res://src/logging/log_events.gd")

signal delta_received(text: String)
signal completed

var _logger: RefCounted
var _http: HTTPClient
var _buffer := PackedByteArray()
var _content := ""
var _usage: Dictionary = {}
var _result: Dictionary = {}
var _active := false
var _request_sent := false
var _deadline := 0
var _path := ""
var _url := ""
var _started_usec := 0
var _trace_id := ""
var _response_status := 0
var _normal_end := false
var _received_bytes := 0


func _init(logger: RefCounted) -> void:
	_logger = logger


func run(url: String, body: String, headers: PackedStringArray, timeout_seconds: float = Defaults.MODEL_TIMEOUT_SECONDS) -> Dictionary:
	stop()
	_url = url
	_started_usec = Time.get_ticks_usec()
	_trace_id = Schema.new_trace_id("req")
	var parsed := _parse_url(url)
	if parsed.is_empty():
		var invalid := Result.fail("INVALID_URL", "SSE URL must be HTTP(S) with a path")
		invalid.merge({"status":0, "trace_id":_trace_id})
		LogEvents.http(_logger, invalid, 0, 0, _started_usec, _trace_id, Schema.get_route_for(url), "POST", Schema.get_origin_for(url))
		return invalid
	_path = parsed.path
	_http = HTTPClient.new()
	var error := _http.connect_to_host(parsed.host, parsed.port,
		TLSOptions.client() if parsed.tls else null)
	if error != OK:
		var failed := Result.fail("CONNECT_FAILED", error_string(error))
		failed.merge({"status":0, "trace_id":_trace_id})
		LogEvents.http(_logger, failed, 0, 0, _started_usec, _trace_id, Schema.get_route_for(url), "POST", Schema.get_origin_for(url))
		return failed
	_active = true
	_request_sent = false
	_buffer.clear()
	_content = ""
	_usage = {}
	_result = {}
	_response_status = 0
	_normal_end = false
	_received_bytes = 0
	_deadline = Time.get_ticks_msec() + int(Defaults.effective_timeout_seconds(timeout_seconds) * 1000.0)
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
	if not _poll_response():
		return
	_advance_connection()


func _poll_response() -> bool:
	var poll_error := _http.poll()
	if poll_error != OK:
		_finish(false, "CONNECTION_FAILED", error_string(poll_error))
		return false
	if _http.has_response() and not _accept_status(_http.get_response_code()):
		return false
	return true


func _advance_connection() -> void:
	var status := _http.get_status()
	if status in [HTTPClient.STATUS_CANT_CONNECT, HTTPClient.STATUS_CANT_RESOLVE,
			HTTPClient.STATUS_CONNECTION_ERROR, HTTPClient.STATUS_TLS_HANDSHAKE_ERROR]:
		_finish(false, "CONNECTION_FAILED")
		return
	if status == HTTPClient.STATUS_CONNECTED:
		if _request_sent:
			_end_stream(true)
		else:
			_send()
		return
	if status == HTTPClient.STATUS_DISCONNECTED:
		_end_stream(_response_status > 0 and _received_bytes == _http.get_response_body_length())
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
	_received_bytes += chunk.size()
	_buffer.append_array(chunk)
	while _active:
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
	var event_name := ""
	var data_lines: Array[String] = []
	for line in raw.split("\n"):
		if line.begins_with("event:"):
			event_name = line.substr(6).strip_edges()
		if line.begins_with("data:"):
			data_lines.append(line.substr(5).strip_edges())
	if event_name == "error":
		_finish(false, "SERVER_ERROR", "SSE server error event")
		return
	if data_lines.is_empty():
		return
	var payload := "\n".join(data_lines)
	if payload.is_empty():
		return
	if payload == "[DONE]":
		_normal_end = true
		_finish(true, "OK")
		return
	var parser := JSON.new()
	if parser.parse(payload) != OK:
		_finish(false, "INVALID_JSON", "SSE data must be a JSON object")
		return
	var parsed: Variant = parser.data
	if not parsed is Dictionary:
		_finish(false, "INVALID_JSON", "SSE data must be a JSON object")
		return
	if parsed.has("error"):
		_finish(false, "SERVER_ERROR", "SSE response contains an error")
		return
	_apply_payload(parsed)


func _apply_payload(parsed: Dictionary) -> void:
	if parsed.get("usage") is Dictionary:
		_usage = parsed.usage.duplicate()
	var choices: Variant = parsed.get("choices")
	# OpenAI's final usage-only frame has no choices or content delta.
	if choices is Array and choices.is_empty() and parsed.get("usage") is Dictionary:
		_normal_end = true
	if choices is Array and not choices.is_empty() and choices[0] is Dictionary:
		_apply_choice(choices[0])
	else:
		_emit_piece(parsed.get("delta"))


func _apply_choice(choice: Dictionary) -> void:
	if choice.get("finish_reason") != null:
		_normal_end = true
	var change: Variant = choice.get("delta", {})
	if change is Dictionary:
		_emit_piece(change.get("content"))


func _emit_piece(piece: Variant) -> void:
	if piece is String and not piece.is_empty():
		_content += piece
		delta_received.emit(piece)


func _accept_status(status: int) -> bool:
	_response_status = status
	if status < 200 or status >= 300:
		_finish(false, "HTTP_ERROR", "SSE HTTP status %d" % status)
		return false
	return true


func _end_stream(clean: bool) -> void:
	if not clean or not _normal_end or not _buffer.is_empty():
		_finish(false, "TRUNCATED_STREAM", "SSE ended without a complete terminal event")
		return
	_finish(true, "OK")


func _finish(ok: bool, code: String, detail: String = "") -> void:
	if not _active:
		return
	_active = false
	set_process(false)
	var status := _response_status
	if _http != null:
		_http.close()
	if not ok and detail.is_empty():
		detail = "SSE request ended: %s" % code
	_result = Result.ok() if ok else Result.fail(code, detail)
	_result.merge({"content":_content, "usage":_usage, "status":status, "trace_id":_trace_id})
	LogEvents.http(_logger, _result, status, _content.length(), _started_usec, _trace_id,
		Schema.get_route_for(_url), "POST", Schema.get_origin_for(_url))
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
