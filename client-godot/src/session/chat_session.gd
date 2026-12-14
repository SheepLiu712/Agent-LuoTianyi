extends Node
## 单账号聊天会话：装配消息投递、历史、媒体与阅读状态，并向 UI 提供稳定门面。

signal message_audio_changed(id: String, state: Dictionary)
signal message_image_changed(id: String, state: Dictionary)
signal user_audio_changed(id: String, state: Dictionary)
signal message_changed
signal messages_invalidated
signal message_delivery_changed(message: Dictionary)
signal state_changed(state: Dictionary)
signal expression_requested(command: String)
signal mouth_changed(value: float)
signal user_avatar_changed(texture: Texture2D)
signal agent_avatar_changed(texture: Texture2D)
const HistorySync = preload("res://src/session/history_sync.gd")
const AvatarSync = preload("res://src/session/avatar_sync.gd")
const ModuleLogger = preload("res://src/logging/module_logger.gd")
const Result = preload("res://src/domain/result.gd")
const MessageTimeline = preload("res://src/session/message_timeline.gd")
const AccountScope = preload("res://src/domain/account_scope.gd")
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
const ReplyCoordinator = preload("res://src/session/reply_coordinator.gd")

const CODE_AUDIO_ERROR := ReplyCoordinator.CODE_AUDIO_ERROR
const CODE_CACHE_CLEAR_FAILED := "CACHE_CLEAR_FAILED"
const CODE_CANCELLED := MessageDelivery.CODE_CANCELLED
const CODE_IMAGE_DIMENSIONS := MessageDelivery.CODE_IMAGE_DIMENSIONS
const CODE_IMAGE_FORMAT := MessageDelivery.CODE_IMAGE_FORMAT
const CODE_IMAGE_TOO_LARGE := MessageDelivery.CODE_IMAGE_TOO_LARGE
const CODE_INVALID_IMAGE := MessageDelivery.CODE_INVALID_IMAGE
const CODE_INVALID_RESPONSE := ReplyCoordinator.CODE_INVALID_RESPONSE
const CODE_OK := "OK"
const CODE_REMOTE_AUDIO_ERROR := ReplyCoordinator.CODE_REMOTE_AUDIO_ERROR
const CODE_SAVE_FAILED := "SAVE_FAILED"
const CODE_SEND_REJECTED := MessageDelivery.CODE_SEND_REJECTED
const CODE_STORAGE_UNAVAILABLE := "STORAGE_UNAVAILABLE"
const PHASE_IDLE := "idle"
const PHASE_CONNECTING := "connecting"
const PHASE_AUTHENTICATING := "authenticating"
const PHASE_INITIALIZING := "initializing"
const PHASE_RECONNECTING := "reconnecting"
const PHASE_READY := "ready"
const PHASE_AUTH_REJECTED := "auth_rejected"
const CONNECTING_PHASES: Array[String] = [
	PHASE_CONNECTING, PHASE_AUTHENTICATING, PHASE_INITIALIZING, PHASE_RECONNECTING,
]

const MAX_TYPING_LENGTH := 4096
const TOUCH_INTERVAL_MS := 1000
const MILLISECONDS_PER_SECOND := 1000.0
## 服务端认可的触摸部位；其余输入直接丢弃，不计入触摸次数。
const TOUCH_AREAS: Array[String] = ["头", "手", "身体"]
var _transport: WebSocketTransport
var _media: ReplyAudio
var _user_audio: UserAudioPlayer
var _logger: ClientLog
var _timeline: MessageTimeline = MessageTimeline.new()
var _needs_message_snapshot := false
var _reply_coordinator: ReplyCoordinator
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
	var model_types := models.get_enabled_types if models != null else Callable()
	_delivery = MessageDelivery.new(transport, history, persistence, logger, _timeline.get_message,
		transport.get_state, model_types)
	_reply_coordinator = ReplyCoordinator.new(_timeline, _media, logger, persistence)
	_user_audio = UserAudioPlayer.new(_media.get_audio_cache(), logger, _media, null, _media.get_decoder_factory())
	_bind_delivery()
	if _models != null:
		_models.model_request_completed.connect(_on_models_response_received)
		_models.stream_delta_received.connect(_on_models_response_received)
	_bind_media()
	_bind_transport()
	_bind_history()
	_images.history_image_state_changed.connect(message_image_changed.emit)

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
	_images.start(session)
	var scope_result: Error = _media.set_scope(scope)
	if scope_result != OK:
		stop()
		return scope_result
	_user_audio.start(session)
	if _history != null:
		_delivery.set_waiting_history(true)
		var options := session.duplicate(true)
		options["history_root"] = str(session.get("history_root", _history_root))
		options["scope"] = scope
		_history.start(options)
	return OK

## 历史库根目录由装配层给；作用域始终由账号派生，调用方不必重复拼。
func set_history_root(path: String) -> void:
	_history_root = path

## 退出账号时停止旧端导入，避免将后台任务带入下一次登录。
func set_media_migration(migration: PythonMediaMigrationPort) -> void:
	_media_migration = migration

## 迁移落盘后让气泡重新问一次缓存：播放条不会因为早先的空结果一直缺席。
func refresh_message_audio(ids: Array[String]) -> void:
	_media.forget_audio(ids)

## 图片导入落盘后让气泡重新读取缓存；未加载的 id 由下次 ensure 自然命中。
func refresh_message_images(ids: Array[String]) -> void:
	_images.refresh(ids)

func set_typing(is_active: bool, text_length: int = 0) -> Error:
	var is_next_typing := is_active and text_length > 0
	if not is_next_typing and not _is_typing:
		return OK
	_is_typing = is_next_typing
	if _state.get("phase", "") != PHASE_READY:
		return OK
	var length := clampi(text_length, 0, MAX_TYPING_LENGTH) if is_next_typing else 0
	var id: String = _transport.send_event("user_typing", {"text_length": length}, false)
	return OK if not id.is_empty() else ERR_UNAVAILABLE

## 连接建立期间允许进入可靠队列，ready 后由投递层放行。
static func can_send_in_phase(phase: String) -> bool:
	return phase == PHASE_READY or phase in CONNECTING_PHASES

func send_text(text: String) -> String:
	if text.strip_edges().is_empty() or not can_send_in_phase(_state.get("phase", "")):
		return ""
	# 正在输入仅为提示状态，发送失败不影响消息发送主链路。
	var _typing_err: Error = set_typing(false)
	return _delivery.send_text(text)

func send_image(bytes: PackedByteArray, mime: String) -> String:
	if not can_send_in_phase(_state.get("phase", "")):
		return ""
	var id := _delivery.send_image(bytes, mime)
	if not id.is_empty() and _state.code in [CODE_INVALID_IMAGE, CODE_IMAGE_FORMAT, CODE_IMAGE_DIMENSIONS,
			CODE_IMAGE_TOO_LARGE, CODE_SEND_REJECTED]:
		_state["code"] = ""
		state_changed.emit(get_state())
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
	_transport.send_event("user_touch", {
		"touch_area": _touch_areas.duplicate(), "touch_count": _touch_count,
		"time_since_last_sent_touch": (now - _last_touch_ms) / MILLISECONDS_PER_SECOND,
	}, false)
	_last_touch_ms = now
	_touch_count = 0
	_touch_areas.clear()

func get_messages() -> Array[Dictionary]:
	return _timeline.get_messages()

func get_messages_view() -> Array[Dictionary]:
	return _timeline.get_messages_view()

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
	_reply_coordinator.interrupt()
	_media.pause_replay()

func get_audio_state() -> Dictionary:
	return _media.get_state()

func stop_voice() -> void:
	_reply_coordinator.interrupt()

func cancel_connection() -> void:
	_delivery.cancel_outgoing()
	_transport.cancel_connection()

## 导出会解除服务端的聊天绑定。只重建连接，不停止本地历史、待发队列和媒体服务。
func reconnect_after_export() -> void:
	if _state.phase == PHASE_READY:
		retry_connection()

func retry_connection() -> void:
	_transport.retry_connection()

func stop() -> void:
	_session_generation += 1
	var _typing_err: Error = set_typing(false)
	_touch_areas.clear()
	_touch_count = 0
	_last_touch_ms = -TOUCH_INTERVAL_MS
	if _models != null:
		_models.stop()
	_images.stop()
	if _media_migration != null:
		_media_migration.stop()
	# 先将待发消息持久化为失败，再让 delivery 失效并清空消息关联。
	_delivery.fail_pending_history()
	_transport.stop()
	_delivery.reset_session()
	if _history != null:
		_history.stop()
	if _reading != null:
		_reading.start_for_scope("")
	_user_audio.stop()
	_reply_coordinator.stop()
	_state = _initial_state()
	_timeline.reset()
	state_changed.emit(get_state())

func get_message_audio(id: String) -> Dictionary:
	return _media.get_message_audio(id)

func replay(id: String) -> Error:
	if _timeline.get_message(id).get("role", "") != "assistant":
		return ERR_DOES_NOT_EXIST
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
	return _user_audio.get_state(id)

func play_user_audio_async(id: String, should_ignore_cache: bool = false) -> Dictionary:
	return await _user_audio.play_async(id, should_ignore_cache)

func stop_user_audio() -> void:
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
	if _history == null or _reply_coordinator.has_pending():
		return ERR_BUSY
	var confirmed := _timeline.confirmed_ids()
	var result := await _history.clear_history_async(scope)
	if result != OK:
		return result
	_timeline.remove_messages(confirmed)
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
	if not _timeline.is_local(id):
		return false
	if _persistence != null:
		var generation := _session_generation
		var deleted: Dictionary = await _persistence.delete_local_async(id)
		if generation != _session_generation or not _timeline.is_local(id):
			return false
		if not bool(deleted.get("ok", false)):
			return false
	return _timeline.remove_message(id)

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
	var message: Dictionary = _timeline.get_message(id)
	if message.get("type") != "image":
		return
	if str(message.get("id_source", "server")) == "local":
		_images.ensure_local(id, _pending_image(id))
	elif should_retry:
		_images.retry(id)
	else:
		_images.ensure_loaded(id)

func get_message_image(id: String) -> Dictionary:
	return _images.get_state(id)

func _pending_image(id: String) -> String:
	var entry := _delivery.get_outgoing_entry(id)
	return str(entry.get("payload", {}).get("image_base64", ""))

func preview_message_image(id: String) -> Texture2D:
	if _timeline.get_message(id).get("type") != "image":
		return null
	return _images.preview(id, _pending_image(id))

func preview_message_visual(id: String) -> Variant:
	if _timeline.get_message(id).get("type") != "image":
		return null
	return _images.preview_visual(id, _pending_image(id))

func _on_avatar_source_changed(side: String, texture: Texture2D) -> void:
	if side == "agent":
		agent_avatar_changed.emit(texture)
	else:
		user_avatar_changed.emit(texture)

func _on_transport_state_changed(connection: Dictionary) -> void:
	var code := str(connection.get("code", ""))
	_logger.record_as("business", "connection_state", {
		"phase": connection.get("phase", "unknown"), "code": code, "reason": "connection",
		"level": ModuleLogger.LEVEL_WARN if code not in ["", CODE_OK] else ModuleLogger.LEVEL_INFO,
	})
	var was_ready: bool = _state.phase == PHASE_READY
	_state["phase"] = connection.get("phase", "")
	_state["code"] = code
	if _state.phase != PHASE_READY:
		_is_typing = false
		_touch_areas.clear()
		_touch_count = 0
		_state["thinking"] = false
		_connection_generation += 1
		_reply_coordinator.reset_connection()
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
		var committed: Dictionary = item.duplicate()
		committed["history_epoch"] = payload.get("history_epoch", item.get("history_epoch", ""))
		_reply_coordinator.apply_committed(committed)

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
			if _state.phase == PHASE_READY:
				_reply_coordinator.receive(payload, event.get("ts"))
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
			var uuid := str(payload.get("message_uuid", ""))
			var request := str(payload.get("client_request_id", ""))
			_delivery.on_processing_failed(_timeline.local_id_for(uuid, request), payload)

func _on_history_local_history_loaded(messages: Array[Dictionary]) -> void:
	_timeline.restore_local(_reply_coordinator.visible_history(messages))
	_delivery.adopt_restored_local(messages)

func _on_history_page_received(messages: Array[Dictionary], older: bool = false) -> void:
	_timeline.merge_history_page(_reply_coordinator.visible_history(messages), older)

func _update_reading() -> void:
	if _reading != null:
		_reading.update_messages(_timeline.get_messages_view(), get_history_state())

func _invalidate_messages() -> void:
	_needs_message_snapshot = true

func _on_message_updated(id: String, fields: Array[String]) -> void:
	for field in fields:
		if field not in ["status", "code"]:
			_invalidate_messages()
			return
	message_delivery_changed.emit(_timeline.get_message_view(id))

func _on_timeline_changed() -> void:
	# 整页合并完成后再读取顺序。单纯投递变化不会改变阅读锚点或已读资格。
	if _needs_message_snapshot:
		_needs_message_snapshot = false
		_update_reading()
		messages_invalidated.emit()
	message_changed.emit()

func _bind_delivery() -> void:
	_timeline.message_added.connect(_invalidate_messages.unbind(1))
	_timeline.message_removed.connect(_invalidate_messages.unbind(1))
	_timeline.timeline_reset.connect(_invalidate_messages)
	_timeline.message_updated.connect(_on_message_updated)
	_timeline.timeline_changed.connect(_on_timeline_changed)
	_timeline.message_removed.connect(_delivery.remove_message)
	_delivery.local_queued.connect(_timeline.append_local)
	_delivery.image_queued.connect(_images.store_local)
	_delivery.processing_failed.connect(_timeline.processing_failed)
	_delivery.status_reported.connect(_timeline.apply_delivery_status)
	_delivery.receipt_reported.connect(_timeline.apply_receipt)
	_delivery.retry_requested.connect(_timeline.begin_retry)
	_delivery.system_error_reported.connect(_on_system_error_reported)

func _on_models_response_received(response: Dictionary) -> void:
	# 模型响应没有 server_ack，不加入可靠重发队列。
	_transport.send_direct("llm_response", response)

func _bind_media() -> void:
	_reply_coordinator.playback_receipt_ready.connect(_transport.report_playback)
	_reply_coordinator.expression_requested.connect(expression_requested.emit)
	_reply_coordinator.mouth_changed.connect(mouth_changed.emit)
	_reply_coordinator.message_audio_changed.connect(message_audio_changed.emit)
	_reply_coordinator.speaking_changed.connect(_on_speaking_changed)
	_reply_coordinator.system_error_reported.connect(_on_system_error_reported)
	_user_audio.playback_state_changed.connect(user_audio_changed.emit)

func _on_speaking_changed(is_playing: bool) -> void:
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

func _bind_history() -> void:
	if _history == null:
		return
	_timeline.committed_presented.connect(_history.mark_presented)
	_history.page_received.connect(_on_history_page_received)
	_history.older_page_received.connect(_on_history_page_received.bind(true))
	_history.local_history_loaded.connect(_on_history_local_history_loaded)
	_history.delivery_reconciled.connect(_timeline.remove_messages.bind(true))
	_history.send_boundary_released.connect(_delivery.release_history_boundary)
	_reply_coordinator.history_revisit_requested.connect(_history.revisit_unshown)
	_history.history_epoch_changed.connect(_user_audio.set_history_epoch)
	_history.state_changed.connect(_on_history_state_changed)

func _on_history_state_changed(_state_snapshot: Dictionary) -> void:
	_update_reading()
	state_changed.emit(get_state())
