extends Logger
## 引擎日志桥接：线程安全收集错误，在主线程补充 TLS 信息并合并重复项。

const Schema = preload("res://src/logging/log_schema.gd")
const WINDOW_MS := 1000

enum EngineErrorType { ERROR = 0, WARNING = 1, SCRIPT = 2, SHADER = 3 }

## Godot 的 TLS 报错会把 mbedTLS 原始负码直接打进 detail；这里补上名称。
const MBEDTLS_ERRORS := {
	-9984: "MBEDTLS_ERR_X509_CERT_VERIFY_FAILED",
	-29312: "MBEDTLS_ERR_SSL_PEER_VERIFY_FAILED",
	-30592: "MBEDTLS_ERR_SSL_FATAL_ALERT_MESSAGE",
	-28928: "MBEDTLS_ERR_SSL_BAD_INPUT_DATA",
	-32512: "MBEDTLS_ERR_SSL_CONN_EOF",
	-27648: "MBEDTLS_ERR_SSL_INTERNAL_ERROR",
}
const MBEDTLS_CAUSES := {
	-9984: "certificate_verify_failed",
	-29312: "peer_verify_failed",
	-30592: "fatal_alert",
	-28928: "bad_input",
	-32512: "connection_eof",
	-27648: "internal_error",
}

var _logger: RefCounted
var _windows: Dictionary = {}
var _is_accepting := true
var _events: Array[Dictionary] = []
var _events_mutex := Mutex.new()
var _is_drain_scheduled := false


func _init(logger: RefCounted) -> void:
	_logger = logger


## Godot Logger override; it may run off the main thread, so only sanitize and enqueue here.
func _log_error(
	function: String, file: String, line: int, code: String, rationale: String,
	_editor_notify: bool, error_type: int, script_backtraces: Array[ScriptBacktrace]
) -> void:
	var event := {
		"function": Schema.sanitize_text(function, 128), "file": Schema.sanitize_text(file, 256),
		"line": line, "code": Schema.sanitize_text(code), "rationale": Schema.sanitize_text(rationale),
		"error_type": error_type,
		"frames": Schema.sanitize_stack(_stack_frames(function, file, line, script_backtraces)),
	}
	_events_mutex.lock()
	if _is_accepting:
		_events.append(event)
		if not _is_drain_scheduled:
			_is_drain_scheduled = true
			_drain_events.call_deferred()
	_events_mutex.unlock()


## 主线程每帧调用；没有窗口时立即返回，不产生额外开销。
func flush(now_ms: int = 0) -> void:
	_drain_events()
	if _windows.is_empty():
		return
	_flush_expired(Time.get_ticks_msec() if now_ms <= 0 else now_ms)


## 停止接收引擎日志、冲刷队列并写出尚未完成的重复汇总。
func stop() -> void:
	_events_mutex.lock()
	_is_accepting = false
	_events_mutex.unlock()
	_drain_events()
	for key in _windows.keys():
		_emit_summary(_windows[key])
	_windows.clear()
	if _logger != null and _logger.has_method("drain"):
		_logger.drain()
	_logger = null


func _save(
	file: String, line: int, code: String, rationale: String,
	error_type: int, frames: Array
) -> void:
	if _logger == null:
		return
	var now := Time.get_ticks_msec()
	_flush_expired(now)
	var resolved := _engine_code(error_type, code)
	var key := "%s:%d:%s:%d" % [file, line, resolved, error_type]
	if _should_suppress(now, key):
		return
	var annotated := _describe_tls_error(rationale if not rationale.is_empty() else code)
	var warning := error_type == EngineErrorType.WARNING
	_windows[key] = {
		"started": now, "suppressed": 0, "code": resolved,
		"detail": str(annotated.get("detail", "")),
		"mbedtls_code": int(annotated.get("mbedtls_code", 0)),
		"mbedtls_name": str(annotated.get("mbedtls_name", "")), "warning": warning,
	}
	var fields := _build_fields(annotated, resolved, warning, frames)
	_logger.record_as("system", "engine_warning" if warning else "engine_error", fields)


func _should_suppress(now: int, key: String) -> bool:
	if not _windows.has(key):
		return false
	var window: Dictionary = _windows.get(key, {})
	if now - int(window.get("started", 0)) >= WINDOW_MS:
		return false
	window["suppressed"] = int(window.get("suppressed", 0)) + 1
	_windows[key] = window
	return true


func _build_fields(
	annotated: Dictionary, code: String, warning: bool, frames: Array
) -> Dictionary:
	var fields := {
		"module": "engine", "code": code,
		"detail": str(annotated.get("detail", "")), "stack": frames,
		"phase": "warning" if warning else "error", "count": 1,
		"level": "WARN" if warning else "ERROR",
	}
	var tls_data := _tls_data(annotated)
	if not tls_data.is_empty():
		fields["data"] = tls_data
	return fields


func _drain_events() -> void:
	var events: Array[Dictionary] = []
	_events_mutex.lock()
	_is_drain_scheduled = false
	events = _events
	_events = []
	_events_mutex.unlock()
	for event in events:
		var frames: Array = []
		frames.assign(event.get("frames", []))
		_save(
			str(event.get("file", "")), int(event.get("line", 0)),
			str(event.get("code", "")), str(event.get("rationale", "")),
			int(event.get("error_type", EngineErrorType.ERROR)), frames
		)


func _flush_expired(now: int) -> void:
	for key in _windows.keys():
		var window: Dictionary = _windows.get(key, {})
		if now - int(window.get("started", 0)) < WINDOW_MS:
			continue
		_emit_summary(window)
		_windows.erase(key)


func _emit_summary(window: Dictionary) -> void:
	if _logger == null or int(window.get("suppressed", 0)) <= 0:
		return
	var warning := bool(window.get("warning", false))
	var count := int(window.get("suppressed", 0))
	var detail := str(window.get("detail", ""))
	var fields := {
		"module": "engine", "code": str(window.get("code", "ENGINE_ERROR")),
		"detail": "1 秒内重复 %d 次；首条：%s" % [count, detail],
		"phase": "warning" if warning else "error", "count": count,
		"level": "WARN" if warning else "ERROR",
	}
	var tls_data := _tls_data(window)
	tls_data["window_ms"] = WINDOW_MS
	fields["data"] = tls_data
	_logger.record_as("system", "engine_warning_repeated" if warning else "engine_error_repeated", fields)


static func _describe_tls_error(rationale: String) -> Dictionary:
	var marker := "TLS handshake error:"
	var index := rationale.find(marker)
	if index < 0:
		return {"detail": rationale, "mbedtls_code": 0, "mbedtls_name": ""}
	var rest := rationale.substr(index + marker.length()).strip_edges()
	var digits := ""
	var offset := 0
	while offset < rest.length():
		var code_point := rest.unicode_at(offset)
		var character := rest.substr(offset, 1)
		if character == "-" or (code_point >= 48 and code_point <= 57):
			digits += character
			offset += 1
		else:
			break
	if digits.is_empty() or digits == "-":
		return {"detail": rationale, "mbedtls_code": 0, "mbedtls_name": ""}
	var mbedtls_code := int(digits)
	var mbedtls_name := str(MBEDTLS_ERRORS.get(mbedtls_code, ""))
	if mbedtls_name.is_empty():
		return {"detail": rationale, "mbedtls_code": mbedtls_code, "mbedtls_name": ""}
	return {
		"detail": "%s (%s)" % [rationale, mbedtls_name],
		"mbedtls_code": mbedtls_code,
		"mbedtls_name": mbedtls_name,
	}


static func _tls_data(annotated: Dictionary) -> Dictionary:
	var code := int(annotated.get("mbedtls_code", 0))
	if code == 0:
		return {}
	var data := {
		"mbedtls_code": code, "mbedtls_name": str(annotated.get("mbedtls_name", "")),
		"tls_stage": "handshake",
	}
	var cause := _tls_cause_for(code)
	if not cause.is_empty():
		data["tls_cause"] = cause
	return data


static func _tls_cause_for(code: int) -> String:
	return str(MBEDTLS_CAUSES.get(code, ""))


func _engine_code(error_type: int, code: String) -> String:
	match error_type:
		EngineErrorType.WARNING:
			return "ENGINE_WARNING"
		EngineErrorType.SCRIPT:
			return "ENGINE_SCRIPT"
		EngineErrorType.SHADER:
			return "ENGINE_SHADER"
		_:
			return "ENGINE_ERROR" if code.is_empty() else code


func _stack_frames(
	function: String, file: String, line: int, script_backtraces: Array[ScriptBacktrace]
) -> Array[Dictionary]:
	var frames: Array[Dictionary] = []
	if not function.is_empty() or not file.is_empty():
		frames.append({"function": function, "source": file, "line": line})
	for trace in script_backtraces:
		if trace == null or not trace.has_method("get_frame_count"):
			continue
		var count: int = trace.get_frame_count()
		for index in count:
			frames.append({
				"function": trace.get_frame_function(index),
				"source": trace.get_frame_file(index),
				"line": trace.get_frame_line(index),
			})
	return frames
