extends RefCounted
## 日志事件工具：统一网络、界面、账号与文件事务的字段形状。
## 各模块只传业务事实，不重复拼 category/scope/phase 等公共字段。

const Schema = preload("res://src/logging/log_schema.gd")
const ClientLog = preload("res://src/logging/client_log.gd")
const ModuleLogger = preload("res://src/logging/module_logger.gd")

const PROBE_CODES: Array[String] = ["NETWORK_ERROR", "TIMEOUT", "HTTP_ERROR", "INVALID_INPUT"]
const PROBE_FALLBACK_CODE := "NETWORK_ERROR"
const CATEGORY_SYSTEM := "system"
const EVENT_UI_ERROR_SHOWN := "ui_error_shown"
const CODE_UI_ERROR := "UI_ERROR"
const EVENT_SETTINGS_SAVE_FAILED := "settings_save_failed"
const CODE_SETTINGS_SAVE_FAILED := "SETTINGS_SAVE_FAILED"

# HTTPRequest.Result 没有内建的枚举名称查询接口。
const HTTP_RESULT_NAMES := {
	HTTPRequest.RESULT_SUCCESS: "RESULT_SUCCESS",
	HTTPRequest.RESULT_CHUNKED_BODY_SIZE_MISMATCH: "RESULT_CHUNKED_BODY_SIZE_MISMATCH",
	HTTPRequest.RESULT_CANT_CONNECT: "RESULT_CANT_CONNECT",
	HTTPRequest.RESULT_CANT_RESOLVE: "RESULT_CANT_RESOLVE",
	HTTPRequest.RESULT_CONNECTION_ERROR: "RESULT_CONNECTION_ERROR",
	HTTPRequest.RESULT_TLS_HANDSHAKE_ERROR: "RESULT_TLS_HANDSHAKE_ERROR",
	HTTPRequest.RESULT_NO_RESPONSE: "RESULT_NO_RESPONSE",
	HTTPRequest.RESULT_BODY_SIZE_LIMIT_EXCEEDED: "RESULT_BODY_SIZE_LIMIT_EXCEEDED",
	HTTPRequest.RESULT_BODY_DECOMPRESS_FAILED: "RESULT_BODY_DECOMPRESS_FAILED",
	HTTPRequest.RESULT_REQUEST_FAILED: "RESULT_REQUEST_FAILED",
	HTTPRequest.RESULT_DOWNLOAD_FILE_CANT_OPEN: "RESULT_DOWNLOAD_FILE_CANT_OPEN",
	HTTPRequest.RESULT_DOWNLOAD_FILE_WRITE_ERROR: "RESULT_DOWNLOAD_FILE_WRITE_ERROR",
	HTTPRequest.RESULT_REDIRECT_LIMIT_REACHED: "RESULT_REDIRECT_LIMIT_REACHED",
	HTTPRequest.RESULT_TIMEOUT: "RESULT_TIMEOUT",
}


static func get_http_method_name(method: int) -> String:
	match method:
		HTTPClient.METHOD_GET:
			return "GET"
		HTTPClient.METHOD_POST:
			return "POST"
		HTTPClient.METHOD_PUT:
			return "PUT"
		HTTPClient.METHOD_DELETE:
			return "DELETE"
		_:
			return "OTHER"


static func record_http_request(
	logger: ClientLog, response: Dictionary, status: int, bytes: int, started_usec: int,
	trace_id: String, route: String, method: String = "GET", target: String = ""
) -> void:
	var outcome := _outcome(response)
	var ok: bool = bool(response.get("ok", false))
	var detail := ""
	if not ok and response.get("detail") is String:
		detail = str(response.get("detail", ""))
	var fields := {
		"channel": "http", "action": "request", "method": method, "route": route,
		"target": Schema.sanitize_text(target, 128), "status": status,
		"duration_ms": _duration_ms(started_usec), "bytes": bytes, "outcome": outcome,
		"trace_id": trace_id, "code": "OK" if ok else str(response.get("code", "UNKNOWN")),
		"detail": detail,
	}
	if detail == "RESULT_TLS_HANDSHAKE_ERROR":
		fields["data"] = {"tls_stage": "handshake", "tls_result": detail}
	logger.record_as("network", "network_http", fields)


## 一次探测包含公网基线与目标服务器两个端点；结论只落日志，界面保持两行。
static func record_connectivity_probe(logger: ClientLog, result: Dictionary) -> void:
	var baseline: Dictionary = result.get("baseline", {})
	var target: Dictionary = result.get("target", {})
	var baseline_ok := bool(baseline.get("ok", false))
	var baseline_skipped := str(baseline.get("stage", "")) == "SKIPPED"
	var ok := bool(result.get("ok", false))
	var failing: Dictionary = target if baseline_ok or baseline_skipped else baseline
	var code := str(failing.get("code", PROBE_FALLBACK_CODE))
	if code not in PROBE_CODES:
		code = PROBE_FALLBACK_CODE
	logger.record_as("network", "network_probe", {
		"channel": "http", "action": "probe", "method": "GET", "route": "/auth/public_key",
		"target": Schema.sanitize_text(str(target.get("origin", "")), 128),
		"outcome": "success" if ok else "failure",
		"duration_ms": int(result.get("duration_ms", 0)), "code": "OK" if ok else code,
		"detail": str(result.get("verdict", "")),
		"data": {
			"baseline_stage": str(baseline.get("stage", "UNKNOWN")),
			"baseline_ms": int(baseline.get("duration_ms", 0)),
			"baseline_code": str(baseline.get("code", "")),
			"baseline_detail": str(baseline.get("detail", "")),
			"target_stage": str(target.get("stage", "UNKNOWN")),
			"target_ms": int(target.get("duration_ms", 0)),
			"target_code": str(target.get("code", "")),
			"target_detail": str(target.get("detail", "")),
			"verdict": str(result.get("verdict", "")),
		},
	})


## 错误弹窗只提供正文；分类、事件、失败阶段与警告级别在此统一。
static func record_ui_error(logger: ClientLog, detail: String) -> void:
	if logger == null:
		return
	logger.record_as(CATEGORY_SYSTEM, EVENT_UI_ERROR_SHOWN, {
		"code": CODE_UI_ERROR, "detail": detail, "phase": Schema.PHASE_FAILED, "level": ModuleLogger.LEVEL_WARN,
	})


static func record_ui_access(
	logger: ClientLog, route: String, action: String = "open", duration_ms: int = 0,
	outcome: String = "success", method: String = "OPEN"
) -> void:
	logger.record_as("system", "ui_access", {
		"channel": "ui", "action": action, "method": method, "route": route,
		"outcome": outcome, "duration_ms": duration_ms,
		"code": "OK" if outcome == "success" else "UI_ERROR",
	})


## level 为空时按 outcome 推导默认级别（Schema.get_default_level）。
static func record_websocket_event(
	logger: ClientLog, trace_id: String, action: String, method: String, outcome: String,
	duration_ms: int, bytes: int, code: String = "", detail: String = "", level: String = ""
) -> void:
	var resolved := code if not code.is_empty() else ("OK" if outcome == "success" else "UNKNOWN")
	var fields := {
		"channel": "ws", "action": action, "method": method, "route": "/chat_ws",
		"outcome": outcome, "duration_ms": maxi(0, duration_ms), "bytes": maxi(0, bytes),
		"trace_id": trace_id if Schema.is_trace_id(trace_id) else Schema.new_trace_id("ws"),
		"code": resolved, "detail": detail,
	}
	if not level.is_empty():
		fields["level"] = level
	logger.record_as("network", "network_ws", fields)


static func record_ws_audio_summary(
	logger: ClientLog, trace_id: String, frames: int, bytes: int, duration_ms: int
) -> void:
	logger.record_as("network", "network_ws_audio_summary", {
		"channel": "ws", "action": "audio_frames", "method": "WS", "route": "/chat_ws",
		"operation": "audio_frames", "outcome": "success", "duration_ms": maxi(0, duration_ms),
		"bytes": maxi(0, bytes), "frames": maxi(0, frames), "count": maxi(0, frames), "code": "OK",
		"trace_id": trace_id if Schema.is_trace_id(trace_id) else Schema.new_trace_id("ws"),
	})


static func record_auth_event(
	logger: ClientLog, action: String, outcome: String, reason_code: String,
	server: String, username: String, detail: String = ""
) -> void:
	logger.record_as("business", "account_auth", {
		"phase": "complete", "action": action, "outcome": outcome, "reason_code": reason_code,
		"code": reason_code, "subject": Schema.hash_subject(server, username), "detail": detail,
	})


static func record_credential_access(
	logger: ClientLog, action: String, subject: String, outcome: String, reason_code: String
) -> void:
	logger.record_as("storage", "storage_credential", {
		"scope": "file", "operation": action, "outcome": outcome, "duration_ms": 0,
		"code": reason_code, "subject": subject, "phase": "complete",
	})


static func record_file_transaction(
	logger: ClientLog, module: String, operation: String, transaction_id: String,
	success: bool, started_usec: int, code: String, extra: Dictionary = {}
) -> void:
	var fields := {
		"module": module, "transaction_id": transaction_id, "scope": "file", "operation": operation,
		"phase": "committed" if success else "rolled_back",
		"outcome": "success" if success else "failure", "duration_ms": _duration_ms(started_usec),
		"code": code, "detail": "",
	}
	fields.merge(extra, false)
	if extra.get("detail") is String:
		fields["detail"] = str(extra.get("detail", ""))
	logger.record_as("storage", "storage_file_write", fields)


## 只接受服务端 JSON 中的字符串错误说明；结构化校验错误可能回显输入，不能整体序列化。
static func describe_http_failure(body: PackedByteArray, status: int = 0) -> String:
	var raw := body.get_string_from_utf8().strip_edges()
	if not raw.is_empty():
		var parsed: Variant = JSON.parse_string(raw)
		if parsed is Dictionary:
			for key in ["detail", "message", "error"]:
				var value: Variant = parsed.get(key)
				if value is String and not value.is_empty():
					return Schema.sanitize_text(value, 512)
		else:
			return Schema.sanitize_text(raw, 128)
	return "HTTP status %d" % status if status > 0 else ""


## HTTPRequest.Result 枚举必须保留，否则连接失败会退化成含糊的 NETWORK_ERROR。
static func get_http_result_name(result: int) -> String:
	return str(HTTP_RESULT_NAMES.get(result, "RESULT_%d" % result))


static func describe_request_error(error: int) -> String:
	return "%s (%d)" % [error_string(error), error]


static func _outcome(response: Dictionary) -> String:
	if response.get("ok", false):
		return "success"
	return "cancelled" if response.get("code", "") == "CANCELLED" else "failure"


static func _duration_ms(started_usec: int) -> int:
	return floori((Time.get_ticks_usec() - started_usec) / 1000.0)
