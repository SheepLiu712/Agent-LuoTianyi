extends "res://tests/support/test_harness.gd"

const Chat = preload("res://src/session/chat_session.gd")
const Log = preload("res://src/logging/client_log.gd")
const Audio = preload("res://src/media/reply_audio.gd")
const Limits = preload("res://src/media/audio_playback_limits.gd")
const TransportFake = preload("res://tests/support/fake_transport.gd")


class FakePersistence:
	extends "res://src/session/message_persistence.gd"
	var saved: Array[Dictionary] = []

	func save_live(message: Dictionary) -> void:
		saved.append(message.duplicate(true))


func _run_all() -> void:
	var logger: Log = Log.new(_temp_dir("reply-errors"))
	await _audio_receive_and_volume(logger)
	await _session_errors_and_ephemeral(logger)
	logger.finish()


func _audio_receive_and_volume(logger: Log) -> void:
	var media: Audio = Audio.new(logger)
	var finished: Array[String] = []
	media.playback_finished.connect(func(id: String, _code: String) -> void: finished.append(id))
	root.add_child(media)
	await _frames(1)
	_eq(float(media.get_state().get("volume", -1.0)), 1.0, "default gain is 1.0")
	_eq(Limits.MAX_VOLUME_GAIN, 100.0 / 70.0, "server baseline defines maximum gain")
	media.set_volume(5.0)
	_eq(float(media.get_state().get("volume", -1.0)), Limits.MAX_VOLUME_GAIN, "upper clamp")
	media.set_volume(-1.0)
	_eq(float(media.get_state().get("volume", -1.0)), 0.0, "lower clamp")
	media.set_volume(1.0)
	media.set_volume(NAN)
	_eq(float(media.get_state().get("volume", -1.0)), 1.0, "non-finite volume ignored")
	media.append_reply_audio("partial", "", {"has_audio_error": true, "is_final": false})
	media.play_reply("partial")
	await _frames(3)
	_eq(finished.size(), 0, "non-final audio receive error waits for terminal packet")
	_eq(int(media.get_state().get("queued", 0)), 1, "non-final stream remains queued")
	media.append_reply_audio("partial", "", {"is_final": true})
	await _frames(3)
	_eq(finished, ["partial"], "later terminal packet completes the stream")
	media.queue_free()
	await _frames(2)


func _session_errors_and_ephemeral(logger: Log) -> void:
	var transport: TransportFake = TransportFake.new()
	var media: Audio = Audio.new(logger)
	var persistence: FakePersistence = FakePersistence.new()
	var chat: Chat = Chat.new(transport, logger, media, null, null, null, null, persistence)
	root.add_child(chat)
	await _frames(1)
	chat.start({"server": "http://127.0.0.1", "username": "test", "user_id": "fixture-id"})
	transport.accept_connection(true, true, true)
	transport.push_agent_reply("temporary", "ephemeral", {"is_ephemeral": true})
	await _frames(3)
	_eq(persistence.saved.size(), 0, "ephemeral reply never calls save_live")
	_eq(chat.get_messages().size(), 1, "ephemeral reply is visible")
	_eq(bool(chat.get_messages()[0].get("is_ephemeral", false)), true, "ephemeral flag")
	transport.push_agent_reply("persistent", "saved")
	await _frames(3)
	_check(persistence.saved.size() > 0, "persistence spy observes ordinary replies")
	await _non_final_error(chat, transport, persistence)
	transport.push_agent_reply("local-error", "local", {"is_final_package": false, "audio": "invalid"})
	await _frames(3)
	_eq(chat.get_state().get("code", ""), "AUDIO_ERROR", "local decoder failure")
	transport.push_agent_reply("remote-error", "remote", {"is_final_package": false})
	media.playback_finished.emit("remote-error", "REMOTE_AUDIO_ERROR")
	_eq(chat.get_state().get("code", ""), "REMOTE_AUDIO_ERROR", "remote playback error")
	await _frames(2)
	transport.disconnect_with(1006)
	transport.accept_connection(true, true, true)
	transport.push_agent_reply("server-error", "server failure", {"audio_error": true, "playback_required": true})
	await _frames(3)
	_eq(str(chat.get_state().get("code", "")), "REMOTE_AUDIO_ERROR", "wire audio_error classification")
	_eq(chat.get_messages().back().get("text", ""), "server failure", "terminal error keeps text")
	_check(chat.get_messages().back().get("stream_complete", false), "terminal error closes stream")
	_eq(transport.sent.size(), 0, "terminal error never reports successful playback")
	chat.stop()
	chat.queue_free()
	await _frames(2)


func _non_final_error(chat: Chat, transport: TransportFake, persistence: FakePersistence) -> void:
	var count := chat.get_messages().size()
	transport.push_agent_reply("recover", "partial", {"is_final_package": false, "audio_error": true})
	transport.push_agent_reply("following", "next")
	await _frames(3)
	_eq(chat.get_state().get("code", ""), "REMOTE_AUDIO_ERROR", "non-final error is visible")
	_eq(chat.get_messages().size(), count + 1, "next sentence still waits")
	_eq(chat.get_audio_state().get("active_id", ""), "recover", "non-final error keeps active stream")
	_check(not chat.get_messages().back().get("stream_complete", true), "partial text remains open")
	transport.push_agent_reply("recover", "corrected text", {"is_final_package": false})
	_eq(chat.get_messages().back().get("text", ""), "corrected text", "later text replaces partial snapshot")
	transport.push_agent_reply("recover", "")
	_check(persistence.saved.back().get("stream_complete", false), "normal tail flushes completed text")
	_eq(persistence.saved.back().get("text", ""), "corrected text", "tail preserves the latest snapshot")
	await _frames(4)
	_eq(chat.get_messages().size(), count + 2, "normal tail releases next sentence")
	_eq(chat.get_messages().back().get("id", ""), "following", "next sentence is visible")
