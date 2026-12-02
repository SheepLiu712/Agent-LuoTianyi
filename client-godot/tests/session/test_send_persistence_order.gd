extends SceneTree
## 发送顺序：本地尾部必须先提交成功，网络帧才允许发出。

const Session = preload("res://src/session/chat_session.gd")

var failures: Array[String] = []
var order: Array = []


class QuietMedia extends Node:
	signal playback_finished(id: String, code: String)
	signal message_audio_changed(id: String, state: Dictionary)
	signal mouth_changed(value: float)
	signal state_changed(state: Dictionary)
	func reset() -> void: pass
	func set_scope(_server: String, _username: String) -> Error: return OK
	func append_reply_audio(_id: String, _audio: String, _final: bool, _error: bool, _ephemeral: bool,
			_detail: String = "") -> void: pass
	func get_message_audio(_id: String) -> Dictionary: return {}
	func play_reply(_id: String) -> void: pass


class FakePersistence extends RefCounted:
	var order: Array
	var fail := false
	var save_delay_ms := 0
	var generated_wire := "wire-1"

	func _init(shared: Array) -> void:
		order = shared

	func save_local(_message: Dictionary, _entry: Dictionary = {}) -> Dictionary:
		if save_delay_ms > 0:
			await Engine.get_main_loop().create_timer(save_delay_ms / 1000.0).timeout
		else:
			await Engine.get_main_loop().process_frame
		order.append("save_local")
		return {"ok": not fail, "code": "OK" if not fail else "CACHE_SQL_FAILED", "data": {}}

	func update_local(_id: String, _patch: Dictionary) -> Dictionary:
		order.append("update_local")
		return {"ok": true, "code": "OK", "data": {}}

	func delete_local(_id: String) -> Dictionary:
		order.append("delete_local")
		return {"ok": true, "code": "OK", "data": {}}

	func unsaved_count() -> int:
		return 0


class FakeTransport extends Node:
	signal state_changed(state: Dictionary)
	signal delivery_changed(wire_id: String, status: String, code: String)
	signal receipt_received(receipt: Dictionary)
	signal event_received(event: Dictionary)
	signal system_error(code: String)
	var order: Array
	var sent: Array = []

	func _init(shared: Array) -> void:
		order = shared

	func send_event(event_type: String, payload: Dictionary, _reliable: bool = true, _idempotent: bool = false,
			_client_msg_id: String = "") -> String:
		order.append("send")
		sent.append([event_type, payload])
		return "wire-1"

	func get_state() -> Dictionary: return {"phase": "ready", "code": ""}
	func start(_session: Dictionary) -> Error:
		state_changed.emit({"phase": "ready", "code": ""})
		return OK
	func stop() -> void: pass


class EpochHistory extends Node:
	signal page_received(messages: Array[Dictionary])
	signal older_page_received(messages: Array[Dictionary])
	signal local_history_loaded(messages: Array[Dictionary])
	signal send_boundary_released
	signal state_changed(state: Dictionary)
	func get_state() -> Dictionary: return {"phase": "complete", "code": "", "count": 0, "incomplete": false}
	var epoch := "epoch-a"
	func get_history_epoch() -> String: return epoch
	func start(_session: Dictionary) -> Error: return OK
	func stop() -> void: pass


## 发送走真实的可靠发送队列（ReliableOutbox），服务端回包以 JSON 文本送进来、经 JSON.parse_string 解析后
## 按 WebSocketTransport._dispatch_event 的方式交给 acknowledge。
class OutboxTransport extends Node:
	const Outbox = preload("res://src/network/reliable_outbox.gd")
	signal state_changed(state: Dictionary)
	signal delivery_changed(wire_id: String, status: String, code: String)
	signal receipt_received(wire_id: String, receipt: Dictionary)
	signal event_received(event: Dictionary)
	signal system_error(code: String)
	var outbox := Outbox.new()
	var sent: Array[Dictionary] = []

	func _init() -> void:
		outbox.delivery_changed.connect(func(id, status, code): delivery_changed.emit(id, status, code))
		outbox.receipt_received.connect(func(id, receipt): receipt_received.emit(id, receipt))

	func send_event(event_type: String, payload: Dictionary, durable: bool = true, parallel: bool = false,
			client_msg_id: String = "") -> String:
		var id: String = outbox.enqueue(event_type, payload, durable, 0, parallel, client_msg_id)
		sent.append_array(outbox.take_ready(0, true))
		return id

	func server_frame(text: String) -> void:
		var event: Variant = JSON.parse_string(text)
		if event is Dictionary and event.get("type") == "server_ack" and event.get("reply_to") is String:
			outbox.acknowledge(event.reply_to, event.payload, 0)

	func get_state() -> Dictionary: return {"phase": "ready", "code": ""}
	func start(_session: Dictionary) -> Error: return OK
	func stop() -> void: pass


## 历史同步的替身：resync() 时按服务端 /history/state 的新应答换到新版本（JSON 文本先经 JSON.parse_string）。
class ResyncHistory extends EpochHistory:
	signal history_epoch_changed(epoch: String, character_id: String)
	var resyncs := 0
	var next_state := ""

	func resync() -> void:
		resyncs += 1
		var state: Variant = JSON.parse_string(next_state)
		epoch = str(state.history_epoch)
		history_epoch_changed.emit(epoch, str(state.character_id))


func _initialize() -> void:
	run.call_deferred()


func run() -> void:
	await _case_save_before_send()
	await _case_failed_save_blocks_send()
	await _case_waiting_history_saves_then_sends()
	await _case_boundary_waits_for_commit()
	await _case_boundary_failure_blocks_send()
	await _case_send_carries_history_epoch()
	await _case_retry_uses_current_history_epoch()
	await _case_epoch_rejection_resyncs_history()
	print("Send persistence order: ", "PASS" if failures.is_empty() else "FAIL")
	quit(0 if failures.is_empty() else 1)


func check(ok: bool, label: String) -> void:
	if ok:
		return
	failures.append(label)
	print("FAIL: ", label)


func _session(waiting_history: bool = false) -> Dictionary:
	order.clear()
	var transport := FakeTransport.new(order)
	var persistence := FakePersistence.new(order)
	var history := EpochHistory.new()
	var session = Session.new(transport, preload("res://tests/support/recording_logger.gd").new(), QuietMedia.new(), history, null, null, null, persistence)
	root.add_child(session)
	if waiting_history:
		check(session.start({"server": "http://127.0.0.1", "username": "test"}) == OK, "session starts with history pending")
	else:
		transport.state_changed.emit({"phase": "ready", "code": ""})
	return {"session": session, "transport": transport, "persistence": persistence, "history": history}


func _until(predicate: Callable, timeout_ms: int = 2000) -> bool:
	var deadline := Time.get_ticks_msec() + timeout_ms
	while not predicate.call() and Time.get_ticks_msec() < deadline:
		await process_frame
	return predicate.call()


func _case_save_before_send() -> void:
	var context := _session()
	var id: String = context.session.send_text("hello")
	check(not id.is_empty(), "send is accepted")
	check(context.transport.sent.is_empty(), "network frame waits for the database commit")
	check(await _until(func(): return context.transport.sent.size() == 1), "frame is sent after the commit")
	check(order.slice(0, 2) == ["save_local", "send"], "save_local happens before send")
	check(str(_message(context.session, id).status) == "sending", "wire accepted moves to sending")
	context.transport.delivery_changed.emit("wire-1", "sent", "")
	check(str(_message(context.session, id).status) == "sent", "ACK moves to sent")
	check(await _until(func(): return order.has("update_local")), "state transitions are persisted")
	context.session.queue_free()
	await process_frame


func _case_failed_save_blocks_send() -> void:
	var context := _session()
	context.persistence.fail = true
	var id: String = context.session.send_text("must not leave")
	check(await _until(func(): return str(_message(context.session, id).status) == "failed"), "failed commit marks the bubble failed")
	check(str(_message(context.session, id).code) == "CACHE_WRITE_FAILED", "failed commit is explicit")
	check(context.transport.sent.is_empty(), "failed commit never sends a frame")
	context.session.queue_free()
	await process_frame


func _case_waiting_history_saves_then_sends() -> void:
	var context := _session(true)
	var id: String = context.session.send_text("queued")
	check(await _until(func(): return order.has("save_local")), "queued message still persists first")
	check(context.transport.sent.is_empty(), "waiting history keeps the frame local")
	check(str(_message(context.session, id).status) == "waiting_history", "queued message reports waiting_history")
	context.history.send_boundary_released.emit()
	check(await _until(func(): return context.transport.sent.size() == 1), "boundary release sends the queued frame")
	check(str(_message(context.session, id).status) == "sending", "released message moves to sending")
	context.session.queue_free()
	await process_frame


## boundary 可能在 save_local 还在排队时到达；此时必须等提交完成再发。
func _case_boundary_waits_for_commit() -> void:
	var context := _session(true)
	context.persistence.save_delay_ms = 250
	var id: String = context.session.send_text("slow commit")
	check(not id.is_empty(), "slow commit is accepted")
	await process_frame
	context.history.send_boundary_released.emit()
	check(context.transport.sent.is_empty(), "boundary cannot overtake an in-flight commit")
	check(await _until(func(): return context.transport.sent.size() == 1), "slow commit eventually sends")
	check(order.slice(0, 2) == ["save_local", "send"], "slow commit still preserves save-before-send")
	check(str(_message(context.session, id).status) == "sending", "slow commit reaches sending")
	context.session.queue_free()
	await process_frame


## boundary 放行后保存失败：记录转为 failed，且网络帧永远不发出。
func _case_boundary_failure_blocks_send() -> void:
	var context := _session(true)
	context.persistence.save_delay_ms = 100
	context.persistence.fail = true
	var id: String = context.session.send_text("never send")
	await process_frame
	context.history.send_boundary_released.emit()
	check(await _until(func(): return str(_message(context.session, id).status) == "failed"),
		"boundary failure is reported")
	check(context.transport.sent.is_empty(), "failed boundary commit never sends")
	context.history.send_boundary_released.emit()
	await process_frame
	check(context.transport.sent.is_empty(), "repeated boundary release cannot resend a failed commit")
	context.session.queue_free()
	await process_frame


## 服务端 user_text/user_image 读取可选的 payload.history_epoch 作为 expected_epoch
## （server/src/adapter/websocket/chat/_history_admission.py:35）。
func _case_send_carries_history_epoch() -> void:
	order.clear()
	var transport := FakeTransport.new(order)
	var session = Session.new(transport, preload("res://tests/support/recording_logger.gd").new(), QuietMedia.new(), EpochHistory.new(), null, null, null, FakePersistence.new(order))
	root.add_child(session)
	transport.state_changed.emit({"phase": "ready", "code": ""})
	session.send_text("with epoch")
	var png := Image.create(2, 2, false, Image.FORMAT_RGB8).save_png_to_buffer()
	session.send_image(png, "image/png")
	check(await _until(func(): return transport.sent.size() == 2), "text and image are sent")
	check(transport.sent.all(func(sent): return sent[1].get("history_epoch") == "epoch-a"),
		"text and image carry the current history_epoch")
	session.queue_free()
	await process_frame


## 服务端以 HISTORY_EPOCH_MISMATCH 拒绝后（adapter.py:388-389），历史重新同步得到新版本；
## 手动重试必须带新版本，否则会被同一个旧版本一直拒绝。
func _case_retry_uses_current_history_epoch() -> void:
	order.clear()
	var transport := FakeTransport.new(order)
	var history := EpochHistory.new()
	var session = Session.new(transport, preload("res://tests/support/recording_logger.gd").new(), QuietMedia.new(), history, null, null, null, FakePersistence.new(order))
	root.add_child(session)
	transport.state_changed.emit({"phase": "ready", "code": ""})
	var id: String = session.send_text("retry with new epoch")
	check(await _until(func(): return transport.sent.size() == 1), "text is sent before the epoch changes")
	transport.delivery_changed.emit("wire-1", "failed", "HISTORY_EPOCH_MISMATCH")
	history.epoch = "epoch-b"
	check(await session.retry_message(id), "rejected text can be retried")
	check(transport.sent.size() == 2 and transport.sent[1][1].get("history_epoch") == "epoch-b",
		"retry carries the history_epoch current at send time")
	session.queue_free()
	await process_frame


## 服务端按 negative_ack_v1 拒收（adapter.py _receive_validated_event → _protocol_translate.reject）：
## server_ack 带 ok=false、code=HISTORY_EPOCH_MISMATCH、retryable=false。客户端要触发一次历史重新同步，
## 同步换到新版本后，手动重试带新版本发出；服务端按新版本接纳。
func _case_epoch_rejection_resyncs_history() -> void:
	order.clear()
	var transport := OutboxTransport.new()
	var history := ResyncHistory.new()
	history.next_state = '{"history_epoch": "epoch-b", "latest_index": 3, "user_id": "u-1", "character_id": "luotianyi"}'
	var session = Session.new(transport, preload("res://tests/support/recording_logger.gd").new(), QuietMedia.new(), history, null, null, null, FakePersistence.new(order))
	root.add_child(session)
	transport.state_changed.emit({"phase": "ready", "code": ""})
	var id: String = session.send_text("sent with a stale epoch")
	check(await _until(func(): return transport.sent.size() == 1), "stale text is sent")
	check(transport.sent[0].payload.get("history_epoch") == "epoch-a", "first attempt carries the stale epoch")
	transport.server_frame(JSON.stringify({"type": "server_ack", "reply_to": transport.sent[0].client_msg_id,
		"payload": {"received_event_type": "user_text", "code": "HISTORY_EPOCH_MISMATCH",
			"message": "历史已改变，请重新同步", "retryable": false, "ok": false}}))
	check(str(_message(session, id).status) == "failed" and str(_message(session, id).code) == "HISTORY_EPOCH_MISMATCH",
		"epoch rejection marks the text failed")
	check(history.resyncs == 1, "epoch rejection triggers one history resync")
	check(await session.retry_message(id), "rejected text can be retried after the resync")
	check(transport.sent.size() == 2 and transport.sent[1].payload.get("history_epoch") == "epoch-b",
		"retry after the resync carries the server's new epoch")
	transport.server_frame(JSON.stringify({"type": "server_ack", "reply_to": transport.sent[1].client_msg_id,
		"payload": {"ok": true, "received_event_type": "user_text"}}))
	check(str(_message(session, id).status) == "sent", "retry with the new epoch is accepted")
	check(history.resyncs == 1, "accepted retry does not resync again")
	session.queue_free()
	await process_frame


func _message(session: Node, id: String) -> Dictionary:
	for message in session.get_messages():
		if str(message.get("id", "")) == id:
			return message
	return {}
