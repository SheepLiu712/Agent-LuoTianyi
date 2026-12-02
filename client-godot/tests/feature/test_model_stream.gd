extends SceneTree

const JsonRequest = preload("res://src/network/json_request.gd")
const ModelSettings = preload("res://src/session/model_settings.gd")
const ModelStore = preload("res://src/storage/model_store.gd")
const ModelExecutor = preload("res://src/session/model_executor.gd")
const RecordingLogger = preload("res://tests/support/recording_logger.gd")

var failures: Array[String] = []
var base := ""
var settings: Node
var executor: Node
var http: Node
var directory := ""
var completions := {}
var deltas := {}
var delta_log: Array[Dictionary] = []


func check(ok: bool, label: String) -> void:
	if not ok:
		failures.append(label)
		print("FAIL: ", label)


func _initialize() -> void:
	_run.call_deferred()


func _run() -> void:
	_check_sse_failures()
	_check_sse_terminal_events()
	base = OS.get_environment("GODOT_TEST_SERVER")
	check(not base.is_empty(), "offline fixture server is configured")
	if base.is_empty():
		await _finish()
		return
	directory = "user://stream-test-%s" % Time.get_ticks_usec()
	var logger := RecordingLogger.new()
	settings = ModelSettings.new(JsonRequest.new(15.0, 8 * 1024 * 1024, logger),
		ModelStore.new(ClassDB.instantiate("WindowsSecurity"), directory, logger), logger)
	root.add_child(settings)
	await settings.start({"server":base, "username":"stream"})
	check(str(settings.get_state().get("phase", "")) == "ready",
		"model settings load the fixture types")
	check(_save_text_config("stream-basic", true), "text model config saves")
	executor = ModelExecutor.new(settings, logger, 5.0)
	root.add_child(executor)
	executor.completed.connect(func(response: Dictionary):
		if not completions.has(str(response.get("request_id", ""))):
			completions[str(response.get("request_id", ""))] = response)
	executor.stream_delta_received.connect(func(response: Dictionary):
		delta_log.append(response)
		var id := str(response.get("request_id", ""))
		if not deltas.has(id):
			deltas[id] = []
		deltas[id].append(response))
	executor.start()
	http = JsonRequest.new(15.0, 8 * 1024 * 1024, logger)
	root.add_child(http)
	await _check_order_and_content()
	await _check_split_utf8()
	await _check_usage_frame()
	await _check_cancel_aborts_http()
	await _check_late_result_after_stop()
	await _check_non_stream_and_vlm()
	await _finish()


func _finish() -> void:
	if is_instance_valid(executor):
		executor.queue_free()
	if is_instance_valid(settings):
		settings.queue_free()
	if is_instance_valid(http):
		http.queue_free()
	await process_frame
	if not directory.is_empty():
		for folder in DirAccess.get_directories_at(directory):
			for file in DirAccess.get_files_at(directory.path_join(folder)):
				DirAccess.remove_absolute(directory.path_join(folder).path_join(file))
			DirAccess.remove_absolute(directory.path_join(folder))
		DirAccess.remove_absolute(directory)
	print("Model stream: ", "PASS" if failures.is_empty() else "FAIL")
	quit(0 if failures.is_empty() else 1)


func _save_text_config(model: String, enabled: bool) -> bool:
	var config: Dictionary = settings.get_config("text-purpose")
	config.merge({"enabled":enabled, "provider":"OpenAI 兼容", "base_url":base + "/v1",
		"api_key":"SYNTHETIC_KEY", "model":model, "model_kind":"llm", "params":{},
		"model_capabilities":{"can_use_json":true, "can_enable_thinking":false}}, true)
	return bool(settings.save("text-purpose", config).get("ok", false))


func _stream(request_id: String, model: String, extra: Dictionary = {}) -> void:
	var request := {"request_id":request_id, "type":"text-purpose", "model_kind":"llm",
		"prompt":"offline stream", "params":{}, "use_json":false, "enable_thinking":false,
		"stream":true}
	request.merge(extra, true)
	check(_save_text_config(model, true), "stream config saves: " + model)
	executor.submit(request)


func _wait_completion(request_id: String, timeout: float = 6.0) -> Dictionary:
	var deadline := Time.get_ticks_msec() + int(timeout * 1000.0)
	while Time.get_ticks_msec() < deadline:
		if completions.has(request_id):
			return completions[request_id]
		await create_timer(0.01).timeout
	return {}


func _wait_first_delta(request_id: String, timeout: float = 4.0) -> bool:
	var deadline := Time.get_ticks_msec() + int(timeout * 1000.0)
	while Time.get_ticks_msec() < deadline:
		if deltas.has(request_id) and not deltas[request_id].is_empty():
			return true
		await create_timer(0.01).timeout
	return false


func _check_order_and_content() -> void:
	_stream("basic", "stream-basic")
	var result := await _wait_completion("basic")
	check(not result.is_empty(), "basic stream completes")
	check(str(result.get("content", "")) == "Alpha", "stream content is concatenated in order")
	check(int(result.get("sequence", -1)) == 5, "completion carries the emitted delta count")
	check(bool(result.get("done", false)), "completion is marked done")
	var sequences: Array = []
	var joined := ""
	for delta in deltas.get("basic", []):
		sequences.append(int(delta.get("sequence", -1)))
		joined += str(delta.get("delta", ""))
		check(not bool(delta.get("done", true)), "each delta is marked not done")
	check(sequences == [0, 1, 2, 3, 4], "sequence increases from 0 per delta")
	check(joined == "Alpha", "delta payloads join to the completion content")
	var basic_stat := await _sse_stat("stream-basic")
	check(basic_stat.get("stream_options") == {"include_usage":true},
		"stream request asks for usage")
	check(basic_stat.get("auth") == ["Bearer SYNTHETIC_KEY"],
		"stream request carries the supplier key")


func _check_split_utf8() -> void:
	_stream("split", "stream-split")
	var result := await _wait_completion("split")
	check(not result.is_empty(), "split UTF-8 stream completes")
	check(str(result.get("content", "")) == "前半你好后半",
		"multi-byte character split across TCP writes stays intact: " + str(result.get("content", "")))
	check(int(result.get("sequence", -1)) == 3, "split stream counts only content deltas")


func _check_usage_frame() -> void:
	_stream("usage", "stream-usage")
	var result := await _wait_completion("usage")
	check(not result.is_empty(), "usage stream completes")
	check(str(result.get("content", "")) == "hi", "usage stream content arrives")
	var usage: Dictionary = result.get("usage", {})
	check(int(usage.get("prompt_tokens", -1)) == 3 and int(usage.get("completion_tokens", -1)) == 2
		and int(usage.get("total_tokens", -1)) == 5,
		"terminal usage frame is captured: " + str(usage))


func _check_cancel_aborts_http() -> void:
	_stream("cancel", "stream-cancel")
	check(await _wait_first_delta("cancel"), "cancel stream starts")
	var before := delta_log.size()
	executor.cancel("cancel")
	var mark := delta_log.size()
	await create_timer(0.7).timeout
	var after := delta_log.size()
	check(after == mark, "no delta is emitted after per-request cancel")
	var stats: Dictionary = await _fetch_stats()
	var entry: Dictionary = stats.get("stream-cancel", {})
	check(bool(entry.get("aborted", false)) or bool(entry.get("closed_by_client", false)),
		"cancel closes the HTTP connection: " + str(entry))
	if completions.has("cancel"):
		check(str(completions["cancel"].get("error", "")) == "CANCELLED",
			"cancel reports CANCELLED instead of a late result")
	check(delta_log.size() >= before, "cancel keeps already delivered deltas")


func _check_late_result_after_stop() -> void:
	_stream("late", "stream-late")
	check(await _wait_first_delta("late"), "late stream starts")
	executor.stop()
	var delta_mark := delta_log.size()
	var completion_mark := completions.size()
	await create_timer(1.0).timeout
	check(delta_log.size() == delta_mark, "no delta is forwarded after executor stop")
	check(completions.size() == completion_mark and not completions.has("late"),
		"late result after disconnect is not delivered upward")
	var stats: Dictionary = await _fetch_stats()
	var entry: Dictionary = stats.get("stream-late", {})
	check(bool(entry.get("aborted", false)) or bool(entry.get("closed_by_client", false)),
		"teardown closes the in-flight HTTP connection: " + str(entry))
	executor.start()


func _check_non_stream_and_vlm() -> void:
	var plain_config: Dictionary = settings.get_config("text-purpose")
	plain_config.merge({"enabled":true, "provider":"OpenAI 兼容", "base_url":base + "/v1",
		"api_key":"SYNTHETIC_KEY", "model":"plain-model", "model_kind":"llm", "params":{},
		"model_capabilities":{"can_use_json":true, "can_enable_thinking":false}}, true)
	check(bool(settings.save("text-purpose", plain_config).get("ok", false)), "plain config saves")
	executor.submit({"request_id":"plain", "type":"text-purpose", "model_kind":"llm",
		"prompt":"offline plain", "params":{}, "use_json":false, "enable_thinking":false})
	var plain := await _wait_completion("plain")
	check(str(plain.get("content", "")) == '{"answer":"ok"}', "non-stream text path still works")
	check(not deltas.has("plain"), "non-stream path emits no stream_delta")
	var vision: Dictionary = settings.copy_config(plain_config, "vision-purpose")
	vision.merge({"enabled":true, "model":"vision-model",
		"model_capabilities":{"can_use_json":false, "can_enable_thinking":false}}, true)
	check(bool(settings.save("vision-purpose", vision).get("ok", false)), "vision config saves")
	var image := Image.create(2, 2, false, Image.FORMAT_RGB8)
	image.fill(Color("66ccff"))
	executor.submit({"request_id":"vlm", "type":"vision-purpose", "model_kind":"vlm",
		"prompt":"offline image", "params":{}, "use_json":false, "enable_thinking":false,
		"image_base64":"data:image/png;base64," + Marshalls.raw_to_base64(image.save_png_to_buffer())})
	var vlm := await _wait_completion("vlm")
	check(str(vlm.get("content", "")) == '{"answer":"ok"}', "VLM path still works")
	check(not deltas.has("vlm"), "VLM path emits no stream_delta")
	var provider: Dictionary = await _fetch_provider_stats()
	var plain_call := _provider_call(provider, "plain-model")
	check(plain_call.get("stream") == false, "non-stream request stays non-streaming")
	var vlm_call := _provider_call(provider, "vision-model")
	var content: Variant = vlm_call.get("messages", [{}])[0].get("content", [])
	check(content is Array and content.size() == 2
		and str(content[1].get("image_url", {}).get("url", "")).begins_with("data:image/png;base64,"),
		"VLM request carries the image part")


func _provider_call(stats: Dictionary, model: String) -> Dictionary:
	for call in stats.get("calls", []):
		if str(call.get("model", "")) == model:
			return call
	return {}


func _sse_stat(model: String) -> Dictionary:
	var stats: Dictionary = await _fetch_stats()
	return stats.get(model, {})


func _fetch_stats() -> Dictionary:
	var response: Dictionary = await http.send(base + "/sse-stats", HTTPClient.METHOD_GET)
	if response.get("ok") is bool and response.ok and response.get("data") is Dictionary:
		return response.data
	return {}


func _fetch_provider_stats() -> Dictionary:
	var provider: Dictionary = await http.send(base + "/provider-stats", HTTPClient.METHOD_GET)
	return provider.get("data", {}) if provider.get("ok") is bool and provider.ok else {}


func _sse_probe(logger: RefCounted) -> Node:
	var sse = preload("res://src/network/sse_request.gd").new(logger)
	sse._active = true
	sse._response_status = 200
	sse._trace_id = "req_0123456789abcdef"
	return sse


func _check_sse_failures() -> void:
	for scenario in ["http", "json", "error", "object_error", "missing_end", "tail", "disconnect"]:
		var logger := RecordingLogger.new()
		var sse := _sse_probe(logger)
		match scenario:
			"http": sse._accept_status(503)
			"json": sse._consume("data: {broken}\n\n".to_utf8_buffer())
			"error": sse._consume("event: error\ndata: {}\n\n".to_utf8_buffer())
			"object_error": sse._consume('data: {"error":{"message":"private input"}}\n\n'.to_utf8_buffer())
			"missing_end": sse._end_stream(true)
			"tail":
				sse._normal_end = true
				sse._consume("data: {".to_utf8_buffer())
				sse._end_stream(true)
			"disconnect": sse._end_stream(false)
		check(not sse._result.ok, "SSE rejects " + scenario)
		check(logger.entries.size() == 1, "one primary SSE failure log: " + scenario)
		check(not sse._result.detail.is_empty() and sse._result.trace_id == sse._trace_id,
			"SSE failure preserves reason and trace: " + scenario)
		check(logger.entries[0].fields.status == sse._result.status, "SSE log preserves HTTP status")
		check(not JSON.stringify(logger.entries).contains("private input"), "SSE error excludes model content")
		sse.free()


func _check_sse_terminal_events() -> void:
	var logger := RecordingLogger.new()
	var sse := _sse_probe(logger)
	sse._consume(": heartbeat\n\ndata: \n\n".to_utf8_buffer())
	check(sse._active and logger.entries.is_empty(), "heartbeat and empty event keep stream open")
	sse._consume('data: {"delta":"hi"}\r\n\r\ndata: [DONE]\r\n\r\n'.to_utf8_buffer())
	check(sse._result.ok and sse._result.content == "hi", "CRLF deltas and DONE complete normally")
	sse.free()
	sse = _sse_probe(logger)
	sse._consume('data: {"choices":[{"delta":{},"finish_reason":"stop"}]}\n\n'.to_utf8_buffer())
	sse._end_stream(true)
	check(sse._result.ok, "terminal choice permits clean HTTP end without DONE")
	sse.free()
	sse = _sse_probe(logger)
	sse.cancel()
	check(sse._result.code == "CANCELLED" and logger.entries[-1].level != "ERROR",
		"normal cancellation is not a program error")
	sse.free()
