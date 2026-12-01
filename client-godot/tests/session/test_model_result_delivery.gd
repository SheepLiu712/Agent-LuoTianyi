extends SceneTree
## 模型结果的发送方式：服务端收到 llm_response 不回 server_ack
## （server/src/adapter/websocket/chat/adapter.py:213-216），连接断开时 clear_user 让该连接挂起的
## 模型请求失败（client_model_executor.py:67-78），所以结果直接发送、不进可靠发送队列，断线时丢弃。
## 真实的 WebSocketTransport 连到本机回环 WebSocket 夹具，夹具按服务端的握手顺序应答。

const Session = preload("res://src/session/chat_session.gd")
const Transport = preload("res://src/network/websocket_transport.gd")

const FRAGMENTS := 200

var failures: Array[String] = []
var now_ms := 0
var logger: RecordingLogger


class QuietMedia extends Node:
	signal playback_finished(id: String, code: String)
	signal message_audio_changed(id: String, state: Dictionary)
	signal mouth_changed(value: float)
	signal state_changed(state: Dictionary)
	func reset() -> void: pass
	func set_scope(_server: String, _username: String) -> Error: return OK
	func get_message_audio(_id: String) -> Dictionary: return {}


class InstantPersistence extends RefCounted:
	func save_local(_message: Dictionary, _entry: Dictionary = {}) -> Dictionary:
		return {"ok": true, "code": "OK", "data": {}}
	func update_local(_id: String, _patch: Dictionary) -> Dictionary:
		return {"ok": true, "code": "OK", "data": {}}
	func delete_local(_id: String) -> Dictionary:
		return {"ok": true, "code": "OK", "data": {}}
	func unsaved_count() -> int:
		return 0


class RecordingLogger extends RefCounted:
	var entries: Array[Dictionary] = []
	func record_as(category: String, event: String, fields: Dictionary = {}) -> Error:
		entries.append({"category": category, "event": event, "fields": fields.duplicate(true)})
		return OK


class FakeModels extends Node:
	signal completed(response: Dictionary)
	signal stream_delta(response: Dictionary)
	func start() -> void: pass
	func stop() -> void: pass
	func submit(_payload: Dictionary) -> void: pass
	func cancel(_request_id: String) -> void: pass
	func enabled_types() -> Array: return []


## 只实现本测试需要的服务端行为：user_auth → auth_ok → chat.ready；不对 llm_response 回 ACK。
class LoopbackServer extends Node:
	var tcp := TCPServer.new()
	var peer: WebSocketPeer
	var received: Array[Dictionary] = []
	var connections := 0

	func listen() -> int:
		return tcp.get_local_port() if tcp.listen(0, "127.0.0.1") == OK else -1

	func count(type: String) -> int:
		return received.filter(func(event): return event.get("type") == type).size()

	func drop() -> void:
		if peer != null:
			peer.close(1001, "loopback drop")

	func _process(_delta: float) -> void:
		if tcp.is_connection_available():
			peer = WebSocketPeer.new()
			peer.max_queued_packets = 1024
			peer.accept_stream(tcp.take_connection())
			connections += 1
		if peer == null:
			return
		peer.poll()
		while peer.get_available_packet_count() > 0:
			var event: Variant = JSON.parse_string(peer.get_packet().get_string_from_utf8())
			if event is Dictionary:
				_answer(event)

	func _answer(event: Dictionary) -> void:
		received.append(event)
		if event.type == "user_auth":
			_send({"type": "auth_ok", "payload": {}})
			_send({"type": "chat.ready", "payload": {"character_id": "luotianyi",
				"interaction_id": "loopback-%d" % connections, "schema_version": 1}})

	func _send(event: Dictionary) -> void:
		peer.send_text(JSON.stringify(event))

	func _exit_tree() -> void:
		tcp.stop()


func _initialize() -> void:
	_run.call_deferred()


func _run() -> void:
	var server := LoopbackServer.new()
	root.add_child(server)
	var port := server.listen()
	_check(port > 0, "loopback WebSocket fixture listens")
	if port > 0:
		await _case_results_bypass_reliable_outbox(server, port)
	server.queue_free()
	await process_frame
	print("Model result delivery: ", "PASS" if failures.is_empty() else "FAIL")
	quit(0 if failures.is_empty() else 1)


func _check(condition: bool, label: String) -> void:
	if not condition:
		failures.append(label)
		print("FAIL: ", label)


func _until(predicate: Callable, timeout_ms: int = 3000) -> bool:
	var deadline := Time.get_ticks_msec() + timeout_ms
	while not predicate.call() and Time.get_ticks_msec() < deadline:
		await process_frame
	return predicate.call()


func _case_results_bypass_reliable_outbox(server: LoopbackServer, port: int) -> void:
	logger = RecordingLogger.new()
	var transport: Node = Transport.new(func(): return now_ms, logger)
	var models := FakeModels.new()
	var session: Node = Session.new(transport, null, QuietMedia.new(), null, null, null, models, InstantPersistence.new())
	root.add_child(session)
	var login := {"server": "http://127.0.0.1:%d" % port, "username": "loopback", "message_token": "message-test"}
	_check(transport.start(login) == OK, "transport starts against the loopback fixture")
	_check(await _until(func(): return session.get_state().phase == "ready"), "chat.ready makes the session ready")
	var outbox: Dictionary = transport._outbox._pending
	# 客户端模型流式输出超过 128 个分片（可靠发送队列的上限）。
	for sequence in FRAGMENTS:
		models.stream_delta.emit({"request_id": "req-1", "sequence": sequence, "delta": "字", "done": false})
	models.completed.emit({"request_id": "req-1", "content": "完整回复"})
	_check(outbox.is_empty(), "200 stream fragments and the final result leave the reliable outbox empty")
	var id: String = session.send_text("模型输出期间发的消息")
	_check(not id.is_empty(), "user text is accepted while the model is streaming")
	_check(await _until(func(): return outbox.size() == 1), "user text enters the reliable outbox")
	_check(outbox.values().all(func(entry): return entry.packet.type == "user_text"), "only the user text waits for server_ack")
	_check(await _until(func(): return server.count("llm_response") == FRAGMENTS + 1), "every fragment and the final result reach the server")
	_check(await _until(func(): return server.count("user_text") == 1), "user text reaches the server")
	await _check_disconnected_result_dropped(server, transport, models, outbox)
	session.queue_free()
	await process_frame


func _check_disconnected_result_dropped(server: LoopbackServer, transport: Node, models: FakeModels, outbox: Dictionary) -> void:
	server.drop()
	_check(await _until(func(): return transport.get_state().phase == "reconnecting"), "server close puts the transport into reconnecting")
	models.completed.emit({"request_id": "req-2", "content": "断线时完成的回复"})
	models.stream_delta.emit({"request_id": "req-2", "sequence": 0, "delta": "断", "done": false})
	_check(not outbox.values().any(func(entry): return entry.packet.type == "llm_response"), "results produced while disconnected are not queued")
	var dropped := logger.entries.filter(func(entry): return entry.event == "network_ws" \
		and entry.fields.get("method") == "llm_response" and entry.fields.get("code") == "DISCONNECTED")
	_check(dropped.size() == 2 and dropped.all(func(entry): return entry.fields.get("level") == "DEBUG"),
		"each result dropped while disconnected writes one DEBUG log")
	now_ms += 30000
	_check(await _until(func(): return server.connections == 2 and transport.get_state().phase == "ready"), "transport reconnects")
	_check(await _until(func(): return server.count("user_text") >= 2), "queued user text is resent after reconnect")
	_check(server.received.all(func(event): return event.type != "llm_response" or event.payload.request_id == "req-1"),
		"results produced while disconnected are never sent after reconnect")
