extends SceneTree
## 回复节奏回归：逐句渲染、音频播完再下一条、表情随句子切换。

const ChatSession = preload("res://src/session/chat_session.gd")
const Transport = preload("res://src/network/websocket_transport.gd")
const ClientLog = preload("res://src/logging/client_log.gd")
const AudioCache = preload("res://src/storage/audio_cache.gd")
const DecoderFactory = preload("res://src/media/decoder_factory.gd")


class FakeMedia extends "res://src/media/reply_audio.gd":
	var played: Array[String] = []

	func _init() -> void:
		pass

	func _process(_delta: float) -> void:
		pass

	func append_reply_audio(
		_id: String, _encoded: String, _options: Dictionary = {}
	) -> void:
		pass

	func play_reply(id: String) -> void:
		played.append(id)

	func get_message_audio(_id: String) -> Dictionary:
		return {}

	func reset() -> void:
		pass

	func set_scope(_server: String, _username: String) -> Error:
		return OK

	func get_audio_cache() -> AudioCache:
		return null

	func get_decoder_factory() -> DecoderFactory:
		return null


var _failures := 0


func _initialize() -> void:
	call_deferred("_run")


func _check(ok: bool, message: String) -> void:
	if ok:
		print("PASS: ", message)
		return
	_failures += 1
	print("FAIL: ", message)


func _ids(chat) -> Array[String]:
	var ids: Array[String] = []
	for message: Dictionary in chat.get_messages_view():
		ids.append(str(message.get("id", "")))
	return ids


func _run() -> void:
	var directory := OS.get_temp_dir().path_join(
		"agentluo-pacing-" + str(Time.get_ticks_usec())
	)
	DirAccess.make_dir_recursive_absolute(directory)
	var logger := ClientLog.new(directory)
	var transport := Transport.new(func() -> int: return Time.get_ticks_msec(), logger)
	var media := FakeMedia.new()
	var chat := ChatSession.new(transport, logger, media)
	root.add_child(chat)
	var expressions: Array[String] = []
	chat.expression_requested.connect(
		func(command: String) -> void: expressions.append(command)
	)

	await chat._receive_committed_async(
		{
			"item": {
				"uuid": "z",
				"index": 1,
				"content": "先 commit 的句子",
				"source": "agent",
				"type": "text",
				"timestamp": "2026-12-03 22:59:59",
			}
		}
	)
	_check(_ids(chat).is_empty(), "committed without agent_message stays hidden")

	chat._receive_reply({"uuid": "z", "text": "先 commit 的句子", "expression": "微笑脸"}, 0)
	_check(_ids(chat) == ["z"], "committed reply renders only when its sentence is presented")
	_check(media.played == ["z"], "committed reply starts playing when presented")
	_check(int(chat._by_id.get("z", {}).get("index", -1)) == 1, "deferred committed identity merges on presentation")

	chat._on_media_playback_finished("z", "")
	await process_frame
	await process_frame

	chat._receive_reply({"uuid": "a", "text": "第一句", "expression": "微笑脸"}, 0)
	_check(_ids(chat) == ["z", "a"], "first reply renders immediately")
	_check(media.played == ["z", "a"], "first reply starts playing")

	chat._receive_reply({"uuid": "b", "text": "第二句", "expression": "生气脸"}, 0)
	_check(_ids(chat) == ["z", "a"], "second reply waits for first audio")

	await chat._receive_committed_async(
		{
			"item": {
				"uuid": "b",
				"index": 2,
				"content": "第二句",
				"source": "agent",
				"type": "text",
				"timestamp": "2026-12-03 23:00:00",
			}
		}
	)
	_check(_ids(chat) == ["z", "a"], "committed second reply still waits")

	chat._on_media_playback_finished("a", "")
	await process_frame
	await process_frame
	_check(_ids(chat) == ["z", "a", "b"], "second reply renders after first audio")
	_check(expressions == ["微笑脸", "微笑脸", "生气脸"], "expression follows sentence order")
	_check(int(chat._by_id.get("b", {}).get("index", -1)) == 2, "committed identity merges on presentation")
	_check(media.played.has("b"), "second reply starts playing")

	chat._receive_reply({"uuid": "c", "text": "第三句", "expression": "温柔脸"}, 0)
	_check(_ids(chat) == ["z", "a", "b"], "third reply waits for second audio")
	await chat._receive_committed_async(
		{
			"item": {
				"uuid": "c",
				"index": 3,
				"content": "第三句",
				"source": "agent",
				"type": "text",
				"timestamp": "2026-12-03 23:00:01",
			}
		}
	)
	_check(_ids(chat) == ["z", "a", "b"], "committed third reply still waits")

	chat._on_media_playback_finished("b", "")
	await process_frame
	await process_frame
	_check(_ids(chat) == ["z", "a", "b", "c"], "third reply renders after second audio")
	_check(
		expressions == ["微笑脸", "微笑脸", "生气脸", "温柔脸"],
		"expression follows every sentence",
	)
	await chat._receive_committed_async(
		{
			"item": {
				"uuid": "u1",
				"index": 9,
				"content": "用户发出的消息",
				"source": "user",
				"type": "text",
				"timestamp": "2026-12-03 23:59:58",
			}
		}
	)
	_check(_ids(chat).has("u1"), "user committed row renders immediately")
	_check(not chat._deferred_committed.has("u1"), "user committed row is not deferred")
	root.remove_child(chat)
	chat.free()
	print("RESULT: ", "PASS" if _failures == 0 else "FAIL")
	quit(0 if _failures == 0 else 1)
