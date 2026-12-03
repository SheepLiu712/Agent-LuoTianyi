extends Node
## 只读连通性探测：先测公网基线，再测目标服务器。
## 只复用客户端自身的 HTTPRequest/TLS 栈，不写档案、不改会话状态。

const Defaults = preload("res://src/network/network_defaults.gd")
const LogSchema = preload("res://src/logging/log_schema.gd")
const LogEvents = preload("res://src/logging/log_events.gd")
const JsonRequest = preload("res://src/network/json_request.gd")
const ServerAddress = preload("res://src/domain/server_address.gd")

const TARGET_ROUTE := "/auth/public_key"
const PROBE_TIMEOUT_SECONDS := Defaults.PROBE_TIMEOUT_SECONDS
const PROBE_BODY_LIMIT_BYTES := Defaults.ACCOUNT_MAX_BODY_BYTES

enum Stage { HTTP, DNS, TCP, TLS, TIMEOUT, UNKNOWN, INVALID, INSECURE }
enum Verdict {
	OK,
	TARGET_ONLY_FAIL,
	BASELINE_FAIL,
	BOTH_FAIL,
	INVALID_ADDRESS,
	INSECURE_ADDRESS,
	CANCELLED,
}

var _logger: RefCounted
var _baseline_url := ""
var _generation := 0
var _active: JsonRequest


func _init(logger: RefCounted, baseline_url: String = "") -> void:
	_logger = logger
	_baseline_url = baseline_url.strip_edges()


func _exit_tree() -> void:
	cancel()


func cancel() -> void:
	_generation += 1
	if is_instance_valid(_active):
		_active.cancel()
	_active = null


func run_async(base: String) -> Dictionary:
	_begin_probe()
	var generation := _generation
	var address := ServerAddress.normalize(base)
	if address.is_empty():
		var invalid := _probe_row(Stage.INVALID, "INVALID_INPUT", "", 0, 0, "")
		var rejected := {
			"ok": false,
			"baseline": invalid,
			"target": invalid,
			"verdict": _verdict_text(Verdict.INVALID_ADDRESS),
			"duration_ms": 0,
		}
		LogEvents.record_connectivity_probe(_logger, rejected)
		return rejected
	if not ServerAddress.allows_insecure(address):
		var insecure := _probe_row(
			Stage.INSECURE,
			"INSECURE_SERVER",
			"服务器地址必须使用 HTTPS（仅回环地址允许 HTTP）",
			0,
			0,
			LogSchema.get_origin_for(address),
		)
		var blocked := {
			"ok": false,
			"baseline": insecure,
			"target": insecure,
			"verdict": _verdict_text(Verdict.INSECURE_ADDRESS),
			"duration_ms": 0,
		}
		LogEvents.record_connectivity_probe(_logger, blocked)
		return blocked
	var started := Time.get_ticks_usec()
	var baseline := _probe_row(Stage.UNKNOWN, "OK", "", 0, 0, "")
	baseline["stage"] = "SKIPPED"
	if not _baseline_url.is_empty():
		baseline = await _request_async(_baseline_url, generation)
	var target: Dictionary = await _request_async(
		address + TARGET_ROUTE, generation
	)
	if generation != _generation or not is_inside_tree():
		return {
			"ok": false,
			"cancelled": true,
			"baseline": baseline,
			"target": target,
			"verdict": _verdict_text(Verdict.CANCELLED),
			"duration_ms": _elapsed(started),
		}
	var result := {
		"ok": bool(baseline.get("ok", false)) and bool(target.get("ok", false)),
		"baseline": baseline,
		"target": target,
		"verdict": _verdict_text(_classify_verdict(baseline, target)),
		"duration_ms": _elapsed(started),
	}
	LogEvents.record_connectivity_probe(_logger, result)
	return result


## 单端点探测，供 TLS 诊断复用。
func probe_one_async(url: String) -> Dictionary:
	_begin_probe()
	return await _request_async(url, _generation)


func _begin_probe() -> void:
	_generation += 1
	if is_instance_valid(_active):
		_active.cancel()
	_active = null


func _request_async(url: String, generation: int) -> Dictionary:
	var origin := LogSchema.get_origin_for(url)
	var started := Time.get_ticks_usec()
	var request := JsonRequest.new(
		PROBE_TIMEOUT_SECONDS, PROBE_BODY_LIMIT_BYTES, _logger
	)
	add_child(request)
	_active = request
	# 探测只关心链路是否打通，不要求响应是 JSON。
	var response: Dictionary = await request.send_async(
		url, HTTPClient.METHOD_GET, {}, PackedStringArray(), false
	)
	if is_instance_valid(request):
		request.queue_free()
	if _active == request:
		_active = null
	var duration := _elapsed(started)
	if generation != _generation or not is_inside_tree():
		return _probe_row(
			Stage.UNKNOWN, "CANCELLED", "", duration, 0, origin
		)
	var status := int(response.get("status", 0))
	return _probe_row(
		_classify_stage(response),
		str(response.get("code", "NETWORK_ERROR")),
		str(response.get("detail", "")),
		duration,
		status,
		origin,
		status > 0,
	)


func _probe_row(
	stage: int,
	code: String,
	detail: String,
	duration_ms: int,
	http_status: int,
	origin: String,
	ok: bool = false
) -> Dictionary:
	return {
		"ok": ok,
		"stage": _stage_text(stage),
		"code": code,
		"detail": detail,
		"duration_ms": duration_ms,
		"http_status": http_status,
		"origin": origin,
	}


static func _classify_stage(response: Dictionary) -> int:
	if int(response.get("status", 0)) > 0:
		return Stage.HTTP
	var result := int(response.get("http_result", -1))
	match result:
		HTTPRequest.RESULT_CANT_RESOLVE:
			return Stage.DNS
		HTTPRequest.RESULT_CANT_CONNECT, HTTPRequest.RESULT_CONNECTION_ERROR:
			return Stage.TCP
		HTTPRequest.RESULT_TLS_HANDSHAKE_ERROR:
			return Stage.TLS
		HTTPRequest.RESULT_TIMEOUT:
			return Stage.TIMEOUT
		_:
			return Stage.UNKNOWN


static func _classify_verdict(
	baseline: Dictionary, target: Dictionary
) -> int:
	var baseline_ok := bool(baseline.get("ok", false))
	var target_ok := bool(target.get("ok", false))
	if str(baseline.get("stage", "")) == "SKIPPED":
		return Verdict.OK if target_ok else Verdict.TARGET_ONLY_FAIL
	if baseline_ok and target_ok:
		return Verdict.OK
	if baseline_ok:
		return Verdict.TARGET_ONLY_FAIL
	if target_ok:
		return Verdict.BASELINE_FAIL
	return Verdict.BOTH_FAIL


static func _stage_text(stage: int) -> String:
	match stage:
		Stage.HTTP:
			return "HTTP"
		Stage.DNS:
			return "DNS"
		Stage.TCP:
			return "TCP"
		Stage.TLS:
			return "TLS"
		Stage.TIMEOUT:
			return "TIMEOUT"
		Stage.INVALID:
			return "INVALID"
		Stage.INSECURE:
			return "INSECURE"
		_:
			return "UNKNOWN"


static func _verdict_text(verdict: int) -> String:
	match verdict:
		Verdict.OK:
			return "ok"
		Verdict.TARGET_ONLY_FAIL:
			return "target_only_fail"
		Verdict.BASELINE_FAIL:
			return "baseline_fail"
		Verdict.BOTH_FAIL:
			return "both_fail"
		Verdict.INVALID_ADDRESS:
			return "invalid_address"
		Verdict.INSECURE_ADDRESS:
			return "insecure_address"
		_:
			return "cancelled"


static func _elapsed(started_usec: int) -> int:
	return int((Time.get_ticks_usec() - started_usec) / 1000.0)
