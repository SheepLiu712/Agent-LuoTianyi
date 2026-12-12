extends Node
## OpenAI 兼容 SSE 请求：单次使用，逐事件解析 data 行并保留末帧 usage。
## 取消只关闭本请求；流式过程中节点退出会主动收尾，避免协程永久挂起。

const Defaults = preload("res://src/network/network_defaults.gd")
const Result = preload("res://src/domain/result.gd")
const LogSchema = preload("res://src/logging/log_schema.gd")
const LogEvents = preload("res://src/logging/log_events.gd")
const ServerAddress = preload("res://src/domain/server_address.gd")
const HttpErrorBody = preload("res://src/network/http_error_body.gd")

const LF := 10
const CR := 13
const MAX_BODY_BYTES := Defaults.MODEL_MAX_BODY_BYTES

signal delta_received(text: String)
signal stream_completed

var _logger: RefCounted
var _http: HTTPClient
var _buffer := PackedByteArray()
var _content := ""
var _usage: Dictionary = {}
var _result: Dictionary = {}
var _is_active := false
var _is_request_sent := false
var _deadline := 0
var _path := ""
var _url := ""
var _started_usec := 0
var _trace_id := ""
var _response_status := 0
var _is_normal_end := false
var _received_bytes := 0
var _is_error_response := false
var _error_body := PackedByteArray()
var _headers := PackedStringArray()
var _body := ""


func _init(logger: RefCounted) -> void:
	_logger = logger


func run_async(
	url: String,
	body: String,
	headers: PackedStringArray,
	timeout_seconds: float = Defaults.MODEL_TIMEOUT_SECONDS
) -> Dictionary:
	if _is_active:
		return Result.fail("BUSY", "SSE request is already running")
	stop()
	var normalized := ServerAddress.normalize(url)
	_url = normalized if not normalized.is_empty() else url
	_started_usec = Time.get_ticks_usec()
	_trace_id = LogSchema.new_trace_id("req")
	var parsed := _parse_url(_url)
	if parsed.is_empty():
		var invalid := Result.fail(
			"INVALID_URL", "SSE URL must be HTTP(S) with a path"
		)
		invalid.merge({"status": 0, "trace_id": _trace_id})
		_log_terminal(invalid, 0, 0)
		return invalid
	_path = str(parsed.get("path", "/"))
	_http = HTTPClient.new()
	var host := str(parsed.get("host", ""))
	var port := int(parsed.get("port", 443))
	var tls := bool(parsed.get("tls", true))
	var error := _http.connect_to_host(
		host, port, TLSOptions.client() if tls else null
	)
	if error != OK:
		var failed := Result.fail("CONNECT_FAILED", error_string(error))
		failed.merge({"status": 0, "trace_id": _trace_id})
		_log_terminal(failed, 0, 0)
		_http.close()
		_http = null
		return failed
	_is_active = true
	_is_request_sent = false
	_is_error_response = false
	_error_body.clear()
	_buffer.clear()
	_content = ""
	_usage = {}
	_result = {}
	_response_status = 0
	_is_normal_end = false
	_received_bytes = 0
	_deadline = (
		Time.get_ticks_msec()
		+ int(Defaults.effective_timeout_seconds(timeout_seconds) * 1000.0)
	)
	_headers = headers
	_body = body
	set_process(true)
	await stream_completed
	if not is_inside_tree():
		return Result.fail("CANCELLED")
	return _result


func cancel() -> void:
	if not _is_active:
		return
	_finish(false, "CANCELLED")


func stop() -> void:
	cancel()


func _exit_tree() -> void:
	cancel()


func _process(_delta: float) -> void:
	if not _is_active:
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
	if _is_error_response:
		_advance_error_response()
		return
	var status := _http.get_status()
	if status in [
		HTTPClient.STATUS_CANT_CONNECT,
		HTTPClient.STATUS_CANT_RESOLVE,
		HTTPClient.STATUS_CONNECTION_ERROR,
		HTTPClient.STATUS_TLS_HANDSHAKE_ERROR,
	]:
		_finish(false, "CONNECTION_FAILED")
		return
	if status == HTTPClient.STATUS_CONNECTED:
		if _is_request_sent:
			_end_stream(true)
		else:
			_send()
		return
	if status == HTTPClient.STATUS_DISCONNECTED:
		_end_stream(
			_response_status > 0
			and _received_bytes == _http.get_response_body_length()
		)
		return
	if status == HTTPClient.STATUS_BODY:
		_consume(_http.read_response_body_chunk())
		return


func _advance_error_response() -> void:
	var status := _http.get_status()
	if status == HTTPClient.STATUS_BODY:
		var chunk := _http.read_response_body_chunk()
		if not chunk.is_empty():
			_error_body.append_array(chunk)
			if _error_body.size() > MAX_BODY_BYTES:
				_finish(false, "BODY_LIMIT_EXCEEDED")
		return
	if status not in [
		HTTPClient.STATUS_CONNECTED,
		HTTPClient.STATUS_DISCONNECTED,
		HTTPClient.STATUS_CANT_CONNECT,
		HTTPClient.STATUS_CANT_RESOLVE,
		HTTPClient.STATUS_CONNECTION_ERROR,
		HTTPClient.STATUS_TLS_HANDSHAKE_ERROR,
	]:
		return
	var fallback_code := "AUTH_REJECTED" if _response_status == 401 else "HTTP_ERROR"
	var classified := HttpErrorBody.classify(
		_response_status,
		_error_body,
		fallback_code,
		LogEvents.describe_http_failure(_error_body, _response_status),
	)
	_finish(
		false,
		str(classified.get("code", fallback_code)),
		str(classified.get("detail", "")),
	)


func _send() -> void:
	_is_request_sent = true
	var error := _http.request(HTTPClient.METHOD_POST, _path, _headers, _body)
	if error != OK:
		_finish(false, "REQUEST_FAILED")


func _consume(chunk: PackedByteArray) -> void:
	if chunk.is_empty():
		return
	if _received_bytes + chunk.size() > MAX_BODY_BYTES:
		_finish(false, "BODY_LIMIT_EXCEEDED")
		return
	_received_bytes += chunk.size()
	_buffer.append_array(chunk)
	if _buffer.size() > MAX_BODY_BYTES:
		_finish(false, "BODY_LIMIT_EXCEEDED")
		return
	while _is_active:
		var marker := _find_event_boundary()
		if marker < 0:
			return
		var raw := _buffer.slice(0, marker).get_string_from_utf8().replace(
			"\r\n", "\n"
		)
		_buffer = _buffer.slice(marker + 2)
		_handle_event(raw)


func _find_event_boundary() -> int:
	for index in range(0, maxi(0, _buffer.size() - 1)):
		if _buffer[index] == LF and _buffer[index + 1] == LF:
			return index
		if (
			index + 3 < _buffer.size()
			and _buffer[index] == CR
			and _buffer[index + 1] == LF
			and _buffer[index + 2] == CR
			and _buffer[index + 3] == LF
		):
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
		_is_normal_end = true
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
	var usage: Variant = parsed.get("usage")
	if usage is Dictionary:
		_usage = usage.duplicate()
	var choices: Variant = parsed.get("choices")
	# OpenAI 的最终 usage-only 帧没有 choices 或 content delta。
	if choices is Array and choices.is_empty() and usage is Dictionary:
		_is_normal_end = true
	if choices is Array and not choices.is_empty() and choices[0] is Dictionary:
		_apply_choice(choices[0])
	else:
		_emit_piece(parsed.get("delta"))


func _apply_choice(choice: Dictionary) -> void:
	if choice.get("finish_reason") != null:
		_is_normal_end = true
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
		if not _is_error_response:
			_is_error_response = true
			_error_body.clear()
	return true


func _end_stream(clean: bool) -> void:
	if not clean or not _is_normal_end or not _buffer.is_empty():
		_finish(
			false,
			"TRUNCATED_STREAM",
			"SSE ended without a complete terminal event",
		)
		return
	_finish(true, "OK")


func _finish(ok: bool, code: String, detail: String = "") -> void:
	if not _is_active:
		return
	_is_active = false
	set_process(false)
	var status := _response_status
	if _http != null:
		_http.close()
	if not ok and detail.is_empty():
		detail = "SSE request ended: %s" % code
	_result = Result.ok() if ok else Result.fail(code, detail)
	_result["content"] = _content
	_result["usage"] = _usage
	_result["status"] = status
	_result["trace_id"] = _trace_id
	_log_terminal(_result, status, _content.to_utf8_buffer().size())
	stream_completed.emit()


func _log_terminal(result: Dictionary, status: int, bytes: int) -> void:
	LogEvents.record_http_request(
		_logger,
		result,
		status,
		bytes,
		_started_usec,
		_trace_id,
		LogSchema.get_route_for(_url),
		LogEvents.get_http_method_name(HTTPClient.METHOD_POST),
		LogSchema.get_origin_for(_url),
	)


static func _parse_url(url: String) -> Dictionary:
	var normalized := ServerAddress.normalize(url)
	if normalized.is_empty() or not ServerAddress.allows_insecure(normalized):
		return {}
	var scheme_end := normalized.find("://")
	if scheme_end < 0:
		return {}
	var tls := normalized.begins_with("https://")
	var rest := normalized.substr(scheme_end + 3)
	var slash := rest.find("/")
	if slash < 0:
		return {}
	var authority := rest.substr(0, slash)
	var path := rest.substr(slash)
	var host := authority
	var port := 443 if tls else 80
	if authority.begins_with("["):
		var close := authority.find("]")
		if close < 0:
			return {}
		host = authority.substr(0, close + 1)
		if close + 1 < authority.length() and authority[close + 1] == ":":
			port = int(authority.substr(close + 2))
	elif authority.contains(":"):
		host = authority.get_slice(":", 0)
		port = int(authority.get_slice(":", 1))
	if host.is_empty() or port < 1 or port > 65535:
		return {}
	return {"host": host, "port": port, "path": path, "tls": tls}
