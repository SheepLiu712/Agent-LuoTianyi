extends "res://tests/support/test_harness.gd"

const Executor = preload("res://src/session/model_executor.gd")
const Chat = preload("res://src/session/chat_session.gd")
const Log = preload("res://src/logging/client_log.gd")
const TransportFake = preload("res://tests/support/fake_transport.gd")


class FakeSettings:
	extends "res://src/session/model_settings_controller.gd"
	var endpoint: String = ""

	func _init() -> void:
		pass

	func get_config(_type_id: String) -> Dictionary:
		return {"enabled": true, "base_url": endpoint, "api_key": "fixture", "model": "fixture",
			"model_kind": "llm", "params": {}}

	func validate(_type_id: String, _config: Dictionary) -> Dictionary:
		return {"ok": true}

	func get_enabled_types() -> Array[String]:
		return ["test"]

	func stop() -> void:
		pass


class LocalSse:
	extends Node
	var server: TCPServer = TCPServer.new()
	var connections: Array[Dictionary] = []
	var release_tail: bool = false
	var split_count: int = 0
	var received_body: Dictionary = {}

	func _process(_delta: float) -> void:
		while server.is_connection_available():
			connections.append({"peer": server.take_connection(), "request": "", "step": 0})
		for connection: Dictionary in connections:
			_tick(connection)

	func _tick(connection: Dictionary) -> void:
		var peer: StreamPeerTCP = connection.get("peer")
		peer.poll()
		if peer.get_status() != StreamPeerTCP.STATUS_CONNECTED:
			return
		if peer.get_available_bytes() > 0:
			var received: Array[Variant] = peer.get_data(peer.get_available_bytes())
			connection["request"] = str(connection.get("request", "")) + received[1].get_string_from_utf8()
		var request: String = str(connection.get("request", ""))
		if not request.contains("\r\n\r\n"):
			return
		if not connection.has("chunks"):
			var body: Variant = JSON.parse_string(request.get_slice("\r\n\r\n", 1))
			if not body is Dictionary:
				return
			received_body = body
			connection["chunks"] = _chunks()
		var chunks: Array[PackedByteArray] = connection.get("chunks", [])
		var step: int = int(connection.get("step", 0))
		if step >= chunks.size() or (request.contains("hold") and step >= 4 and not release_tail):
			return
		peer.put_data(chunks[step])
		connection["step"] = step + 1

	func _chunks() -> Array[PackedByteArray]:
		var first: PackedByteArray = 'data: {"choices":[{"delta":{"content":"你好🌟"}}]}\n\n'.to_utf8_buffer()
		var tail: PackedByteArray = ('data: {"choices":[{"delta":{"content":"尾"}}]}\n\n'
			+ 'data: {"choices":[],"usage":{"total_tokens":4}}\n\n'
			+ 'data: [DONE]\n\n').to_utf8_buffer()
		var header: String = "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n"
		header += "Content-Length: %d\r\nConnection: close\r\n\r\n" % (first.size() + tail.size())
		var marker: int = first.find(228)
		split_count += 1
		return [header.to_utf8_buffer(), first.slice(0, marker + 1),
			first.slice(marker + 1, marker + 2), first.slice(marker + 2), tail]

	func shutdown() -> void:
		server.stop()
		for connection: Dictionary in connections:
			var peer: StreamPeerTCP = connection.get("peer")
			peer.disconnect_from_host()
		connections.clear()


func _run_all() -> void:
	var logger: Log = Log.new("user://logs-test")
	var source: LocalSse = LocalSse.new()
	_eq(source.server.listen(0, "127.0.0.1"), OK, "loopback SSE listener")
	var settings: FakeSettings = FakeSettings.new()
	settings.endpoint = "http://127.0.0.1:%d" % source.server.get_local_port()
	var executor: Executor = Executor.new(settings, logger, 3.0)
	var transport: TransportFake = TransportFake.new()
	var chat: Chat = Chat.new(transport, logger, null, null, null, null, executor)
	root.add_child(source)
	root.add_child(settings)
	root.add_child(chat)
	await _frames(1)
	chat.start({"server": "http://127.0.0.1", "username": "test", "user_id": "fixture-id"})
	transport.accept_connection()
	transport.push_event("llm_request", _request("normal", "normal"))
	await _wait_for(func() -> bool: return _responses(transport, "normal").size() == 3, "stream done")
	_assert_stream(_responses(transport, "normal"))
	var request := _request("messages", "")
	request.erase("prompt")
	request["messages"] = [{"role": "system", "content": "persona"}, {"role": "system", "content": "context"}]
	transport.push_event("llm_request", request)
	await _wait_for(func() -> bool: return _responses(transport, "messages").size() == 3, "messages done")
	_eq(source.received_body.get("messages"), request["messages"], "keep ordered messages")
	_assert_stream(_responses(transport, "messages"), "messages")
	await _cancel_and_stop(transport, executor, source)
	await _frames(3)
	_eq(executor.get_child_count(), 0, "no residual HTTP/SSE nodes")
	_eq(executor._requests.size(), 0, "request list drained")
	_eq(executor._active_requests.size(), 0, "active request map drained")
	_check(source.split_count >= 4, "all requests reached loopback scripted source")
	chat.stop()
	chat.queue_free()
	settings.queue_free()
	source.shutdown()
	source.queue_free()
	await _frames(3)
	_eq(root.get_child_count(), 0, "all test nodes freed")
	logger.finish()


func _request(request_id: String, prompt: String) -> Dictionary:
	return {"request_id": request_id, "type": "test", "model_kind": "llm",
		"prompt": prompt, "stream": true, "params": {}}


func _responses(transport: TransportFake, request_id: String) -> Array[Dictionary]:
	var responses: Array[Dictionary] = []
	for entry: Dictionary in transport.sent:
		var payload: Dictionary = entry.get("payload", {})
		if entry.get("type", "") == "llm_response" and payload.get("request_id", "") == request_id:
			responses.append(payload)
	return responses


func _assert_stream(responses: Array[Dictionary], id: String = "normal") -> void:
	_eq(responses.size(), 3, "two deltas followed by done")
	if responses.size() != 3:
		return
	_eq(responses[0], {"request_id": id, "sequence": 0, "delta": "你好🌟", "done": false},
		"UTF-8 bytes split across writes survive intact")
	_eq(responses[1], {"request_id": id, "sequence": 1, "delta": "尾", "done": false}, "second delta")
	_eq(responses[2].get("sequence", -1), 2, "terminal sequence follows deltas")
	_eq(responses[2].get("done", false), true, "terminal done")
	_eq(responses[2].get("content", ""), "你好🌟尾", "complete content")
	var usage: Dictionary = responses[2].get("usage", {})
	_eq(int(usage.get("total_tokens", -1)), 4, "usage-only frame retained")


func _cancel_and_stop(transport: TransportFake, executor: Executor, source: LocalSse) -> void:
	transport.push_event("llm_request", _request("cancelled", "hold cancellation"))
	transport.push_event("llm_request", _request("survivor", "normal survivor"))
	await _wait_for(func() -> bool: return _responses(transport, "cancelled").size() == 1, "first cancel delta")
	transport.push_event("llm_cancel", {"request_id": "cancelled"})
	source.release_tail = true
	await _wait_for(func() -> bool: return _responses(transport, "survivor").size() == 3, "other request survives")
	await _frames(3)
	var cancelled: Array[Dictionary] = _responses(transport, "cancelled")
	_eq(cancelled.size(), 2, "cancelled request emits one delta and one cancellation")
	if cancelled.size() == 2:
		_eq(cancelled[1].get("error", ""), "CANCELLED", "per-request cancellation terminal")
		_check(not cancelled[1].has("content"), "late successful content discarded")
	source.release_tail = false
	transport.push_event("llm_request", _request("stopped", "hold stop"))
	await _wait_for(func() -> bool: return _responses(transport, "stopped").size() == 1, "first stop delta")
	executor.stop()
	source.release_tail = true
	await _frames(6)
	_eq(_responses(transport, "stopped").size(), 1, "stopped generation drops terminal and late deltas")
	_eq(_responses(transport, "cancelled").size(), 2, "late SSE tail does not revive cancelled request")


func _wait_for(predicate: Callable, detail: String) -> void:
	var deadline: int = Time.get_ticks_msec() + 4000
	while not bool(predicate.call()) and Time.get_ticks_msec() < deadline:
		await process_frame
	_check(bool(predicate.call()), "timeout waiting for " + detail)
