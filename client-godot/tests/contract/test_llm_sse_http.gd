extends "res://tests/support/test_harness.gd"

const SseRequest = preload("res://src/network/sse_request.gd")
const ClientLog = preload("res://src/logging/client_log.gd")

var _base: String = ""
var _logger: ClientLog
var _pieces: Array[String] = []


func _run_all() -> void:
	_base = OS.get_environment("GODOT_TEST_SERVER")
	if not _base.begins_with("http://127.0.0.1:"):
		_fail("missing loopback fixture address")
		return
	_logger = ClientLog.new(_temp_dir("sse-contract"))
	await _control("reset")
	for route: String in ["/chat/completions", "/v1/chat/completions"]:
		var result: Dictionary = await _request("normal", route)
		_eq(result.get("ok", false), true, "SSE complete " + route)
		_eq(result.get("code", ""), "OK", "SSE terminal code")
		_eq(result.get("status", 0), 200, "SSE HTTP status")
		_eq(result.get("content", ""), "你好，世界🌍", "cross-chunk UTF-8 reconstruction")
		_eq(_pieces, ["你好", "，世界🌍"], "fragmented event ordering and CRLF framing")
		var usage: Dictionary = result.get("usage", {})
		_eq(usage.get("prompt_tokens", 0), 3, "usage prompt tokens")
		_eq(usage.get("completion_tokens", 0), 4, "usage completion tokens")
		_eq(usage.get("total_tokens", 0), 7, "usage total tokens")
	for scenario: String in ["error", "json_error", "invalid_json", "truncated", "runtime_not_ready"]:
		var result: Dictionary = await _request(scenario, "/v1/chat/completions")
		_eq(result.get("ok", true), false, "SSE failure " + scenario)
		var codes: Dictionary = {"error": "SERVER_ERROR", "json_error": "SERVER_ERROR",
			"invalid_json": "INVALID_JSON", "truncated": "TRUNCATED_STREAM",
			"runtime_not_ready": "SYSTEM_RUNTIME_NOT_READY"}
		_eq(result.get("code", ""), codes.get(scenario, ""), "SSE error classification " + scenario)
		if scenario == "runtime_not_ready":
			_eq(result.get("status", 0), 503, "runtime not ready HTTP status")
		else:
			_eq(result.get("content", ""), "你好", "partial content retained on failure")
	await _cancel()
	await _control("reset")
	_logger.finish()


func _request(scenario: String, route: String) -> Dictionary:
	await _control("config", {"sse_scenario": scenario, "sse_delay_ms": 20})
	_pieces.clear()
	var request: SseRequest = SseRequest.new(_logger)
	root.add_child(request)
	request.delta_received.connect(func(piece: String) -> void: _pieces.append(piece))
	var result: Dictionary = await request.run_async(_base + route,
		JSON.stringify({"model": "fixture", "stream": true, "messages": []}),
		PackedStringArray(["Content-Type: application/json"]), 3.0)
	request.queue_free()
	await _frames(2)
	return result


func _cancel() -> void:
	await _control("reset")
	await _control("config", {"sse_scenario": "slow"})
	var request: SseRequest = SseRequest.new(_logger)
	root.add_child(request)
	var deltas: Array[String] = []
	var terminals: Array[int] = []
	request.delta_received.connect(func(piece: String) -> void:
		deltas.append(piece)
		request.cancel.call_deferred())
	request.stream_completed.connect(func() -> void: terminals.append(1))
	var result: Dictionary = await request.run_async(_base + "/v1/chat/completions", "{}",
		PackedStringArray(["Content-Type: application/json"]), 3.0)
	_eq(result.get("ok", true), false, "cancelled SSE fails")
	_eq(result.get("code", ""), "CANCELLED", "client cancellation code")
	_eq(deltas, ["你好"], "cancel after first complete delta")
	_eq(terminals.size(), 1, "cancellation emits one terminal signal")
	request.cancel()
	request.stop()
	await _frames(10)
	_eq(terminals.size(), 1, "repeated cancel is idempotent")
	_eq(deltas, ["你好"], "no late deltas after cancellation")
	var deadline: int = Time.get_ticks_msec() + 3000
	var state: Dictionary = {}
	while Time.get_ticks_msec() < deadline:
		state = await _control("state")
		var counters: Dictionary = state.get("counters", {})
		if int(counters.get("sse_cancelled", 0)) > 0:
			break
		await _frames(5)
	var counters: Dictionary = state.get("counters", {})
	_check(int(counters.get("sse_cancelled", 0)) > 0, "server observes closed SSE socket")
	_eq(counters.get("sse_completed", -1), 0, "cancelled stream never completes on server")
	request.queue_free()
	await _frames(2)


func _control(action: String, payload: Dictionary = {}) -> Dictionary:
	var http: HTTPRequest = HTTPRequest.new()
	http.timeout = 3.0
	root.add_child(http)
	var method: int = HTTPClient.METHOD_GET if action == "state" else HTTPClient.METHOD_POST
	var error: Error = http.request(_base + "/__fixture__/" + action,
		PackedStringArray(["Content-Type: application/json"]), method, JSON.stringify(payload))
	_eq(error, OK, "fixture control starts")
	var result: Dictionary = {}
	if error == OK:
		var response: Array[Variant] = await http.request_completed
		_eq(response[0], HTTPRequest.RESULT_SUCCESS, "fixture control completes")
		_eq(response[1], 200, "fixture control HTTP status")
		var parser: JSON = JSON.new()
		_eq(parser.parse((response[3] as PackedByteArray).get_string_from_utf8()), OK, "fixture JSON")
		if parser.data is Dictionary:
			result = parser.data
	http.queue_free()
	return result
