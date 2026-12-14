extends "res://tests/support/test_harness.gd"
## 验证实时回复逐句呈现、语音打断和尾包与播放结果的回执配对。

const Coordinator = preload("res://src/session/reply_coordinator.gd")
const Timeline = preload("res://src/session/message_timeline.gd")
const Audio = preload("res://src/media/reply_audio.gd")
const NativeDecoder = preload("res://src/platform/native_decoder_factory.gd")
const Chat = preload("res://src/session/chat_session.gd")
const Transport = preload("res://tests/support/fake_transport.gd")
const Log = preload("res://src/logging/client_log.gd")


class Persistence extends "res://src/session/message_persistence.gd":
	var saved: Array[Dictionary] = []

	func save_live(message: Dictionary) -> void:
		saved.append(message.duplicate(true))


var _timeline := Timeline.new()
var _persistence := Persistence.new()
var _media: Audio
var _coordinator: Coordinator
var _receipts: Array[String] = []
var _expressions: Array[String] = []
var _speaking: Array[bool] = []


func _run_all() -> void:
	var logger := Log.new(_temp_dir("reply-coordinator"))
	_media = Audio.new(logger, Callable(), null, NativeDecoder.new())
	root.add_child(_media)
	_coordinator = Coordinator.new(_timeline, _media, logger, _persistence)
	_coordinator.playback_receipt_ready.connect(_record_receipt)
	_coordinator.expression_requested.connect(_expressions.append)
	_coordinator.speaking_changed.connect(_speaking.append)
	await _stream_and_advance()
	await _terminal_error()
	await _interrupt_before_tail()
	await _reset_during_advance()
	_coordinator.stop()
	_media.queue_free()
	await _frames(2)
	await _stop_and_switch(logger)
	logger.finish()


func _record_receipt(id: String, outcome: String) -> void:
	_check(not _media.get_state().get("is_playing", true), "device output has ended before feedback")
	_receipts.append(id + "." + outcome)


func _stream_and_advance() -> void:
	_coordinator.receive({"uuid": "a", "text": "first", "is_final_package": false}, 1700000000000)
	_coordinator.receive({"uuid": "a", "expression": "smile", "audio_error": true, "is_final_package": false})
	_coordinator.receive({"uuid": "a", "text": "first sentence", "is_final_package": false})
	_eq(_persistence.saved.size(), 1, "one write within the stream throttle window")
	_eq(_timeline.get_message("a").get("text", ""), "first sentence", "visible snapshot updates immediately")
	_eq(_timeline.get_message("a").get("timestamp", 0), 1700000000.0, "first packet supplies the timestamp")
	var wav := _wav()
	for part: PackedByteArray in [wav.slice(0, 2048), wav.slice(2048)]:
		_coordinator.receive({"uuid": "a", "audio": Marshalls.raw_to_base64(part), "is_final_package": false})
	await _frames(3)
	_check(_media.get_state().get("is_playing", false), "real decoder plays subsequent fragments after warning")
	_eq(_receipts.size(), 0, "streaming audio has no completion receipt")
	var tail := {"uuid": "a", "is_final_package": true, "playback_required": true}
	_coordinator.receive(tail)
	_coordinator.receive(tail)
	_coordinator.receive({"uuid": "b", "text": "next", "expression": "wave", "is_final_package": true})
	_eq(_persistence.saved.size(), 2, "one immediate tail write despite duplicate and queued packets")
	_check(_persistence.saved.back().get("stream_complete", false), "tail marks persisted snapshot complete")
	_eq(_timeline.size(), 1, "queued sentence stays hidden")
	_eq(_expressions, ["smile"], "only active expression fires")
	_eq(_media.get_state().get("active_id", ""), "a", "queued sentence cannot take over the player")
	_eq(_receipts.size(), 0, "tail alone cannot finish playback")
	var deadline := Time.get_ticks_msec() + 5000
	while _coordinator.has_pending() and Time.get_ticks_msec() < deadline:
		await process_frame
	_check(not _coordinator.has_pending(), "player drained both sentences")
	_check(_speaking.has(true) and not _speaking.back(), "online speech starts and ends")
	_eq(_timeline.size(), 2, "second sentence follows actual playback")
	_eq(_expressions, ["smile", "wave"], "each expression fires once in order")
	_coordinator.receive(tail)
	_media.playback_finished.emit("a", "")
	_eq(_receipts, ["a.completed"], "duplicate tail and completion are idempotent")


func _terminal_error() -> void:
	_coordinator.receive({"uuid": "error", "text": "readable", "is_final_package": false})
	_coordinator.receive({"uuid": "error", "audio_error": true, "is_final_package": true})
	_coordinator.receive({"uuid": "after", "text": "after error", "is_final_package": true})
	await _frames(4)
	_eq(_timeline.get_message("error").get("text", ""), "readable", "failed audio preserves text")
	_check(_timeline.has_message("after"), "terminal error releases the queue")
	_eq(_receipts, ["a.completed"], "failed audio cannot complete playback")


func _interrupt_before_tail() -> void:
	_receipts.clear()
	_coordinator.receive({"uuid": "early", "text": "interrupted", "is_final_package": false})
	_coordinator.receive({"uuid": "queued", "text": "queued", "expression": "late", "is_final_package": false})
	_coordinator.interrupt()
	_media.playback_finished.emit("early", "")
	await _frames(2)
	_eq(_media.get_state().get("queued", -1), 0, "interrupt releases active and queued audio")
	_check(not _coordinator.has_pending(), "interrupted replies no longer block new speech")
	_check(not _expressions.has("late"), "interruption cancels pending expression")
	_eq(_receipts.size(), 0, "interruption before tail cannot send feedback")
	var tail := {"uuid": "early", "is_final_package": true, "playback_required": true}
	_coordinator.receive(tail)
	_coordinator.receive(tail)
	_coordinator.receive({"uuid": "queued", "is_final_package": true})
	_eq(_receipts, ["early.stopped"], "only an explicitly required tail gets one stopped receipt")


func _reset_during_advance() -> void:
	_receipts.clear()
	_coordinator.receive({"uuid": "old", "text": "first", "is_final_package": false})
	_coordinator.receive({"uuid": "waiting", "text": "second", "expression": "cancelled",
		"is_final_package": true, "playback_required": true})
	_media.playback_finished.emit("waiting", "")
	_eq(_receipts.size(), 0, "a queued sentence cannot report successful playback")
	_media.stop_current()
	_coordinator.reset_connection()
	_coordinator.receive({"uuid": "old", "is_final_package": true, "playback_required": true})
	_coordinator.receive({"uuid": "current", "text": "new connection", "is_final_package": false})
	await _frames(2)
	_eq(_receipts.size(), 0, "reset discards the early stop awaiting its tail")
	_check(not _expressions.has("cancelled"), "old deferred advancement cannot fire after reconnect")
	_eq(_media.get_state().get("active_id", ""), "current", "new connection owns playback")


func _stop_and_switch(logger: Log) -> void:
	var transport := Transport.new()
	var chat := Chat.new(transport, logger)
	root.add_child(chat)
	var session := {"server": "http://127.0.0.1", "username": "test", "user_id": "old"}
	_eq(chat.start(session), OK, "first account starts")
	transport.accept_connection(true, true, true)
	transport.push_agent_reply("old", "partial", {"is_final_package": false})
	transport.push_agent_reply("queued", "queued", {"playback_required": true})
	chat.stop()
	transport.push_agent_reply("old", "", {"playback_required": true})
	await _frames(3)
	_eq(chat.get_messages().size(), 0, "stop rejects late tails and clears queued text")
	_eq(chat.get_audio_state().get("queued", -1), 0, "stop clears online player")
	session["user_id"] = "new"
	_eq(chat.start(session), OK, "second account starts")
	transport.accept_connection(true, true, true)
	transport.push_agent_reply("old", "new account")
	await _frames(3)
	_eq(chat.get_messages().size(), 1, "new scope accepts reused ID")
	_eq(chat.get_messages().front().get("text", ""), "new account", "no old text survives")
	_eq(transport.sent.size(), 0, "stop does not acknowledge old playback")
	chat.queue_free()
	await _frames(2)


func _wav() -> PackedByteArray:
	# 16 kHz 单声道 PCM，分片分别编码，第二片只含采样数据。
	var bytes := "524946460000000057415645666d74201000000001000100803e0000007d0000020010006461746100000000".hex_decode()
	bytes.resize(44 + 8000)
	bytes.encode_u32(4, bytes.size() - 8)
	bytes.encode_u32(40, bytes.size() - 44)
	return bytes
