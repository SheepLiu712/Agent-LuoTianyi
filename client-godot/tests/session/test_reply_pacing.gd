extends "res://tests/support/test_harness.gd"

const Chat = preload("res://src/session/chat_session.gd")
const Log = preload("res://src/logging/client_log.gd")
const TransportFake = preload("res://tests/support/fake_transport.gd")


class FakeMedia:
	extends "res://src/media/reply_audio.gd"
	var played: Array[String] = []
	var calls: Array[String] = []

	func append_reply_audio(_id: String, _encoded: String, _options: Dictionary = {}) -> void:
		pass

	func play_reply(id: String) -> void:
		calls.append(id)
		if not played.has(id):
			played.append(id)

	func finish(id: String, code: String = "") -> void:
		playback_finished.emit(id, code)


func _run_all() -> void:
	var logger: Log = Log.new("user://logs-test")
	var transport: TransportFake = TransportFake.new()
	var media: FakeMedia = FakeMedia.new(logger)
	var chat: Chat = Chat.new(transport, logger, media)
	var expressions: Array[String] = []
	chat.expression_requested.connect(func(command: String) -> void: expressions.append(command))
	root.add_child(chat)
	await _frames(1)
	_eq(chat.start({"server": "http://127.0.0.1", "username": "test", "user_id": "fixture-id"}), OK, "start")
	transport.accept_connection()
	transport.push_agent_reply("first", "first sentence", {"expression": "smile"})
	transport.push_agent_reply("second", "second sentence", {"expression": "wave"})
	_eq(media.played.size(), 1, "M1: only the first reply starts before playback_finished")
	_eq(media.played, ["first"], "first playback")
	_check(not media.calls.has("second"), "second play_reply is not called before first finishes")
	_eq(expressions, ["smile"], "second expression waits for first playback")
	_eq(chat.get_messages().size(), 1, "second sentence waits for first playback")
	media.finish("first")
	await _frames(2)
	_eq(media.played, ["first", "second"], "playback_finished advances queue")
	_eq(expressions, ["smile", "wave"], "one expression per sentence")
	_eq(chat.get_messages().size(), 2, "both sentences displayed")
	media.finish("second")
	await _frames(2)
	transport.push_agent_reply("first", "duplicate", {"expression": "smile"})
	transport.push_agent_reply("second", "duplicate", {"expression": "wave"})
	_eq(chat.get_messages().size(), 2, "repeated final packages do not append messages")
	_eq(str(chat.get_messages()[0].get("text", "")), "first sentence", "finished text remains")
	_eq(expressions, ["smile", "wave"], "repeated final packages do not repeat expressions")
	_eq(media.played.size(), 2, "repeated final packages do not replay")
	await _feedback(transport, media)
	chat.stop()
	chat.queue_free()
	await _frames(2)
	logger.finish()


func _feedback(transport: TransportFake, media: FakeMedia) -> void:
	transport.disconnect_with(1006)
	transport.accept_connection(true, true, true)
	var tail := {"playback_required": true}
	transport.push_agent_reply("a", "first", tail)
	transport.push_agent_reply("b", "second", tail)
	_eq(transport.sent.size(), 0, "queued audio cannot advance the server timer")
	media.finish("a")
	await _frames(2)
	_eq(transport.sent.size(), 1, "only the first sentence finished")
	_eq(transport.sent[0].payload, {"message_id": "a"}, "first receipt identity")
	media.finish("b")
	media.finish("b")
	transport.push_agent_reply("b", "duplicate", tail)
	await _frames(2)
	_eq(transport.sent.size(), 2, "one receipt per sentence despite duplicate tail")
	_eq(transport.sent[1].payload, {"message_id": "b"}, "second receipt identity")
	transport.push_agent_reply("failed", "decoding", {"final": false})
	media.finish("failed", "DECODE_FAILED")
	await _frames(2)
	_eq(transport.sent.size(), 2, "early failure waits for required tail")
	transport.push_agent_reply("failed", "", tail)
	_eq(transport.sent.back().type, "playback.stopped", "decoder failure cancels proactive speech")
	transport.push_agent_reply("normal", "no feedback")
	media.finish("normal")
	await _frames(2)
	transport.push_agent_reply("old", "playing", tail)
	transport.disconnect_with(1006)
	transport.accept_connection(true, true, true)
	media.finish("old")
	await _frames(2)
	_eq(transport.sent.size(), 3, "no receipt for unmarked or disconnected playback")
