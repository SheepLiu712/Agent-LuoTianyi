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
	var logger: Log = Log.new("user://logs-test")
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
	transport.accept_connection()
	transport.push_agent_reply("temporary", "ephemeral", {"is_ephemeral": true})
	await _frames(3)
	_eq(persistence.saved.size(), 0, "ephemeral reply never calls save_live")
	_eq(chat.get_messages().size(), 1, "ephemeral reply is visible")
	_eq(bool(chat.get_messages()[0].get("is_ephemeral", false)), true, "ephemeral flag")
	transport.push_agent_reply("persistent", "saved")
	await _frames(3)
	_check(persistence.saved.size() > 0, "persistence spy observes ordinary replies")
	transport.push_agent_reply("local-error", "local", {"is_final_package": false})
	media.playback_finished.emit("local-error", "DECODE_FAILED")
	_eq(str(chat._replies.get("local-error", {}).get("audio_code", "")), "AUDIO_ERROR", "local code")
	await _frames(2)
	transport.push_agent_reply("remote-error", "remote", {"is_final_package": false})
	media.playback_finished.emit("remote-error", "REMOTE_AUDIO_ERROR")
	_eq(str(chat._replies.get("remote-error", {}).get("audio_code", "")),
		"REMOTE_AUDIO_ERROR", "remote code")
	await _frames(2)
	transport.push_agent_reply("server-error", "server failure", {"audio_error": true})
	await _frames(3)
	_eq(str(chat.get_state().get("code", "")), "REMOTE_AUDIO_ERROR", "wire audio_error classification")
	chat.stop()
	chat.queue_free()
	await _frames(2)
