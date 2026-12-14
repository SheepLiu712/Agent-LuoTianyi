extends RefCounted
## 按 UUID 聚合实时回复，依次呈现正文、表情和音频，按尾包要求与播放结果结算回执。

signal expression_requested(command: String)
signal speaking_changed(is_playing: bool)
signal mouth_changed(value: float)
signal message_audio_changed(id: String, state: Dictionary)
signal playback_receipt_ready(id: String, outcome: String)
signal system_error_reported(code: String, id: String, detail: String)
signal history_revisit_requested(index: int)

const MessageTimeline = preload("res://src/session/message_timeline.gd")
const MessagePersistence = preload("res://src/session/message_persistence.gd")
const ReplyAudio = preload("res://src/media/reply_audio.gd")
const ClientLog = preload("res://src/logging/client_log.gd")
const ModuleLogger = preload("res://src/logging/module_logger.gd")
const CODE_AUDIO_ERROR := "AUDIO_ERROR"
const CODE_REMOTE_AUDIO_ERROR := "REMOTE_AUDIO_ERROR"
const CODE_INVALID_RESPONSE := "INVALID_RESPONSE"
const STREAM_SAVE_MS := 500


class Reply:
	extends RefCounted
	var text := ""
	var expression := ""
	var timestamp: float
	var display := true
	var ephemeral := false
	var final := false
	var presented := false
	var skipped_index := -1
	var saved_ms := -STREAM_SAVE_MS
	var audio_chars := 0
	var audio_code := ""
	var audio_detail := ""
	var error_reported := false
	var playback_required := false
	var started := false
	var played := false

	func _init(raw_time: Variant) -> void:
		if (raw_time is int or raw_time is float) and is_finite(float(raw_time)) and raw_time > 0:
			timestamp = float(raw_time) / 1000.0
		else:
			timestamp = Time.get_unix_time_from_system()

	func merge(payload: Dictionary, audio: String) -> void:
		# 正文是完整快照。表情、音频和尾包通常携带空字符串。
		if payload.get("text") is String and not payload.get("text", "").is_empty():
			text = payload.get("text", "")
		if payload.get("expression") is String and not payload.get("expression", "").is_empty():
			expression = payload.get("expression", "")
		display = display and payload.get("display_in_chat", true) != false
		ephemeral = ephemeral or payload.get("is_ephemeral") == true
		final = payload.get("is_final_package", true) == true
		audio_chars += audio.length()
		if payload.get("audio_error") == true:
			audio_code = CODE_REMOTE_AUDIO_ERROR
			audio_detail = str(payload.get("error_detail", ""))


var _timeline: MessageTimeline
var _media: ReplyAudio
var _persistence: MessagePersistence
var _logger: ClientLog
var _replies: Dictionary[String, Reply] = {}
var _finished: Dictionary[String, bool] = {}
var _interrupted_before_tail: Dictionary[String, bool] = {}
var _logged_replies: Dictionary[String, bool] = {}
var _generation := 0


func _init(timeline: MessageTimeline, media: ReplyAudio, logger: ClientLog, persistence: MessagePersistence) -> void:
	_timeline = timeline
	_media = media
	_logger = logger
	_persistence = persistence
	_media.playback_finished.connect(_on_playback_finished)
	_media.state_changed.connect(_on_media_state_changed)
	_media.message_audio_changed.connect(_on_message_audio_changed)
	_media.mouth_changed.connect(mouth_changed.emit)


func has_pending() -> bool:
	return not _replies.is_empty()


func reset_connection() -> void:
	for id in _replies:
		_finished[id] = true
		if not _timeline.has_message(id) and _replies[id].skipped_index >= 0:
			history_revisit_requested.emit(_replies[id].skipped_index)
	_clear_pending()
	_media.reset()


func stop() -> void:
	_clear_pending()
	_finished.clear()
	_logged_replies.clear()
	var _scope_reset_err: Error = _media.set_scope("")


func _clear_pending() -> void:
	_generation += 1
	_replies.clear()
	_interrupted_before_tail.clear()
	_timeline.clear_deferred()


## 手动打断覆盖已排队的语音，保留已收到的正文，避免下一帧又自动开口。
func interrupt() -> void:
	if _replies.is_empty():
		return
	_generation += 1
	var generation := _generation
	_media.reset_online()
	for id: String in _replies.keys():
		if generation != _generation:
			return
		var reply := _replies[id]
		if not reply.presented:
			_present_message(id, reply)
		if generation != _generation:
			return
		_finished[id] = true
		_replies.erase(id)
		if not reply.played:
			_settle_playback(id, reply, "STOPPED")


func visible_history(messages: Array[Dictionary]) -> Array[Dictionary]:
	var visible: Array[Dictionary] = []
	for message in messages:
		var reply: Reply = _replies.get(str(message.get("id", "")))
		if reply != null and not reply.presented:
			reply.skipped_index = int(message.get("index", -1))
		else:
			visible.append(message)
	return visible


func apply_committed(item: Dictionary) -> void:
	var reply: Reply = _replies.get(str(item.get("uuid", "")))
	if reply == null or reply.display:
		_timeline.apply_committed(item, reply != null and not reply.presented)


func receive(payload: Dictionary, event_timestamp: Variant = null) -> void:
	var id: Variant = payload.get("uuid")
	var text: Variant = payload.get("text")
	if not id is String or id.is_empty() or (text != null and not text is String):
		system_error_reported.emit(CODE_INVALID_RESPONSE, "", "agent_message is missing a valid uuid or text")
		return
	if _interrupted_before_tail.has(id):
		if payload.get("is_final_package") == true:
			_interrupted_before_tail.erase(id)
			if _requires_playback(payload):
				playback_receipt_ready.emit(id, "stopped")
		return
	if _finished.has(id):
		return
	if not _replies.has(id):
		_replies[id] = Reply.new(event_timestamp)
	var reply := _replies[id]
	if reply.final or reply.played:
		return
	_append_packet(id, reply, payload)
	if _replies.get(id) == reply and _replies.keys().front() == id:
		_present(id, reply)


func _append_packet(id: String, reply: Reply, payload: Dictionary) -> void:
	var audio: String = payload.get("audio", "") if payload.get("audio") is String else ""
	reply.merge(payload, audio)
	reply.playback_required = _requires_playback(payload)
	_log_reply(id, reply, payload)
	# 错误标记仅属于当前分片，不能将之前的非终包错误传给正常尾包。
	_media.append_reply_audio(id, audio, {
		"is_final": reply.final, "has_audio_error": payload.get("audio_error") == true,
		"is_ephemeral": reply.ephemeral, "detail": str(payload.get("error_detail", "")),
	})


static func _requires_playback(payload: Dictionary) -> bool:
	return (
		payload.get("is_final_package") == true and payload.get("playback_required") == true
		and payload.get("audio_error") != true
	)


func _on_playback_finished(id: String, code: String) -> void:
	var reply: Reply = _replies.get(id)
	if reply == null or reply.played:
		return
	# 排队时仅可能发生接收失败，正常播完必须来自已启动的当前句。
	if code.is_empty() and (not reply.started or not reply.final):
		return
	reply.played = true
	if code not in ["", "STOPPED", ReplyAudio.SKIPPED]:
		reply.audio_code = CODE_REMOTE_AUDIO_ERROR if code == CODE_REMOTE_AUDIO_ERROR else CODE_AUDIO_ERROR
		reply.audio_detail = str(_media.get_message_audio(id).get("detail", ""))
	# append_reply_audio 达到缓冲上限时也会同步发出完成信号，退出播放器调用栈再推进。
	_advance.call_deferred(_generation)
	_settle_playback(id, reply, code)
	if reply.started and _replies.get(id) == reply:
		_report_error(id, reply)


func _settle_playback(id: String, reply: Reply, code: String) -> void:
	if not reply.final:
		_interrupted_before_tail[id] = true
	elif reply.playback_required:
		var outcome := "completed" if code.is_empty() else "stopped"
		playback_receipt_ready.emit(id, "skipped" if code == ReplyAudio.SKIPPED else outcome)


func _advance(generation: int) -> void:
	for id: String in _replies.keys():
		if generation != _generation:
			return
		var reply := _replies[id]
		if not reply.started:
			_present(id, reply)
		if not reply.played or generation != _generation:
			return
		_finished[id] = true
		_replies.erase(id)
		_report_error(id, reply)


func _present(id: String, reply: Reply) -> void:
	_present_message(id, reply)
	if _replies.get(id) != reply:
		return
	if not reply.expression.is_empty():
		var command := reply.expression
		reply.expression = ""
		expression_requested.emit(command)
		_logger.record_as("business", "reply_expression", {
			"reply_id": id, "detail": command, "level": ModuleLogger.LEVEL_INFO,
		})
	_report_error(id, reply)
	if not reply.played and not reply.started and _replies.get(id) == reply:
		reply.started = true
		_media.play_reply(id)


func _present_message(id: String, reply: Reply) -> void:
	if not reply.display or reply.text.is_empty():
		return
	reply.presented = true
	var message := _timeline.upsert_reply(id, {
		"text": reply.text, "timestamp": reply.timestamp, "ephemeral": reply.ephemeral, "final": reply.final,
	})
	if _persistence == null or reply.ephemeral or _replies.get(id) != reply:
		return
	var now := Time.get_ticks_msec()
	if not reply.final and now - reply.saved_ms < STREAM_SAVE_MS:
		return
	reply.saved_ms = now
	_persistence.save_live(message)


func _report_error(id: String, reply: Reply) -> void:
	if not reply.audio_code.is_empty() and not reply.error_reported:
		reply.error_reported = true
		system_error_reported.emit(reply.audio_code, id, reply.audio_detail)


func _on_media_state_changed(state: Dictionary) -> void:
	speaking_changed.emit(bool(state.get("is_playing", false)))


func _on_message_audio_changed(id: String, state: Dictionary) -> void:
	if _timeline.has_message(id):
		message_audio_changed.emit(id, state)


func _log_reply(id: String, reply: Reply, payload: Dictionary) -> void:
	var has_error: bool = payload.get("audio_error") == true
	if _logged_replies.has(id) or (not reply.final and not has_error):
		return
	_logged_replies[id] = true
	var code := str(payload.get("error_code", ""))
	if code not in ["TTS_EMPTY", "TTS_STREAM_ERROR", "TTS_CANCELLED"]:
		code = CODE_REMOTE_AUDIO_ERROR
	_logger.record_as("business", "message_reply_received", {
		"reply_id": id, "has_audio": reply.audio_chars > 0, "audio_chars": reply.audio_chars,
		"final": reply.final, "audio_error": has_error, "phase": "received",
		"code": code if has_error else "OK", "detail": reply.audio_detail if has_error else "",
		"level": ModuleLogger.LEVEL_WARN if has_error else ModuleLogger.LEVEL_INFO,
	})
