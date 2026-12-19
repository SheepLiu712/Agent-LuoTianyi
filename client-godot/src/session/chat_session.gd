extends Node
## 单账号聊天会话：装配消息投递、历史、媒体与阅读状态，并向 UI 提供稳定门面。

signal message_audio_changed(id: String, state: Dictionary)
signal message_image_changed(id: String, state: Dictionary)
signal user_audio_changed(id: String, state: Dictionary)
signal message_changed
signal model_error_reported(message: String)
signal state_changed(state: Dictionary)
signal expression_requested(command: String)
signal mouth_changed(value: float)
signal user_avatar_changed(texture: Texture2D)
signal agent_avatar_changed(texture: Texture2D)
const HistorySync = preload("res://src/session/history_sync.gd")
const AvatarSync = preload("res://src/session/avatar_sync.gd")
const Defaults = preload("res://src/network/network_defaults.gd")
const ModuleLogger = preload("res://src/logging/module_logger.gd")
const Result = preload("res://src/domain/result.gd")
const Attachment = preload("res://src/media/image_attachment.gd")
const MessageUUID = preload("res://src/domain/message_uuid.gd")
const AccountScope = preload("res://src/domain/account_scope.gd")
const JsonNumber = preload("res://src/domain/json_number.gd")
const WebSocketTransport = preload("res://src/network/websocket_transport.gd")
const ClientLog = preload("res://src/logging/client_log.gd")
const ReplyAudio = preload("res://src/media/reply_audio.gd")
const UserAudioPlayer = preload("res://src/media/user_audio_player.gd")
const ReadingPositionStore = preload("res://src/storage/reading_position_store.gd")
const HistoryImageSource = preload("res://src/storage/history_image_source.gd")
const PythonMediaMigrationPort = preload("res://src/storage/python_media_migration_port.gd")
const ModelExecutor = preload("res://src/session/model_executor.gd")
const MessagePersistence = preload("res://src/session/message_persistence.gd")
const MessageDelivery = preload("res://src/session/message_delivery.gd")
## 流式正文合并提交窗口：结束包与错误不受此限制。
const CODE_AUDIO_ERROR := "AUDIO_ERROR"
const CODE_CACHE_CLEAR_FAILED := "CACHE_CLEAR_FAILED"
const CODE_CANCELLED := "CANCELLED"
const CODE_IMAGE_DIMENSIONS := "IMAGE_DIMENSIONS"
const CODE_IMAGE_FORMAT := "IMAGE_FORMAT"
const CODE_IMAGE_TOO_LARGE := "IMAGE_TOO_LARGE"
const CODE_INVALID_IMAGE := "INVALID_IMAGE"
const CODE_INVALID_RESPONSE := "INVALID_RESPONSE"
const CODE_OK := "OK"
const CODE_PROCESSING_FAILED := "PROCESSING_FAILED"
const CODE_REMOTE_AUDIO_ERROR := "REMOTE_AUDIO_ERROR"
const CODE_SAVE_FAILED := "SAVE_FAILED"
const CODE_SEND_CANCELLED := "SEND_CANCELLED"
const CODE_SEND_REJECTED := "SEND_REJECTED"
const CODE_STOPPED := "STOPPED"
const CODE_STORAGE_UNAVAILABLE := "STORAGE_UNAVAILABLE"
const CODE_TTS_CANCELLED := "TTS_CANCELLED"
const CODE_TTS_EMPTY := "TTS_EMPTY"
const CODE_TTS_STREAM_ERROR := "TTS_STREAM_ERROR"
const PHASE_IDLE := "idle"
const PHASE_READY := "ready"
const PHASE_AUTH_REJECTED := "auth_rejected"

const STREAM_SAVE_MS := 500
const MAX_PENDING_HISTORY := 128
const MAX_TYPING_LENGTH := 4096
const PAYLOAD_ENVELOPE_BYTES := 1024
const MAX_PAYLOAD_BYTES := Defaults.MAX_PACKET_BYTES - PAYLOAD_ENVELOPE_BYTES
const TOUCH_INTERVAL_MS := 1000
const MILLISECONDS_PER_SECOND := 1000.0
## 服务端认可的触摸部位；其余输入直接丢弃，不计入触摸次数。
const TOUCH_AREAS: Array[String] = ["头", "手", "身体"]
var _transport: WebSocketTransport
var _media: ReplyAudio
var _user_audio: UserAudioPlayer
var _logger: ClientLog
var _messages: Array[Dictionary] = []
var _by_id: Dictionary[String, Dictionary] = {}
var _replies: Dictionary[String, Dictionary] = {}
var _finished: Dictionary[String, bool] = {}
var _interrupted_before_tail: Dictionary[String, bool] = {}
var _logged_replies: Dictionary[String, bool] = {}
var _deferred_committed: Dictionary[String, Dictionary] = {}
var _state: Dictionary = _initial_state()
var _session_generation := 0
var _connection_generation := 0
var _history: HistorySync
var _delivery: MessageDelivery
var _reading: ReadingPositionStore
var _images: HistoryImageSource
var _models: ModelExecutor
var _touch_areas: Array[String] = []
var _touch_count := 0
var _last_touch_ms := -TOUCH_INTERVAL_MS
var _is_typing := false
var _persistence: MessagePersistence
var _history_root := ""
var _media_migration: PythonMediaMigrationPort
var _avatar_source: AvatarSync


func _init(
	transport: WebSocketTransport,
	logger: ClientLog,
	media: ReplyAudio = null,
	history: HistorySync = null,
	reading: ReadingPositionStore = null,
	images: HistoryImageSource = null,
	models: ModelExecutor = null,
	persistence: MessagePersistence = null
) -> void:
	_transport = transport
	_logger = logger
	_models = models
	_persistence = persistence
	_history = history
	_reading = reading
	_media = media if media != null else ReplyAudio.new(logger)
	_images = images if images != null else HistoryImageSource.new()
	_delivery = MessageDelivery.new(
		transport,
		history,
		persistence,
		logger,
		func() -> Dictionary: return _by_id,
		func() -> Dictionary: return _state,
		_model_types
	)
	_bind_delivery()
	_bind_models()
	_bind_media()
	_bind_transport()
	_bind_history()
	_bind_images()
	message_changed.connect(_update_reading)


func _exit_tree() -> void:
	stop()


func _ready() -> void:
	for child: Node in [_models, _media, _user_audio, _transport, _history, _images]:
		if child != null and child.get_parent() == null:
			add_child(child)


func _notification(what: int) -> void:
	if what == NOTIFICATION_APPLICATION_FOCUS_IN or what == NOTIFICATION_APPLICATION_RESUMED:
		if _history != null and _state.phase == PHASE_READY:
			_history.check_latest()
	if what == NOTIFICATION_PREDELETE:
		for child: Node in [_models, _media, _user_audio, _transport, _history, _images]:
			if is_instance_valid(child) and child.get_parent() == null:
				child.free()


static func _initial_state() -> Dictionary:
	return {"phase": PHASE_IDLE, "code": "", "thinking": false, "speaking": false}


static func _initial_reply_state(timestamp: float) -> Dictionary:
	return {
		"text": "",
		"expression": "",
		"display": true,
		"final": false,
		"audio_error": false,
		"received_audio": false,
		"received_audio_chars": 0,
		"played": false,
		"ephemeral": false,
		"timestamp": timestamp
	}


static func _copy_media(raw: Variant) -> Array[Dictionary]:
	var media: Array[Dictionary] = []
	if raw is Array:
		for item in raw:
			if item is Dictionary:
				media.append(item.duplicate(true))
	return media


func start(session: Dictionary) -> Error:
	stop()
	var scope := AccountScope.cache_key(session)
	if scope.is_empty():
		return ERR_INVALID_PARAMETER
	# 先校验并建立 transport，再启动账号级历史/媒体/模型服务；transport 失败不得留下账号资源。
	var transport_result: Error = _transport.start(session)
	if transport_result != OK:
		_transport.stop()
		return transport_result
	if _models != null:
		_models.start()
	if _reading != null:
		_reading.start_for_scope(scope)
	if _images != null:
		_images.start(session)
	var scope_result: Error = _media.set_scope(scope)
	if scope_result != OK:
		stop()
		return scope_result
	if _user_audio != null:
		_user_audio.start(session)
	if _history != null:
		_delivery.set_waiting_history(true)
		_history.start(_history_session(session))
	return OK


## 历史库根目录由装配层给；作用域始终由账号派生，调用方不必重复拼。
func set_history_root(path: String) -> void:
	_history_root = path


## 退出账号时停止旧端导入，避免将后台任务带入下一次登录。
func set_media_migration(migration: PythonMediaMigrationPort) -> void:
	_media_migration = migration


## 迁移落盘后让气泡重新问一次缓存：播放条不会因为早先的空结果一直缺席。
func refresh_message_audio(ids: Array[String]) -> void:
	if _media != null:
		_media.forget_audio(ids)


## 图片导入落盘后让气泡重新读取缓存；未加载的 id 由下次 ensure 自然命中。
func refresh_message_images(ids: Array[String]) -> void:
	if _images != null:
		_images.refresh(ids)


func set_typing(is_active: bool, text_length: int = 0) -> Error:
	var is_next_typing := is_active and text_length > 0
	if is_next_typing == _is_typing and (not is_next_typing or text_length == 0):
		return OK
	_is_typing = is_next_typing
	if _state.get("phase", "") != PHASE_READY:
		return OK
	var length := clampi(text_length, 0, MAX_TYPING_LENGTH) if is_next_typing else 0
	var id: String = _transport.send_event("user_typing", {"text_length": length}, false)
	return OK if not id.is_empty() else ERR_UNAVAILABLE


func send_text(text: String) -> String:
	if text.strip_edges().is_empty() or _state.get("phase", "") in [PHASE_IDLE, PHASE_AUTH_REJECTED]:
		return ""
	# 正在输入仅为提示状态，发送失败不影响消息发送主链路。
	var _typing_err: Error = set_typing(false)
	var message := _make_local_message("text", text)
	return _queue_or_send(message, "user_text", {"message": text})


func send_image(bytes: PackedByteArray, mime: String) -> String:
	if _state.get("phase", "") in [PHASE_IDLE, PHASE_AUTH_REJECTED]:
		return ""
	var attachment := Attachment.decode_bytes(bytes, mime)
	if not bool(attachment.get("ok", false)):
		var code := str(attachment.get("code", CODE_INVALID_IMAGE))
		_on_system_error_reported(code, "", _attachment_error_detail(code))
		return ""
	var image_bytes: PackedByteArray = attachment.get("bytes", PackedByteArray())
	var payload := {
		"image_base64": Marshalls.raw_to_base64(image_bytes),
		"mime_type": str(attachment.get("mime", "")),
	}
	var id := _queue_or_send(_make_local_message("image", ""), "user_image", payload)
	if id.is_empty():
		return ""
	# store_local 失败已由 HistoryImageCache 内部记录（CACHE_WRITE_FAILED）。
	var _image_store_err: Error = _images.store_local(id, image_bytes)
	_clear_image_error()
	return id


func set_image_selecting(is_active: bool) -> void:
	if _state.get("phase", "") == PHASE_READY:
		_transport.send_event("user_image_selecting" if is_active else "user_image_selecting_cancel", {}, false)


func record_touch(areas: Array[String]) -> void:
	if _state.get("phase", "") != PHASE_READY or bool(_media.get_state().get("is_playing", false)):
		_touch_areas.clear()
		_touch_count = 0
		return
	var has_valid_area := false
	for area in areas:
		if area in TOUCH_AREAS:
			has_valid_area = true
			if not _touch_areas.has(area):
				_touch_areas.append(area)
	if not has_valid_area:
		return
	_touch_count += 1
	var now := Time.get_ticks_msec()
	if now - _last_touch_ms < TOUCH_INTERVAL_MS:
		return
	(
		_transport
		. send_event(
			"user_touch",
			{
				"touch_area": _touch_areas.duplicate(),
				"touch_count": _touch_count,
				"time_since_last_sent_touch": (now - _last_touch_ms) / MILLISECONDS_PER_SECOND,
			},
			false
		)
	)
	_last_touch_ms = now
	_touch_count = 0
	_touch_areas.clear()


func get_messages() -> Array[Dictionary]:
	return _messages.duplicate(true)


## UI 只读视图：浅拷贝避免每个流式分片都深拷贝整份消息正文。
## 调用方不得修改返回的 Dictionary；需要独立快照时仍用 get_messages()。
func get_messages_view() -> Array[Dictionary]:
	return _messages.duplicate()


func get_state() -> Dictionary:
	var result := _state.duplicate(true)
	result["history"] = get_history_state()
	return result


## 头像源由装配层给出；这里只转发，不参与消息状态，所以不改动 message_changed 信号。
func set_avatar(source: AvatarSync) -> void:
	if _avatar_source != null and _avatar_source.avatar_changed.is_connected(_on_avatar_source_changed):
		_avatar_source.avatar_changed.disconnect(_on_avatar_source_changed)
	_avatar_source = source
	if source != null:
		source.avatar_changed.connect(_on_avatar_source_changed)
		_on_avatar_source_changed("user", source.get_texture("user"))
		_on_avatar_source_changed("agent", source.get_texture("agent"))


func get_user_avatar() -> Texture2D:
	return _avatar_source.get_texture("user") if _avatar_source != null else null


func get_agent_avatar() -> Texture2D:
	return _avatar_source.get_texture("agent") if _avatar_source != null else null


func set_volume(value: float) -> void:
	_media.set_volume(value)


func set_auto_play(is_enabled: bool) -> void:
	_media.set_auto_play(is_enabled)


func set_playback_speed(speed: float) -> void:
	_media.set_playback_speed(speed)


func pause_voice() -> void:
	_media.pause_active_audio()


func get_audio_state() -> Dictionary:
	return _media.get_state()


func stop_voice() -> void:
	_media.stop_current()


func cancel_connection() -> void:
	for id in _delivery.get_outgoing_ids():
		if (
			_by_id.has(id)
			and _by_id[id].get("status", "") in [MessageDelivery.STATUS_PENDING, MessageDelivery.STATUS_WAITING_HISTORY]
		):
			_delivery.mark_failed_async(_by_id[id], CODE_CANCELLED)
	_delivery.clear_pending()
	_transport.cancel_connection()


## 导出会解除服务端的聊天绑定。只重建连接，不停止本地历史、待发队列和媒体服务。
func reconnect_after_export() -> void:
	if _state.phase == PHASE_READY:
		retry_connection()


func retry_connection() -> void:
	_transport.retry_connection()


func stop() -> void:
	_session_generation += 1
	if _is_typing and _state.get("phase", "") == PHASE_READY:
		_transport.send_event("user_typing", {"text_length": 0}, false)
	_is_typing = false
	_touch_areas.clear()
	_touch_count = 0
	_last_touch_ms = -TOUCH_INTERVAL_MS
	if _models != null:
		_models.stop()
	if _images != null:
		_images.stop()
	if _media_migration != null:
		_media_migration.stop()
	# 先将待发消息持久化为失败，再让 delivery 失效并清空消息关联。
	_fail_pending_history()
	_transport.stop()
	_delivery.reset_session()
	if _history != null:
		_history.stop()
	if _reading != null:
		_reading.start_for_scope("")
	if _user_audio != null:
		_user_audio.stop()
	var _scope_reset_err: Error = _media.set_scope("")
	_messages.clear()
	_by_id.clear()
	_replies.clear()
	_finished.clear()
	_interrupted_before_tail.clear()
	_logged_replies.clear()
	_deferred_committed.clear()
	_state = _initial_state()
	message_changed.emit()
	state_changed.emit(get_state())


func get_message_audio(id: String) -> Dictionary:
	return _media.get_message_audio(id)


func replay(id: String) -> Error:
	if not _by_id.has(id) or _by_id[id].get("role", "") != "assistant":
		return ERR_DOES_NOT_EXIST
	if _user_audio != null:
		_user_audio.interrupt()
	return _media.replay(id)


func pause_replay() -> void:
	_media.pause_replay()


func resume_replay() -> void:
	_media.resume_replay()


func stop_replay() -> void:
	_media.stop_replay()


## 历史用户语音：只返回已发生的状态；首次点击播放时才查缓存/下载。
func get_user_audio(id: String) -> Dictionary:
	return _user_audio.get_state(id) if _user_audio != null else {}


func play_user_audio_async(id: String, should_ignore_cache: bool = false) -> Dictionary:
	if _user_audio == null:
		return {}
	return await _user_audio.play_async(id, should_ignore_cache)


func stop_user_audio() -> void:
	if _user_audio != null:
		_user_audio.stop()


func clear_cache(scope: String, clear_history: bool) -> Error:
	if clear_history:
		var result := await _clear_confirmed_history(scope)
		if result != OK:
			return result
	_images.cancel_downloads()
	_user_audio.cancel_downloads()
	return OK


func _clear_confirmed_history(scope: String) -> Error:
	if _history == null or not _replies.is_empty():
		return ERR_BUSY
	var confirmed: Array[String] = []
	for message in _messages:
		var completed: bool = message.get("status") in ["sent", "received"] and message.get("stream_complete", true)
		if message.get("id_source") == "server" or completed:
			confirmed.append(str(message.id))
	var result := await _history.clear_history_async(scope)
	if result != OK:
		return result
	for id in confirmed:
		_by_id.erase(id)
	_messages = _messages.filter(func(message: Dictionary) -> bool: return _by_id.has(str(message.id)))
	message_changed.emit()
	return OK


func get_history_state() -> Dictionary:
	if _history != null:
		return _history.get_state()
	return {"phase": HistorySync.HistoryPhase.IDLE, "code": "", "count": 0, "incomplete": false}


func retry_history() -> void:
	if _history != null:
		_history.retry()


func skip_history() -> void:
	if _history != null:
		_history.skip()


func reset_history_storage() -> void:
	if _history != null:
		_history.reset_storage_async()


func load_older_history() -> void:
	if _history != null:
		_history.load_older()


func unsaved_count() -> int:
	return 0 if _persistence == null else int(_persistence.unsaved_count())


## 关闭前的准备：停止新增网络请求，并收口流式待写。
func prepare_close() -> void:
	# 关闭阶段清理输入状态，失败不影响关闭落盘流程。
	var _typing_err: Error = set_typing(false)
	if _history != null:
		_history.pause_catchup(true)


func close_persistence_async() -> Dictionary:
	if _persistence == null:
		return Result.ok()
	return await _persistence.flush_async()


## 用户手动重试：只接受本地失败记录，sending/sent 永不重发。
func retry_message_async(id: String) -> bool:
	return await _delivery.retry_message_async(id)


## 删除本地失败记录；服务器确认过的历史不允许从这里删除。
func delete_message_async(id: String) -> bool:
	if not _by_id.has(id) or str(_by_id[id].get("id_source", "")) != "local":
		return false
	if _persistence != null:
		var generation := _session_generation
		var deleted: Dictionary = await _persistence.delete_local_async(id)
		if generation != _session_generation or not _by_id.has(id):
			return false
		if not bool(deleted.get("ok", false)):
			return false
	_by_id.erase(id)
	_delivery.remove_message(id)
	for index in range(_messages.size() - 1, -1, -1):
		if str(_messages[index].get("id", "")) == id:
			_messages.remove_at(index)
			break
	message_changed.emit()
	return true


func get_reading_state() -> Dictionary:
	return (
		_reading.get_state()
		if _reading != null
		else {"pending": true, "manual": false, "located": false, "target_id": "", "reason": ""}
	)


func note_read_interaction() -> void:
	if _reading != null:
		_reading.note_interaction()


func reading_located() -> void:
	if _reading != null:
		_reading.note_located()


## “回到最新”优先于未读定位：消费目标后，后续自动定位不得再把用户拉回旧消息。
func dismiss_unread() -> void:
	if _reading != null:
		_reading.dismiss()


func report_visible_messages(ids: Array[String], is_foreground: bool) -> void:
	if _reading != null:
		var error: Error = _reading.report_visible(ids, is_foreground)
		if error != OK:
			_on_system_error_reported(CODE_SAVE_FAILED, "", error_string(error))


func request_message_image(id: String, should_retry: bool = false) -> void:
	var message: Dictionary = _by_id.get(id, {})
	if _images == null or message.get("type") != "image":
		return
	if str(message.get("id_source", "server")) == "local":
		_images.ensure_local(id, _pending_image(id))
	elif should_retry:
		_images.retry(id)
	else:
		_images.ensure_loaded(id)


func get_message_image(id: String) -> Dictionary:
	return (
		_images.get_state(id)
		if _images != null
		else {"status": PHASE_IDLE, "texture": null, "original_size": Vector2i.ZERO, "code": ""}
	)


func _pending_image(id: String) -> String:
	var entry := _delivery.get_outgoing_entry(id)
	return str(entry.get("payload", {}).get("image_base64", ""))


func preview_message_image(id: String) -> Texture2D:
	if _images == null or _by_id.get(id, {}).get("type") != "image":
		return null
	return _images.preview(id, _pending_image(id))


func preview_message_visual(id: String) -> Variant:
	if _images == null or _by_id.get(id, {}).get("type") != "image":
		return null
	return _images.preview_visual(id, _pending_image(id))


func _history_session(session: Dictionary) -> Dictionary:
	var next := session.duplicate(true)
	next["history_root"] = str(next.get("history_root", _history_root))
	next["scope"] = AccountScope.cache_key(session)
	return next


func _make_local_message(kind: String, text: String) -> Dictionary:
	return {
		"id": MessageUUID.create(),
		"id_source": "local",
		"origin": "local",
		"role": "user",
		"type": kind,
		"text": text,
		"timestamp": Time.get_unix_time_from_system(),
		"status":
		(
			MessageDelivery.STATUS_PENDING
			if not _delivery.is_waiting_history()
			else MessageDelivery.STATUS_WAITING_HISTORY
		),
		"code": "",
		"content_origin": "local",
		"stream_complete": true,
	}


func _queue_or_send(message: Dictionary, event_type: String, payload: Dictionary) -> String:
	if not _delivery.is_waiting_history():
		return _send_now(message, event_type, payload)
	if _delivery.get_pending_count() >= MAX_PENDING_HISTORY:
		_on_system_error_reported(
			CODE_SEND_REJECTED, "", "waiting-history queue is full (%s messages)" % MAX_PENDING_HISTORY
		)
		return ""
	if _too_large(payload):
		_on_system_error_reported(
			CODE_SEND_REJECTED, "", "message exceeds the %s byte payload limit" % MAX_PAYLOAD_BYTES
		)
		return ""
	message["status"] = MessageDelivery.STATUS_WAITING_HISTORY
	var entry := {"event": event_type, "payload": payload.duplicate(true)}
	_delivery.queue_pending(str(message.get("id", "")), entry)
	var accepted := _accept_local(message)
	_delivery.persist_and_deliver_async(message, entry)
	return accepted


func _send_now(message: Dictionary, event_type: String, payload: Dictionary) -> String:
	var entry := {"event": event_type, "payload": payload.duplicate(true)}
	_delivery.set_outgoing_entry(str(message.get("id", "")), entry)
	message["status"] = MessageDelivery.STATUS_PENDING
	var accepted := _accept_local(message)
	# 先落本地尾部，提交成功后才允许网络发送。
	_delivery.persist_and_deliver_async(message, entry)
	return accepted


# 本地尾部提交 → 视 boundary 状态立即发送或继续排队。


func _accept_local(message: Dictionary) -> String:
	var id := str(message.get("id", ""))
	_messages.append(message)
	_by_id[id] = message
	_logger.record_as("business", "message_queued", {"reply_id": id, "phase": "queued", "code": CODE_OK})
	var raw_text: Variant = message.get("text", "")
	(
		_logger
		. record_as(
			"system",
			"state_snapshot",
			{
				"level": ModuleLogger.LEVEL_DEBUG,
				"data":
				{
					"kind": str(message.get("type", "")),
					"text_chars": str(raw_text).length() if raw_text is String else 0,
					"has_image": message.get("image") != null,
				}
			}
		)
	)
	message_changed.emit()
	return id


func _too_large(payload: Dictionary) -> bool:
	var text: Variant = payload.get("message")
	return text is String and text.to_utf8_buffer().size() > MAX_PAYLOAD_BYTES


func _clear_image_error() -> void:
	if not (
		_state.get("code", "")
		in [CODE_INVALID_IMAGE, CODE_IMAGE_FORMAT, CODE_IMAGE_DIMENSIONS, CODE_IMAGE_TOO_LARGE, CODE_SEND_REJECTED]
	):
		return
	_state["code"] = ""
	state_changed.emit(get_state())


func _on_avatar_source_changed(side: String, texture: Texture2D) -> void:
	if side == "agent":
		agent_avatar_changed.emit(texture)
	else:
		user_avatar_changed.emit(texture)


# 退出时还没获得发送机会的本地消息不能悄悄消失：标记失败并保留在缓存，
# 下次登录由历史库恢复为“发送失败”，而不是永远显示 waiting_history。
func _fail_pending_history() -> void:
	for id in _delivery.get_pending_ids():
		if not _by_id.has(id):
			continue
		_by_id[id]["status"] = MessageDelivery.STATUS_FAILED
		_by_id[id]["code"] = CODE_SEND_CANCELLED
		_delivery.erase_pending(id)
		_persist_status(id)


func _on_transport_state_changed(connection: Dictionary) -> void:
	_logger.record_as(
		"business",
		"connection_state",
		{
			"phase": connection.get("phase", "unknown"),
			"code": connection.get("code", ""),
			"reason": "connection",
			"level":
			ModuleLogger.LEVEL_WARN if connection.get("code", "") not in ["", CODE_OK] else ModuleLogger.LEVEL_INFO
		}
	)
	var was_ready: bool = _state.phase == PHASE_READY
	_state["phase"] = connection.get("phase", "")
	_state["code"] = connection.get("code", "")
	if connection.get("phase", "") != PHASE_READY:
		_is_typing = false
		_touch_areas.clear()
		_touch_count = 0
		_state["thinking"] = false
		_connection_generation += 1
		for id in _replies:
			_finished[id] = true
			if _history != null and not _by_id.has(id):
				_history.revisit_unshown(int(_replies[id].get("skipped_index", -1)))
		_replies.clear()
		_interrupted_before_tail.clear()
		_deferred_committed.clear()
		_media.reset()
	else:
		if _history != null and not was_ready:
			_history.check_latest()
		_delivery.release_pending_sends_async()
	state_changed.emit(get_state())


func _receive_committed_async(payload: Dictionary) -> void:
	var generation := _session_generation
	var connection := _connection_generation
	if _history != null:
		var saved: Dictionary = await _history.apply_committed_async(payload)
		# 旧连接的写盘结果可留在库中，但不再进入新连接的逐句播放队列。
		if generation != _session_generation or connection != _connection_generation:
			return
		if not saved.get("ok", false) and saved.get("code", "") != CODE_STORAGE_UNAVAILABLE:
			return
	var item: Variant = payload.get("item")
	if item is Dictionary:
		_dispatch_committed_item(item)


func _dispatch_committed_item(item: Dictionary) -> void:
	var uuid := str(item.get("uuid", ""))
	if _replies.has(uuid):
		var reply: Dictionary = _replies[uuid]
		if not bool(reply.get("display", true)):
			return
		if not bool(reply.get("presented", false)):
			reply["committed"] = item.duplicate(true)
			return
	# assistant 的 committed 只进历史缓存，不能越过逐句展示门控；
	# 用户消息没有 agent_message 回放，必须在本地回显被对账删除后立刻补上正式行。
	if _by_id.has(uuid) or str(item.get("source", "")) == "user":
		_merge_committed_item(item)
	else:
		_remember_committed(item)


func _remember_committed(item: Dictionary) -> void:
	var uuid := str(item.get("uuid", ""))
	if uuid.is_empty():
		return
	if _deferred_committed.size() >= 64:
		_deferred_committed.erase(_deferred_committed.keys()[0])
	_deferred_committed[uuid] = item.duplicate(true)


func _merge_committed_item(item: Dictionary, append_missing: bool = true) -> void:
	var uuid := str(item.get("uuid", ""))
	var index := JsonNumber.parse_index(item.get("index"))
	if uuid.is_empty() or index < 0:
		return
	var message: Dictionary = _by_id.get(uuid, {})
	if message.is_empty():
		if not append_missing:
			return
		message = {
			"id": uuid,
			"id_source": "server",
			"origin": "history",
			"role": "user" if str(item.get("source", "")) == "user" else "assistant",
			"type": str(item.get("type", "text")),
			"text": str(item.get("content", "")),
			"timestamp": str(item.get("timestamp", "")),
			"history": true,
			"status": "received",
			"code": "",
			"index": index,
			"history_epoch": str(item.get("history_epoch", "")),
			"media": _copy_media(item.get("media")),
		}
		_by_id[uuid] = message
		_messages.append(message)
	else:
		message["id_source"] = "server"
		message["origin"] = "history"
		message["text"] = str(item.get("content", message.get("text", "")))
		message["type"] = str(item.get("type", message.get("type", "text")))
		message["timestamp"] = str(item.get("timestamp", message.get("timestamp", "")))
		message["index"] = index
		message["history_epoch"] = str(item.get("history_epoch", message.get("history_epoch", "")))
		message["media"] = _copy_media(item.get("media"))
	if _history != null:
		_history.mark_presented(index)
	message_changed.emit()


func _processing_failed(payload: Dictionary) -> void:
	var uuid := str(payload.get("message_uuid", ""))
	var request_id := str(payload.get("client_request_id", ""))
	for id in _by_id:
		var message: Dictionary = _by_id[id]
		if (
			(not uuid.is_empty() and str(message.get("server_uuid", "")) == uuid)
			or (not request_id.is_empty() and str(message.get("client_request_id", "")) == request_id)
		):
			_delivery.mark_failed_async(message, str(payload.get("code", CODE_PROCESSING_FAILED)))
			return
	_on_system_error_reported(str(payload.get("code", CODE_PROCESSING_FAILED)))


func _on_model_error_reported(message: String) -> void:
	_logger.record_as("business", "message_error", {
		"code": "LLM_CLIENT_ERROR", "phase": "error", "level": ModuleLogger.LEVEL_ERROR,
	})
	model_error_reported.emit(message)


func _on_system_error_reported(code: String, reply_id: String = "", detail: String = "") -> void:
	var fields := {"code": code, "detail": detail, "phase": "error", "level": ModuleLogger.LEVEL_ERROR}
	if not reply_id.is_empty():
		fields["reply_id"] = reply_id
	_logger.record_as("business", "message_error", fields)
	_state["code"] = code
	state_changed.emit(get_state())


func _on_transport_event_received(event: Dictionary) -> void:
	var raw_payload: Variant = event.get("payload")
	if not raw_payload is Dictionary:
		_on_system_error_reported(CODE_INVALID_RESPONSE, "", "event payload is not a dictionary")
		return
	var payload: Dictionary = raw_payload
	match str(event.get("type", "")):
		"agent_state_changed":
			if payload.get("state") in ["thinking", "waiting"]:
				_state["thinking"] = payload.get("state") == "thinking"
				state_changed.emit(get_state())
		"agent_message":
			_receive_reply(payload, event.get("ts"))
		"llm_request":
			if _models != null:
				# 执行器按自己的代际丢弃停止后的结果。
				_models.submit_async(payload)
		"llm_cancel":
			if _models != null:
				_models.cancel(str(payload.get("request_id", "")))
		"message.committed":
			_receive_committed_async(payload)
		"history.changed":
			if _history != null:
				_history.resync()
		"message.processing_failed":
			_processing_failed(payload)


func _receive_reply(payload: Dictionary, event_timestamp: Variant = null) -> void:
	var id: Variant = payload.get("uuid")
	if not id is String or id.is_empty() or (payload.get("text") != null and not payload.get("text", "") is String):
		_on_system_error_reported(CODE_INVALID_RESPONSE, "", "agent_message is missing a valid uuid or text")
		return
	if _interrupted_before_tail.has(id):
		if payload.get("is_final_package") == true:
			_interrupted_before_tail.erase(id)
			if _requires_playback(payload):
				_transport.report_playback(id, "stopped")
		return
	if _finished.has(id):
		return
	if not _replies.has(id):
		_replies[id] = _initial_reply_state(_reply_timestamp(event_timestamp))
	var reply: Dictionary = _replies[id]
	_track_reply_audio(reply, payload)
	_log_reply(id, payload, reply)
	reply["ephemeral"] = reply.get("ephemeral", false) or payload.get("is_ephemeral", false) == true
	if reply.get("final", false):
		return
	reply["playback_required"] = _requires_playback(payload)
	_update_reply(reply, payload)
	(
		_media
		. append_reply_audio(
			id,
			str(payload.get("audio", "")) if payload.get("audio") is String else "",
			{
				"is_final": bool(reply.get("final", false)),
				"has_audio_error": bool(reply.get("audio_error", false)),
				"is_ephemeral": payload.get("is_ephemeral", false) == true,
				"detail": str(payload.get("error_detail", "")),
			}
		)
	)
	_present_replies()


func _track_reply_audio(reply: Dictionary, payload: Dictionary) -> void:
	var audio: Variant = payload.get("audio")
	if not audio is String:
		return
	var chars := str(audio).length()
	if chars <= 0:
		return
	reply["received_audio"] = true
	reply["received_audio_chars"] = int(reply.get("received_audio_chars", 0)) + chars


static func _requires_playback(payload: Dictionary) -> bool:
	return (
		payload.get("is_final_package") == true and payload.get("playback_required") == true
		and not payload.get("audio_error", false)
	)


func _on_media_playback_finished(id: String, code: String) -> void:
	if not _replies.has(id) or _replies[id].played:
		return
	_replies[id]["played"] = true
	var detail := str(_media.get_message_audio(id).get("detail", ""))
	if not detail.is_empty():
		_replies[id]["audio_detail"] = detail
	if not code.is_empty() and code not in [CODE_STOPPED, ReplyAudio.SKIPPED]:
		_replies[id]["audio_error"] = true
		_replies[id]["audio_code"] = CODE_REMOTE_AUDIO_ERROR if code == CODE_REMOTE_AUDIO_ERROR else CODE_AUDIO_ERROR
	_present_replies.call_deferred()
	# 解码失败和用户中断可能早于服务端的尾包。此时必须等到尾包明确要求回执。
	if not _replies[id].final:
		_interrupted_before_tail[id] = true
	elif _replies[id].playback_required:
		var outcome := "completed" if code.is_empty() else "stopped"
		_transport.report_playback(id, "skipped" if code == ReplyAudio.SKIPPED else outcome)


func _present_replies() -> void:
	for id in _replies.keys():
		var reply: Dictionary = _replies[id]
		if _present_message(id, reply) and not bool(reply.get("presented", false)):
			reply["presented"] = true
			_merge_pending_committed(reply)
		if not reply.get("expression", "").is_empty():
			var expression := str(reply.get("expression", ""))
			expression_requested.emit(expression)
			_logger.record_as(
				"business",
				"reply_expression",
				{
					"reply_id": id,
					"detail": expression,
					"level": ModuleLogger.LEVEL_INFO,
				}
			)
			reply["expression"] = ""
		_report_reply_audio_error(id, reply)
		if not reply.get("played", false):
			_media.play_reply(id)
			break
		_finished[id] = true
		_replies.erase(id)


# 正式回复按服务器 UUID 原位更新，临时消息只进内存。
func _present_message(id: String, reply: Dictionary) -> bool:
	if not reply.get("display", true) or reply.get("text", "").is_empty():
		return false
	var message: Dictionary = _upsert_reply_message(id, reply)
	if _deferred_committed.has(id):
		var item: Dictionary = _deferred_committed[id]
		_deferred_committed.erase(id)
		_merge_committed_item(item)
	_save_reply(message, reply)
	message_changed.emit()
	return true


func _merge_pending_committed(reply: Dictionary) -> void:
	var item: Variant = reply.get("committed")
	if not item is Dictionary:
		return
	reply.erase("committed")
	_merge_committed_item(item)


func _upsert_reply_message(id: String, reply: Dictionary) -> Dictionary:
	if not _by_id.has(id):
		var message := {
			"id": id,
			"id_source": "server",
			"origin": "live",
			"role": "assistant",
			"type": "text",
			"text": reply.get("text", ""),
			"timestamp": reply.get("timestamp", 0.0),
			"status": "received",
			"code": "",
			"is_ephemeral": reply.get("ephemeral", false),
			"content_origin": "live",
			"stream_complete": reply.get("final", false)
		}
		_by_id[id] = message
		_messages.append(message)
		return message
	var existing: Dictionary = _by_id[id]
	existing["text"] = reply.get("text", "")
	existing["is_ephemeral"] = reply.get("ephemeral", false)
	existing["stream_complete"] = reply.get("final", false)
	return existing


# 流式正文最多每 500 毫秒落一次；结束包立即落；临时消息从不落。
func _save_reply(message: Dictionary, reply: Dictionary) -> void:
	if _persistence == null or message.get("is_ephemeral", false):
		return
	var now := Time.get_ticks_msec()
	if not message.get("stream_complete", true) and now - int(reply.get("saved_ms", 0)) < STREAM_SAVE_MS:
		return
	reply["saved_ms"] = now
	_persistence.save_live(message.duplicate(true))


func _report_reply_audio_error(id: String, reply: Dictionary) -> void:
	if not reply.get("audio_error", false) or reply.get("error_reported", false):
		return
	reply["error_reported"] = true
	_on_system_error_reported(reply.get("audio_code", CODE_AUDIO_ERROR), id, str(reply.get("audio_detail", "")))


func _reply_timestamp(raw: Variant) -> float:
	if (raw is int or raw is float) and is_finite(float(raw)) and raw > 0:
		return float(raw) / MILLISECONDS_PER_SECOND
	return Time.get_unix_time_from_system()


func _on_history_send_boundary_released() -> void:
	_delivery.set_waiting_history(false)
	_delivery.release_pending_sends_async()


func _on_history_local_history_loaded(messages: Array[Dictionary]) -> void:
	var next_messages: Array[Dictionary] = []
	var next_by_id: Dictionary[String, Dictionary] = {}
	_merge_history_page(messages, next_messages, next_by_id)
	_append_local_tail(next_messages, next_by_id)
	_messages = next_messages
	_by_id = next_by_id
	_adopt_restored_local(messages)
	message_changed.emit()


# 重启后恢复本地尾部的发送意图：pending 与 waiting_history 继续等待 boundary，
# failed 保留原状态供用户手动重试；sending 已由存储层转成 failed。
func _adopt_restored_local(messages: Array[Dictionary]) -> void:
	for message in messages:
		if str(message.get("id_source", "")) != "local":
			continue
		var payload: Variant = message.get("payload", {})
		if not payload is Dictionary or not payload.has("event"):
			continue
		var id := str(message.get("id", ""))
		_delivery.set_outgoing_entry(id, payload)
		if str(message.get("status", "")) in [MessageDelivery.STATUS_PENDING, MessageDelivery.STATUS_WAITING_HISTORY]:
			_delivery.queue_pending(id, payload, true)


func _merge_history_page(
	messages: Array[Dictionary], next_messages: Array[Dictionary], next_by_id: Dictionary[String, Dictionary]
) -> void:
	for message in messages:
		var id := str(message.get("id", ""))
		if id.is_empty() or next_by_id.has(id):
			continue
		if _is_awaiting_presentation(id):
			continue
		if _by_id.has(id):
			var existing: Dictionary = _by_id[id]
			if existing.get("timestamp") == null:
				existing["timestamp"] = message.get("timestamp")
			next_messages.append(existing)
			next_by_id[id] = existing
		else:
			next_messages.append(message)
			next_by_id[id] = message


func _append_local_tail(next_messages: Array[Dictionary], next_by_id: Dictionary[String, Dictionary]) -> void:
	# 缓存窗口之外的本地消息保留在末尾，维持用户看到的时间顺序。
	for message in _messages:
		var id := str(message.get("id", ""))
		if id.is_empty() or next_by_id.has(id):
			continue
		if str(message.get("id_source", "")) != "local" and not _delivery.has_pending(id):
			continue
		next_messages.append(message)
		next_by_id[id] = message


func _persist_status(id: String) -> void:
	if not _by_id.has(id):
		return
	_delivery.persist_state_async(_by_id[id])


func _on_history_older_page_received(messages: Array[Dictionary]) -> void:
	var prepend: Array[Dictionary] = []
	for message in messages:
		if _is_awaiting_presentation(str(message.get("id", ""))):
			continue
		if _by_id.has(message.get("id", "")):
			# 历史以 UUID 为唯一身份，不做文本/时间匹配；搬入历史位置时保留实时内容。
			var existing: Dictionary = _by_id[str(message.get("id", ""))]
			existing["timestamp"] = message.get("timestamp", 0.0)
			existing["id_source"] = "server"
			_messages.erase(existing)
			prepend.append(existing)
		else:
			_by_id[str(message.get("id", ""))] = message
			prepend.append(message)
	_messages = prepend + _messages
	message_changed.emit()


# 首屏最新页并入缓存窗口：库里的 timeline_order 已经是权威顺序，已存在的 UUID
# 只原位更新时间，未知行贴到页内下一个锚点之前。整页前插会把更新的本地发送记录和
# 后续回复挤到这一页之前，重启后看起来就像旧消息一直停在最新位置。
func _on_history_page_received(messages: Array[Dictionary]) -> void:
	var pending: Array[Dictionary] = []
	for message in messages:
		if not _by_id.has(message.get("id", "")):
			# 正在等待逐句展示的实时回复由 _present_replies 负责上屏，
			# 历史页此时整批插入会让多条气泡同时出现。
			if _is_awaiting_presentation(str(message.get("id", ""))):
				_replies[message.id]["skipped_index"] = int(message.get("index", -1))
				continue
			pending.append(message)
			continue
		var existing: Dictionary = _by_id[str(message.get("id", ""))]
		existing["timestamp"] = message.get("timestamp", 0.0)
		existing["id_source"] = "server"
		_insert_pending(pending, _message_index(str(message.get("id", ""))))
		pending.clear()
	if not pending.is_empty():
		_insert_pending(pending, _latest_tail(int(pending.back().get("index", -1))))
	message_changed.emit()


# 页内未知的连续一段贴在下一个已知锚点之前；没有后续锚点时落到窗口尾部。
func _insert_pending(pending: Array[Dictionary], index: int) -> void:
	var cursor := maxi(index, 0)
	for message in pending:
		_by_id[str(message.get("id", ""))] = message
		_messages.insert(cursor, message)
		cursor += 1


func _is_awaiting_presentation(id: String) -> bool:
	if id.is_empty() or not _replies.has(id):
		return false
	return not bool(_replies[id].get("presented", false))


# 固定摘要上界之后到达的实时消息也能作为锚点，补取的消息应排在这些新消息之前。
func _latest_tail(last_index: int) -> int:
	var has_server := false
	for i in _messages.size():
		var message := _messages[i]
		if str(message.get("id_source", "server")) == "local":
			continue
		has_server = true
		if last_index >= 0 and int(message.get("index", -1)) > last_index:
			return i
	return _messages.size() if has_server else 0


func _on_history_delivery_reconciled(ids: Array[String]) -> void:
	if ids.is_empty():
		return
	var has_removed := false
	for index in range(_messages.size() - 1, -1, -1):
		var message: Dictionary = _messages[index]
		var id := str(message.get("id", ""))
		if not ids.has(id):
			continue
		if str(message.get("id_source", "")) != "local":
			continue
		_by_id.erase(id)
		_delivery.remove_message(id)
		_messages.remove_at(index)
		has_removed = true
	if has_removed:
		message_changed.emit()


func _message_index(id: String) -> int:
	for index in _messages.size():
		if str(_messages[index].get("id", "")) == id:
			return index
	return -1


func _update_reading() -> void:
	if _reading != null:
		_reading.update_messages(_messages, get_history_state())


func _model_types() -> Array[String]:
	var types: Array[String] = []
	if _models != null:
		types.assign(_models.get_enabled_types())
	return types


func _log_reply(id: String, payload: Dictionary, reply: Dictionary) -> void:
	if _logged_replies.has(id):
		return
	var is_final: bool = payload.get("is_final_package", true) == true
	var has_audio_error: bool = payload.get("audio_error", false) == true
	if not is_final and not has_audio_error:
		return
	_logged_replies[id] = true
	_logger.record_as(
		"business",
		"message_reply_received",
		_reply_log_fields(id, payload, reply, is_final, has_audio_error)
	)


func _reply_log_fields(
	id: String, payload: Dictionary, reply: Dictionary, is_final: bool, has_audio_error: bool
) -> Dictionary:
	# 终包按协议不带 audio，音频在独立分片里；统计整条回复收到过的音频。
	var has_audio: bool = bool(reply.get("received_audio", false))
	var detail := str(payload.get("error_detail", "")) if has_audio_error else ""
	return {
		"reply_id": id,
		"has_audio": has_audio,
		"audio_chars": int(reply.get("received_audio_chars", 0)) if has_audio else 0,
		"final": is_final,
		"audio_error": has_audio_error,
		"phase": "received",
		"code": _reply_code(payload, has_audio_error),
		"detail": detail,
		"level": ModuleLogger.LEVEL_WARN if has_audio_error else ModuleLogger.LEVEL_INFO
	}


func _reply_code(payload: Dictionary, has_audio_error: bool) -> String:
	if not has_audio_error:
		return CODE_OK
	if payload.get("error_code") in [CODE_TTS_EMPTY, CODE_TTS_STREAM_ERROR, CODE_TTS_CANCELLED]:
		return str(payload.get("error_code", ""))
	return CODE_REMOTE_AUDIO_ERROR


func _update_reply(reply: Dictionary, payload: Dictionary) -> void:
	if payload.get("text") is String and not payload.get("text", "").is_empty():
		reply["text"] = payload.get("text", "")
	if payload.get("expression") is String and not payload.get("expression", "").is_empty():
		reply["expression"] = payload.get("expression", "")
	if payload.get("display_in_chat", true) == false:
		reply["display"] = false
	_update_reply_audio(reply, payload)
	if payload.get("is_final_package", true) == true:
		reply["final"] = true


func _update_reply_audio(reply: Dictionary, payload: Dictionary) -> void:
	if payload.get("audio_error", false) != true:
		return
	reply["audio_error"] = true
	reply["audio_code"] = CODE_REMOTE_AUDIO_ERROR
	reply["final"] = true
	if payload.get("error_detail") is String:
		reply["audio_detail"] = payload.get("error_detail", "")


func _attachment_error_detail(code: String) -> String:
	match code:
		CODE_IMAGE_TOO_LARGE:
			return "image exceeds the %s byte attachment limit" % Attachment.MAX_BYTES
		CODE_IMAGE_FORMAT:
			return "unsupported image format"
		CODE_IMAGE_DIMENSIONS:
			return "image dimensions exceed the attachment limits"
		CODE_INVALID_IMAGE:
			return "image could not be decoded"
	return "image attachment rejected: %s" % code


func _bind_delivery() -> void:
	_delivery.delivery_state_changed.connect(func() -> void: message_changed.emit())
	_delivery.system_error_reported.connect(_on_system_error_reported)


func _bind_models() -> void:
	if _models == null:
		return
	_models.model_request_completed.connect(_on_models_response_received)
	_models.stream_delta_received.connect(_on_models_response_received)


func _on_models_response_received(response: Dictionary) -> void:
	# 模型响应没有 server_ack，不加入可靠重发队列。
	_transport.send_direct("llm_response", response)


func _bind_media() -> void:
	_media.playback_finished.connect(_on_media_playback_finished)
	_media.message_audio_changed.connect(
		func(id: String, state: Dictionary) -> void:
			if _by_id.has(id):
				message_audio_changed.emit(id, state)
	)
	_media.mouth_changed.connect(func(value: float) -> void: mouth_changed.emit(value))
	_media.state_changed.connect(_on_media_state_changed)
	_user_audio = UserAudioPlayer.new(_media.get_audio_cache(), _logger, _media, null, _media.get_decoder_factory())
	_user_audio.playback_state_changed.connect(
		func(id: String, state: Dictionary) -> void: user_audio_changed.emit(id, state)
	)


func _on_media_state_changed(state: Dictionary) -> void:
	var is_playing := bool(state.get("is_playing", false))
	if is_playing:
		_touch_areas.clear()
		_touch_count = 0
		_user_audio.interrupt()
	_state["speaking"] = is_playing
	state_changed.emit(get_state())


func _bind_transport() -> void:
	_transport.state_changed.connect(_on_transport_state_changed)
	_transport.delivery_changed.connect(_delivery.on_transport_delivery_changed_async)
	_transport.receipt_received.connect(_delivery.on_transport_receipt_received_async)
	_transport.event_received.connect(_on_transport_event_received)
	_transport.system_error_reported.connect(_on_system_error_reported)
	_transport.model_error_reported.connect(_on_model_error_reported)


func _bind_history() -> void:
	if _history == null:
		return
	_history.page_received.connect(_on_history_page_received)
	_history.older_page_received.connect(_on_history_older_page_received)
	_history.local_history_loaded.connect(_on_history_local_history_loaded)
	_history.delivery_reconciled.connect(_on_history_delivery_reconciled)
	_history.send_boundary_released.connect(_on_history_send_boundary_released)
	_history.history_epoch_changed.connect(_user_audio.set_history_epoch)
	_history.state_changed.connect(
		func(_value: Dictionary) -> void:
			_update_reading()
			state_changed.emit(get_state())
	)


func _bind_images() -> void:
	_images.history_image_state_changed.connect(
		func(id: String, state: Dictionary) -> void: message_image_changed.emit(id, state)
	)
