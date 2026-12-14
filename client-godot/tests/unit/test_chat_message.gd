extends "res://tests/support/test_harness.gd"
## 验证不同来源的消息转换、身份对账、已读资格、投递状态与快照隔离。

const ChatMessage = preload("res://src/domain/chat_message.gd")
const DeliveryState = preload("res://src/domain/delivery_state.gd")


func _run_all() -> void:
	_test_local_and_receipt()
	_test_reply_and_confirmation()
	_test_history_and_restore()
	_test_local_restore()
	_test_reading()
	_test_delivery()
	_test_snapshots()


func _test_local_and_receipt() -> void:
	var message := ChatMessage.local(ChatMessage.Kind.TEXT, "hello")
	var id := message.identity.id
	_ne(id, "", "local send has an ID before any receipt")
	_check(message.identity.is_local(), "local primary key")
	_eq(message.identity.client_request_id, id, "local ID identifies the send request")
	_eq(message.role, ChatMessage.Role.USER, "own message")
	_eq(message.origin, ChatMessage.Origin.LOCAL, "local origin")
	_eq(message.delivery.status, "pending", "ready to queue")
	_eq(message.text, "hello", "text body")
	_check(message.timestamp is float and message.timestamp_ms > 0, "local timestamp has both forms")
	_check(message.stream_complete and not message.is_ephemeral, "local text is complete and persistent")
	message.identity.apply_receipt({"message_uuid": "confirmed", "client_request_id": id})
	_eq(message.identity.id, id, "ACK preserves the local bubble ID")
	_check(message.identity.matches("confirmed", ""), "lookup by server UUID")
	_check(message.identity.matches("", id), "lookup by request ID")
	_check(not message.identity.matches("", ""), "empty identifiers never match")
	_check(not message.to_dict().has("index"), "receipt alone does not make a history cursor")
	var image := ChatMessage.local(ChatMessage.Kind.IMAGE, "", true)
	_eq(image.delivery.status, "waiting_history", "image waits for initial sync")
	_eq(image.to_dict().get("type", ""), "image", "image bubble type")


func _test_reply_and_confirmation() -> void:
	var reply := ChatMessage.from_reply("r", {"text": "partial", "timestamp": 1700000000.5})
	_eq(reply.origin, ChatMessage.Origin.REALTIME, "WebSocket origin")
	_eq(reply.role, ChatMessage.Role.ASSISTANT, "assistant reply")
	_eq(reply.identity.server_uuid, "r", "server assigned reply ID")
	_eq(reply.delivery.status, "received", "incoming status")
	_check(not reply.stream_complete, "reply awaits tail")
	var bubble := reply.to_dict()
	_eq(bubble.get("origin", ""), "live", "existing UI spelling")
	var confirmed := ChatMessage.from_history({
		"uuid": "r", "source": "agent", "index": 2.0, "content": "confirmed", "timestamp": 1700000001,
		"media": [{"purpose": "assistant_tts", "available": true}],
	})
	confirmed.merge_into(bubble, false)
	_eq(bubble.get("text", ""), "confirmed", "committed body")
	_eq(bubble.get("stream_complete", true), false, "commit does not finish playback stream")
	var final := ChatMessage.from_reply("r", {"text": "final", "final": true}, bubble)
	_check(final.stream_complete and final.is_from_history(), "tail preserves confirmed origin")
	_eq(final.to_dict().get("history", false), true, "legacy history flag follows confirmation")
	_eq(final.server_index, 2, "tail preserves history index")
	_eq(final.media, confirmed.media, "tail preserves audio metadata")


func _test_history_and_restore() -> void:
	var medium := {"purpose": "user_audio", "duration_ms": 820, "mime_type": "audio/wav", "available": true}
	var context := {"history_epoch": "v1", "character_id": "agent", "user_id": "account"}
	var history := ChatMessage.from_history({
		"uuid": "audio", "source": "user", "type": "audio", "index": 12.0, "client_request_id": "req",
		"timestamp": "2024-01-02 12:00:00", "media": [medium],
	}, context)
	_eq(history.kind, ChatMessage.Kind.AUDIO, "voice bubble")
	_eq(history.text, "", "media needs no caption")
	_eq(history.timestamp_ms, 1704196800000, "calendar string uses wall-clock milliseconds")
	_eq(history.media, [medium], "duration, availability and MIME survive normalization")
	_eq(history.identity.client_request_id, "req", "history carries original request")
	var row := context.duplicate()
	row.merge({
		"id": "audio", "role": "user", "kind": "audio", "server_index": 12, "client_request_id": "req",
		"sent_ts_ms": 1704196800000, "media_json": JSON.stringify([medium]),
	})
	var restored := ChatMessage.from_sqlite(row)
	var expected := history.to_dict()
	expected["restored"] = true
	_eq(restored.to_dict(), expected, "HTTP and SQLite supply the same history bubble")
	_eq(restored.to_dict().get("origin", ""), "history", "SQLite server row is history")
	var image := ChatMessage.from_history({"type": "image", "content": "internal description"})
	_eq(image.text, "", "image does not expose internal description")
	for kind: String in ["sing", "cmd", "call", "voice_call"]:
		var system := ChatMessage.from_history({"source": "system", "type": kind})
		_eq(system.role, ChatMessage.Role.SYSTEM, "system row")
		_eq(system.to_dict().get("type", ""), kind, "retain supported history kind")


func _test_local_restore() -> void:
	var entry := {"event": "user_image", "payload": {"image_base64": "AQI=", "mime_type": "image/png"}}
	var restored := ChatMessage.from_sqlite({
		"id": "local", "local_seq": 4, "role": "user", "kind": "image", "sent_ts_ms": 1704196800123,
		"state": "failed", "error_code": "SEND_EXPIRED", "attempts": 2, "payload_json": JSON.stringify(entry),
		"server_uuid": "remote", "server_index": 7,
	})
	_check(restored.restored and restored.can_retry(), "failed local image can be retried")
	_eq(restored.delivery.code, "SEND_EXPIRED", "restore failure explanation")
	_eq(restored.payload, entry, "image data and MIME recover for retry")
	_eq(restored.attempts, 2, "restore delivery attempts")
	_eq(restored.local_seq, 4, "local order")
	_eq(restored.identity.server_uuid, "remote", "preserve receipt mapping")
	_eq(restored.duplicate_model().timestamp_ms, 1704196800123, "display string does not lose stored milliseconds")
	var stream := ChatMessage.from_sqlite({"id": "r", "local_seq": 5, "role": "agent", "stream_complete": 0})
	_eq(stream.origin, ChatMessage.Origin.REALTIME, "restored assistant stream")
	_check(not stream.stream_complete and stream.payload.is_empty(), "unfinished reply has no outgoing event")


func _test_reading() -> void:
	var history := ChatMessage.from_dict({"role": "user", "origin": "history"})
	_check(history.is_from_history() and history.can_advance_reading_position(), "history needs no legacy flag")
	var legacy := ChatMessage.from_dict({"history": true})
	_eq(legacy.to_dict().get("origin", ""), "history", "upgrade old snapshot")
	var local := ChatMessage.from_dict({"role": "user", "origin": "local", "history": true})
	_check(not local.can_advance_reading_position(), "local user message cannot advance")
	_eq(local.to_dict().get("history", true), false, "regenerate stale legacy flag")
	var reply := ChatMessage.from_reply("r", {"text": "hello"})
	_check(reply.can_advance_reading_position(), "assistant reply advances")
	for message: ChatMessage in [reply, history]:
		message.is_ephemeral = true
		_check(not message.can_advance_reading_position(), "temporary content never advances")


func _test_delivery() -> void:
	var message := ChatMessage.local(ChatMessage.Kind.TEXT, "retry")
	for status: String in ["pending", "waiting_history", "sending", "sent", "received"]:
		message.delivery = DeliveryState.new(status)
		_eq(message.delivery.status, status, "retain session state " + status)
		_check(not message.can_retry(), "no retry in " + status)
	message.delivery = DeliveryState.from_transport("failed", "SEND_REJECTED")
	_check(message.can_retry(), "manual retry after rejection")
	_eq(message.delivery.code, "SEND_REJECTED", "keep rejection reason")
	message.delivery = DeliveryState.queued(true)
	_eq(message.delivery.code, "", "retry clears previous error")
	_eq(message.delivery.status, "waiting_history", "retry observes history boundary")
	message.delivery = DeliveryState.from_transport("queued")
	_eq(message.delivery.status, "sending", "transport owns queued frame")
	message.delivery = DeliveryState.from_transport("uncertain")
	_eq(message.delivery.status, "failed", "uncertain is stored as failed")
	_eq(message.delivery.code, "DELIVERY_UNCERTAIN", "show unconfirmed warning")
	_check(message.can_retry(), "unconfirmed delivery permits manual retry")
	_eq(DeliveryState.from_transport("uncertain", "OTHER").code, "OTHER", "preserve explicit code")
	message.delivery = DeliveryState.from_transport("sent", "OK")
	_check(not message.can_retry(), "ACK prevents resend")
	var history := ChatMessage.from_dict({"id_source": "server", "role": "user", "status": "failed"})
	_check(not history.can_retry(), "server record cannot be resent")


func _test_snapshots() -> void:
	var input := {
		"id": "original", "status": "failed", "code": "SEND_REJECTED",
		"media": [{"purpose": "image", "metadata": {"width": 42}}],
		"payload": {"event": "user_image", "payload": {"mime_type": "image/png"}},
	}
	var message := ChatMessage.from_dict(input)
	var copy := message.duplicate_model()
	var exported := message.to_dict()
	for data: Dictionary in [input, exported]:
		data.get("media", [])[0].get("metadata", {})["width"] = 0
		data.get("payload", {}).get("payload", {})["mime_type"] = "changed"
	copy.identity.id = "other"
	copy.delivery.code = "other"
	copy.media[0].get("metadata", {})["width"] = 1
	copy.payload.get("payload", {}).clear()
	_eq(message.identity.id, "original", "independent identity")
	_eq(message.delivery.code, "SEND_REJECTED", "independent delivery")
	_eq(message.media[0].get("metadata", {}).get("width", 0), 42, "independent nested metadata")
	_eq(message.payload.get("payload", {}).get("mime_type", ""), "image/png", "independent retry payload")
