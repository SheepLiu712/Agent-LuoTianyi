extends Node
## 执行客户端模型 HTTP/SSE 请求，限制并发并缓存近期结果供 request_id 幂等重放。

signal model_request_completed(response: Dictionary)
signal stream_delta_received(response: Dictionary)

const ClientLog = preload("res://src/logging/client_log.gd")
const ModuleLogger = preload("res://src/logging/module_logger.gd")
const TEST_PROMPT := "Reply with a JSON object containing ok=true."
const MAX_ACTIVE_REQUESTS := 8
const DEFAULT_MAX_TOKENS := 4096
const DEFAULT_TEMPERATURE := 0.7
const DEFAULT_TOP_P := 0.9
const ModelSettingsController = preload("res://src/session/model_settings_controller.gd")
const Defaults = preload("res://src/network/network_defaults.gd")
const ServerAddress = preload("res://src/domain/server_address.gd")
const Attachment = preload("res://src/media/image_attachment.gd")
const Http = preload("res://src/network/json_request.gd")
const Sse = preload("res://src/network/sse_request.gd")
## 只缓存近期已完成的请求，避免长时间会话把全部模型正文留在内存里。
## 在途请求用空字典占位，独立于该上限，不会被淘汰。
const MAX_COMPLETED_RESULTS := 256
const CODE_CANCELLED := "CANCELLED"
const CODE_INVALID_INPUT := "INVALID_INPUT"
const CODE_INVALID_JSON := "INVALID_JSON"
const CODE_INVALID_RESPONSE := "INVALID_RESPONSE"
const CODE_MODEL_BUSY := "MODEL_BUSY"
const CODE_MODEL_CAPABILITY_MISMATCH := "MODEL_CAPABILITY_MISMATCH"
const CODE_MODEL_DISABLED := "MODEL_DISABLED"
const CODE_MODEL_KIND_MISMATCH := "MODEL_KIND_MISMATCH"
const CODE_OK := "OK"

var _settings: ModelSettingsController
var _logger: ClientLog
var _timeout: float
var _generation := 0
var _is_active := false
var _requests: Array[Node] = []
var _results: Dictionary[String, Dictionary] = {}
var _result_order: Array[String] = []
var _active_requests: Dictionary[String, Node] = {}
var _completed_count := 0


func _init(
	settings: ModelSettingsController, logger: ClientLog, timeout: float = Defaults.MODEL_TIMEOUT_SECONDS
) -> void:
	_settings = settings
	_logger = logger
	_timeout = timeout


func _exit_tree() -> void:
	stop()


func start() -> void:
	stop()
	_is_active = true


func stop() -> void:
	_is_active = false
	_generation += 1
	for request in _requests.duplicate():
		request.cancel()
	_active_requests.clear()
	_results.clear()
	_result_order.clear()
	_completed_count = 0


func get_enabled_types() -> Array[String]:
	return _settings.get_enabled_types()


func submit_async(payload: Dictionary) -> void:
	var id: Variant = payload.get("request_id")
	if not _is_active or not id is String or id.is_empty():
		return
	if _results.has(id):
		if not _results[id].is_empty():
			model_request_completed.emit(_results[id].duplicate(true))
		return
	_results[id] = {}
	var generation := _generation
	var result := await _execute_async(payload.duplicate(true), _settings.get_config(str(payload.get("type", ""))))
	if generation != _generation or not _is_active or not is_inside_tree():
		return
	var response := {"request_id": id}
	if result.get("ok"):
		response.merge({"content": result.get("content"), "usage": result.get("usage", {})})
		if result.has("sequence"):
			response["sequence"] = int(result.get("sequence"))
			response["done"] = true
	else:
		response["error"] = result.get("code")
		response["detail"] = str(result.get("detail", ""))
		response["status"] = int(result.get("status", 0))
		response["trace_id"] = str(result.get("trace_id", ""))
	_results[id] = response
	if id not in _result_order:
		_result_order.append(id)
		_completed_count += 1
	_trim_results()
	model_request_completed.emit(response.duplicate(true))


func test_config_async(type_id: String, config: Dictionary) -> Dictionary:
	var snapshot := config.duplicate(true)
	snapshot["enabled"] = true
	var generation := _generation
	var result := await _execute_async(_build_test_request(type_id, snapshot), snapshot)
	return (
		{"ok": false, "code": CODE_CANCELLED, "detail": "model test was cancelled"}
		if generation != _generation or not is_inside_tree()
		else {"ok": result.get("ok"), "code": result.get("code"), "detail": str(result.get("detail", ""))}
	)


func cancel(request_id: String) -> void:
	if _active_requests.has(request_id):
		_active_requests[request_id].cancel()


# 淘汰最旧的已完成结果；只保留少量近期结果用于同一 request_id 的幂等重放。
func _trim_results() -> void:
	while _completed_count > MAX_COMPLETED_RESULTS and not _result_order.is_empty():
		var oldest: String = _result_order.pop_front()
		if not _results.has(oldest) or _results[oldest].is_empty():
			continue
		_results.erase(oldest)
		_completed_count -= 1


func _execute_async(request: Dictionary, config: Dictionary) -> Dictionary:
	var valid := _validate_request(request, config)
	if not valid.get("ok"):
		return valid
	var should_use_json: bool = request.get("use_json", false)
	var should_enable_thinking: bool = request.get("enable_thinking", false)
	var checked := _validate_media(request, config, should_use_json, should_enable_thinking)
	if not checked.get("ok"):
		return checked
	var image: String = request.get("image_base64", "")
	var params: Dictionary = request.get("params", {}).duplicate(true)
	params.merge(config.get("params", {}), true)
	var is_streaming: bool = bool(request.get("stream", false) or params.get("stream", false))
	if _requests.size() >= MAX_ACTIVE_REQUESTS:
		return _failure(CODE_MODEL_BUSY)
	var body := _request_body(request, config, params, image, should_enable_thinking, should_use_json, is_streaming)
	var request_id := str(request.get("request_id", ""))
	if is_streaming:
		return await _execute_stream_async(request_id, config, body)
	var http := Http.new(_timeout, Defaults.DEFAULT_MAX_BODY_BYTES, _logger)
	add_child(http)
	_requests.append(http)
	_active_requests[request_id] = http
	var generation := _generation
	var started := Time.get_ticks_msec()
	_log("sending", CODE_OK, str(request.get("type")), 0)
	var url := ServerAddress.normalize(config.get("base_url")) + "/chat/completions"
	var result: Dictionary = await (
		http
		. send_async(
			url,
			HTTPClient.METHOD_POST,
			body,
			["Authorization: Bearer " + config.get("api_key")],
		)
	)
	if _active_requests.get(request_id) == http:
		_active_requests.erase(request_id)
	_requests.erase(http)
	http.queue_free()
	if generation != _generation or not is_inside_tree():
		return _failure(CODE_CANCELLED)
	var answer := _parse(result, should_use_json)
	_log(
		"complete" if answer.get("ok") else "error",
		answer.get("code"),
		str(request.get("type")),
		Time.get_ticks_msec() - started,
		str(answer.get("detail", ""))
	)
	return answer


func _execute_stream_async(request_id: String, config: Dictionary, body: Dictionary) -> Dictionary:
	var sse := Sse.new(_logger)
	add_child(sse)
	_requests.append(sse)
	_active_requests[request_id] = sse
	var counter: Dictionary[String, int] = {"sequence": 0}
	var generation := _generation
	sse.delta_received.connect(
		func(piece: String) -> void:
			if generation != _generation or not _is_active or not is_inside_tree():
				return
			stream_delta_received.emit(
				{"request_id": request_id, "sequence": int(counter.get("sequence")), "delta": piece, "done": false}
			)
			counter["sequence"] = int(counter.get("sequence", 0)) + 1
	)
	body["stream_options"] = {"include_usage": true}
	var result: Dictionary = await sse.run_async(
		ServerAddress.normalize(config.get("base_url")) + "/chat/completions",
		JSON.stringify(body),
		PackedStringArray(
			[
				"Authorization: Bearer " + config.get("api_key"),
				"Content-Type: application/json",
				"Accept: text/event-stream"
			]
		),
		_timeout
	)
	_requests.erase(sse)
	if _active_requests.get(request_id) == sse:
		_active_requests.erase(request_id)
	sse.queue_free()
	if generation != _generation or not is_inside_tree():
		return _failure(CODE_CANCELLED)
	if result.get("ok"):
		result["sequence"] = int(counter.get("sequence"))
		result["done"] = true
	return result


func _parse(result: Dictionary, should_use_json: bool) -> Dictionary:
	if not result.get("ok", false):
		return _failure(str(result.get("code", CODE_INVALID_RESPONSE)), str(result.get("detail", "")))
	var raw: Variant = result.get("data")
	if not raw is Dictionary:
		return _failure(CODE_INVALID_RESPONSE, "model data is not an object")
	var data: Dictionary = raw
	var choices: Variant = data.get("choices")
	if not choices is Array or choices.is_empty() or not choices[0] is Dictionary:
		return _failure(CODE_INVALID_RESPONSE, "choices[0] is missing")
	var first: Dictionary = choices[0]
	var message: Variant = first.get("message")
	if not message is Dictionary or not message.get("content") is String:
		return _failure(CODE_INVALID_RESPONSE, "choices[0].message.content is missing")
	var content: String = message.get("content", "")
	if should_use_json and JSON.new().parse(content) != OK:
		return _failure(CODE_INVALID_JSON, "model content is not valid JSON")
	return {"ok": true, "code": CODE_OK, "content": content, "usage": _response_usage(data)}


func _failure(code: String, detail: String = "") -> Dictionary:
	return {"ok": false, "code": code, "detail": detail}


func _log(phase: String, code: String, type_id: String, elapsed: int, detail: String = "") -> void:
	_logger.record_as(
		"business",
		"model_execution",
		{
			"operation": "model_execution",
			"outcome": "success" if code == CODE_OK else "failure",
			"phase": phase,
			"code": code,
			"model_type": type_id,
			"duration_ms": elapsed,
			"detail": detail,
			"level": ModuleLogger.LEVEL_INFO if code == CODE_OK else ModuleLogger.LEVEL_ERROR
		}
	)


func _validate_request(request: Dictionary, config: Dictionary) -> Dictionary:
	if not _is_active:
		return _failure(CODE_CANCELLED, "model executor is stopped")
	if config.is_empty() or config.get("enabled") != true:
		return _failure(CODE_MODEL_DISABLED, "model is disabled or has no config")
	var valid: Dictionary = _settings.validate(str(request.get("type", "")), config)
	if not valid.get("ok"):
		return _failure(valid.get("code"), str(valid.get("detail", "")))
	if request.get("model_kind") != config.get("model_kind"):
		return _failure(CODE_MODEL_KIND_MISMATCH, "request model_kind does not match config")
	if (
		not _valid_prompt(request)
		or not request.get("params", {}) is Dictionary
		or not request.get("use_json", false) is bool
		or not request.get("enable_thinking", false) is bool
	):
		return _failure(CODE_INVALID_INPUT, "prompt, params, use_json or enable_thinking has an invalid type")
	return {"ok": true}


func _valid_prompt(request: Dictionary) -> bool:
	if not request.has("messages"):
		return request.get("prompt") is String
	if request.has("prompt") or request.get("model_kind") != "llm" or request.has("image_base64"):
		return false
	var messages: Variant = request["messages"]
	if not messages is Array or messages.is_empty():
		return false
	for item: Variant in messages:
		if not item is Dictionary or item.size() != 2 or not item.get("content") is String:
			return false
		if item.get("role") not in ["system", "user", "assistant"]:
			return false
	return true


func _validate_media(
	request: Dictionary, config: Dictionary, should_use_json: bool, should_enable_thinking: bool
) -> Dictionary:
	var raw_caps: Variant = config.get("model_capabilities")
	var caps: Dictionary = raw_caps if raw_caps is Dictionary else {}
	if (
		(should_use_json and not bool(caps.get("can_use_json", false)))
		or (should_enable_thinking and not bool(caps.get("can_enable_thinking", false)))
	):
		return _failure(CODE_MODEL_CAPABILITY_MISMATCH, "model does not support requested JSON or thinking mode")
	var image: Variant = request.get("image_base64", "")
	if not image is String or (not image.is_empty() and config.get("model_kind") != "vlm"):
		return _failure(CODE_MODEL_KIND_MISMATCH, "image input requires a VLM model")
	if not image.is_empty():
		var image_check: Dictionary = Attachment.parse_data_uri(image)
		if not image_check.get("ok"):
			return _failure(image_check.get("code"), str(image_check.get("detail", "image attachment is invalid")))
	return {"ok": true}


func _request_body(
	request: Dictionary,
	config: Dictionary,
	params: Dictionary,
	image: String,
	should_enable_thinking: bool,
	should_use_json: bool,
	is_streaming: bool = false
) -> Dictionary:
	var body := {"max_tokens": DEFAULT_MAX_TOKENS, "temperature": DEFAULT_TEMPERATURE, "top_p": DEFAULT_TOP_P}
	body.merge(params, true)
	body["model"] = config.get("model")
	body["stream"] = is_streaming
	if request.has("messages"):
		body["messages"] = request["messages"]
		body["enable_thinking"] = should_enable_thinking
	else:
		body["messages"] = _build_messages(str(request.get("prompt", "")), image)
	if should_enable_thinking:
		body["enable_thinking"] = true
	if should_use_json:
		body["response_format"] = {"type": "json_object"}
	return body


func _response_usage(data: Dictionary) -> Dictionary:
	var usage := {}
	if data.get("usage", {}) is Dictionary:
		for key in ["prompt_tokens", "completion_tokens", "total_tokens"]:
			var value: Variant = data.get("usage", {}).get(key)
			if (value is float or value is int) and is_finite(float(value)) and value >= 0:
				usage[key] = int(value)
	return usage


func _build_messages(prompt: String, image: String) -> Array[Dictionary]:
	if image.is_empty():
		return [{"role": "system", "content": prompt}]
	return [
		{
			"role": "user",
			"content":
			[
				{"type": "text", "text": prompt},
				{"type": "image_url", "image_url": {"url": image, "detail": "auto"}},
			]
		}
	]


func _build_test_request(type_id: String, config: Dictionary) -> Dictionary:
	var raw_caps: Variant = config.get("model_capabilities")
	var caps: Dictionary = raw_caps if raw_caps is Dictionary else {}
	return {
		"type": type_id,
		"model_kind": config.get("model_kind", ""),
		"prompt": TEST_PROMPT,
		"params": {},
		"use_json": bool(caps.get("can_use_json", false)),
		"enable_thinking": false,
	}
