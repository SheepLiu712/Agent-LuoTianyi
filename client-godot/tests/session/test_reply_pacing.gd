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
	chat.stop()
	chat.queue_free()
	await _frames(2)
	logger.finish()
