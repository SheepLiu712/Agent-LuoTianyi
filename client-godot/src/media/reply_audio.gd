extends Node
signal message_audio_changed(id: String, state: Dictionary)
signal replay_finished(id: String, code: String)
signal receive_finished(id: String, code: String)
signal playback_finished(id: String, code: String)
signal mouth_changed(value: float)
signal state_changed(state: Dictionary)
const MAX_METADATA := 256

const EVENT_MAP := {
	"replay_finished":["business", "audio_replay_finished", "INFO", "complete"],
	"audio_playback_finished":["business", "audio_playback_finished", "INFO", "complete"],
	"audio_error":["business", "audio_error", "ERROR", "error"],
	"cache_error":["storage", "storage_cache_write_failed", "ERROR", "error"],
	"replay_started":["business", "audio_replay_started", "INFO", "playing"],
	"replay_paused":["business", "audio_replay_paused", "INFO", "paused"],
	"replay_resumed":["business", "audio_replay_resumed", "INFO", "playing"],
	"replay_stopped":["business", "audio_replay_stopped", "INFO", "stopped"],
	"audio_received":["business", "audio_frames_received", "DEBUG", "receiving"],
	"audio_format":["business", "audio_format_detected", "DEBUG", "decoded"],
	"audio_decoded":["business", "audio_decoded", "DEBUG", "decoded"],
	"audio_receive_finished":["business", "audio_receive_finished", "INFO", "complete"],
	"replay_preempted":["business", "audio_replay_preempted", "WARN", "warning"],
	"audio_playback_started":["business", "audio_playback_started", "INFO", "playing"],
	"audio_underrun":["business", "audio_underrun", "WARN", "warning"],
}

var _decoder_factory: Resource
var _cache: RefCounted
var _metadata: Dictionary = {}
var _metadata_order: Array[String] = []
var _cache_errors: Dictionary = {}
var _error_details: Dictionary = {}
var _replay = preload("res://src/media/cache_replay.gd").new()
var _logger: RefCounted
var _streams: Dictionary = {}
var _completed: Dictionary = {}
var _clock: Callable
var _active := ""
var _player := AudioStreamPlayer.new()
var _playback: AudioStreamGeneratorPlayback
var _capacity := 0
var _pushed := 0
var _drain_at := 0
var _volume := 1.0
var _auto_play := true
var _playback_speed := 1.0
var _skips := 0
var _invalid_base64 := RegEx.new()

func _init(logger: RefCounted, clock: Callable = Callable(), cache: RefCounted = null, decoder_factory: Resource = null) -> void:
	_decoder_factory = decoder_factory if decoder_factory != null else preload("res://src/media/decoder_factory.gd").new()
	_cache = cache
	add_child(_replay)
	_replay.changed.connect(func(): _notify_audio(_replay.id))
	_replay.mouth_changed.connect(func(value): mouth_changed.emit(value))
	_replay.finished.connect(func(id,code):
		if not code.is_empty():
			_cache_errors[id] = code
			_remember_metadata(id, {})
			_notify_audio(id)
		_log("replay_finished",id,{"code":code})
		replay_finished.emit(id,code))
	_logger = logger
	_clock = clock if clock.is_valid() else Time.get_ticks_msec
	process_mode = Node.PROCESS_MODE_ALWAYS
	_invalid_base64.compile("^[A-Za-z0-9+/]*={0,2}$")
	add_child(_player)
	set_process(false)

func append_reply_audio(id: String, encoded: String, final: bool, audio_error: bool = false,
		ephemeral: bool = false, audio_detail: String = "") -> void:
	set_process(true)
	if _completed.has(id):
		return
	if not _ensure_stream(id):
		return
	var item: Dictionary = _streams[id]
	if item.final:
		return
	item.updated = _clock.call()
	if ephemeral:
		item.cache_suppressed = true
		if _cache != null:
			_cache.abort(id)
	if audio_error and final:
		_fail(id, "REMOTE_AUDIO_ERROR", audio_detail)
		return
	if audio_error:
		_log("audio_error", id, {"code":"REMOTE_AUDIO_ERROR", "detail":audio_detail})
	if not encoded.is_empty():
		if not _append_encoded(id, item, encoded):
			return
	if final:
		_finish_receive(id, item)
func play_reply(id: String) -> void:
	if _active.is_empty() and _streams.has(id):
		_active = id
		state_changed.emit(get_state())

func get_state() -> Dictionary:
	return {"active_id":_active, "playing":_player.playing, "queued":_streams.size(), "volume":_volume}

## 用户语音播放器用它判断 TTS 是否占用输出；缓存重放也算 TTS 占用。
func is_tts_playing() -> bool:
	return _player.playing or _replay.status == "playing"

## 用户语音下载缓存与 TTS 共用同一账号作用域，避免装配层再传一次路径。
func get_audio_cache() -> RefCounted:
	return _cache

func set_volume(value: float) -> void:
	if not is_finite(value):
		return
	# 70% is the server audio baseline, so 100% is a valid 1.43x gain.
	_volume = clampf(value, 0, 100.0 / 70.0)
	_player.volume_linear = _volume
	_replay.set_volume(_volume)
	state_changed.emit(get_state())

func set_auto_play(enabled: bool) -> void:
	_auto_play = enabled
	if not enabled:
		stop_current()
		_silence_queued_streams()

func _silence_queued_streams() -> void:
	for item in _streams.values():
		item.stopped = true
		if item.decoder != null:
			item.decoder.read_frames(item.decoder.get_status().queued_frames)

func get_auto_play() -> bool:
	return _auto_play

func set_playback_speed(speed: float) -> void:
	if speed not in [0.8, 1.0, 1.25, 1.5]:
		return
	_playback_speed = speed
	_player.pitch_scale = speed
	_replay.set_playback_speed(speed)

func get_playback_speed() -> float:
	return _playback_speed

func pause_active_audio() -> void:
	if _player.playing or not _active.is_empty():
		stop_current()
	if _replay.status == "playing":
		pause_replay()

func stop_current() -> void:
	if _streams.has(_active):
		var item: Dictionary = _streams[_active]
		item.stopped = true
		if item.code.is_empty():
			item.code = "STOPPED"
		if item.decoder != null:
			item.decoder.read_frames(item.decoder.get_status().queued_frames)
		_stop_player()

func reset() -> void:
	stop_replay()
	if _cache != null:
		_cache.abort_all()
	for id in _streams:
		_log("audio_playback_finished", id, {"code":"INTERRUPTED"})
	_streams.clear()
	_completed.clear()
	_active = ""
	_stop_player()
	set_process(false)

func _log(event: String, id: String, fields: Dictionary = {}) -> void:
	var mapped: Array = EVENT_MAP.get(event, ["business", event, "INFO", "unknown"])
	var scoped := _log_fields(event, id, fields, mapped)
	_logger.record_as(mapped[0], mapped[1], scoped)

func _log_fields(event: String, id: String, fields: Dictionary, mapped: Array) -> Dictionary:
	var scoped := fields.duplicate(true)
	scoped["reply_id"] = id
	scoped["phase"] = mapped[3]
	scoped["level"] = mapped[2]
	if mapped[0] == "storage":
		scoped["scope"] = "file"
		scoped["operation"] = "cache_write"
		scoped["outcome"] = "failure"
		scoped["duration_ms"] = 0
	_apply_audio_defaults(event, mapped, scoped)
	return scoped

func _apply_audio_defaults(event: String, mapped: Array, scoped: Dictionary) -> void:
	if event == "audio_underrun" and not scoped.has("code"):
		scoped["code"] = "BUFFER_LIMIT"
	if event == "replay_preempted" and not scoped.has("code"):
		scoped["code"] = "INTERRUPTED"
	if mapped[2] in ["ERROR", "WARN"] and not scoped.has("code"):
		scoped["code"] = "AUDIO_ERROR" if mapped[0] == "business" else "CACHE_WRITE_FAILED"

func _end_receive(id: String) -> void:
	var item: Dictionary = _streams[id]
	if not item.final:
		item.final = true
		_log("audio_receive_finished", id, {"code":item.code, "detail":_error_details.get(id, "")})
		receive_finished.emit(id, item.code)

func _fail(id: String, code: String, detail: String = "") -> void:
	var item: Dictionary = _streams[id]
	item.code = code
	_error_details[id] = detail
	if _cache != null:
		_cache.abort(id)
	item.decoder = null
	_log("audio_error", id, {"code":code, "detail":detail})
	_end_receive(id)
	if id == _active:
		_stop_player()

func _stop_player() -> void:
	_player.stop()
	_playback = null
	_pushed = 0
	_drain_at = 0
	mouth_changed.emit(-1.0)
	state_changed.emit(get_state())
	_notify_all_audio()

func _complete() -> void:
	var id := _active
	var code: String = _streams[id].code
	_completed[id] = true
	_streams.erase(id)
	_active = ""
	_stop_player()
	_log("audio_playback_finished", id, {"code":code, "detail":_error_details.get(id, "")})
	playback_finished.emit(id, code)

func _process(_delta: float) -> void:
	if _streams.is_empty():
		set_process(false)
		return
	var now: int = _clock.call()
	_expire_streams(now)
	if not _streams.has(_active):
		return
	_pump_active(_streams[_active], now)

func _expire_streams(now: int) -> void:
	for id in _streams.keys():
		if not _streams[id].final and now - int(_streams[id].updated) >= 60000:
			_fail(id, "AUDIO_TIMEOUT", "no audio received for 60 seconds")

func _pump_active(item: Dictionary, now: int) -> void:
	if item.decoder == null or item.stopped or not _auto_play:
		if item.final:
			_complete()
		return
	var status: Dictionary = item.decoder.get_status()
	if _playback == null:
		if not _start_playback(item, status):
			return
	_pump_playback(item, status, now)
func _exit_tree() -> void:
	reset()

func set_scope(server: String, username: String) -> Error:
	reset()
	_metadata.clear()
	_metadata_order.clear()
	_cache_errors.clear()
	_error_details.clear()
	# 缓存对纯文字聊天可选：缺少重放能力不得让 transport/账号会话启动失败。
	return _cache.set_scope(server,username) if _cache != null else OK

func get_message_audio(id: String) -> Dictionary:
	if not _metadata.has(id):
		_remember_metadata(id, _cache.lookup(id) if _cache != null else {})
	var data: Dictionary = _metadata[id]
	return {"available":not data.is_empty(), "duration":data.get("duration",0.0),
		"waveform":data.get("waveform",PackedFloat32Array()), "blocked":_player.playing,
		"status":_replay.status if _replay.id == id else "idle",
		"position":_replay.position if _replay.id == id else 0.0, "code":_cache_errors.get(id,""),
		"detail":_error_details.get(id, "")}

## 缓存目录被外部写入（如语音迁移）后重新问一次磁盘；
## 这里只丢内存缓存并通知界面，不做任何文件操作。
func forget_audio(ids: Array) -> void:
	for value in ids:
		var id := str(value)
		if id.is_empty():
			continue
		_metadata.erase(id)
		_metadata_order.erase(id)
		_cache_errors.erase(id)
		_error_details.erase(id)
		_notify_audio(id)

func replay(id: String) -> Error:
	if _player.playing:
		return ERR_BUSY
	if _replay.id == id and _replay.status == "playing":
		return OK
	_metadata.erase(id)
	_metadata_order.erase(id)
	if not get_message_audio(id).available:
		_notify_audio(id)
		return ERR_DOES_NOT_EXIST
	stop_replay()
	var result: Error = _replay.start(id,_metadata[id],_cache.open_stream(id),_decoder_factory)
	if result != OK:
		_cache_errors[id] = "REPLAY_FAILED"
		_remember_metadata(id, {})
		_notify_audio(id)
	else:
		_log("replay_started",id)
	return result

func pause_replay() -> void:
	if _replay.status == "playing":
		_log("replay_paused",_replay.id)
		_replay.pause()

func resume_replay() -> void:
	if not _player.playing and _replay.status == "paused":
		_log("replay_resumed",_replay.id)
		_replay.resume()

func stop_replay() -> void:
	if not _replay.id.is_empty():
		_log("replay_stopped",_replay.id)
		_replay.stop()

func clear_cache(older_than_days: int = 0) -> Error:
	if older_than_days < 0: return ERR_INVALID_PARAMETER
	stop_replay()
	var result: Error = _cache.clear(older_than_days) if _cache != null else ERR_UNCONFIGURED
	# TTS 永久保护：只移除缓存里确实已经不存在的条目，保留可重放的回复音频。
	for id in _metadata.keys():
		if _cache != null and not _cache.lookup(id).is_empty():
			_notify_audio(id)
			continue
		_metadata.erase(id)
		_metadata_order.erase(id)
		_cache_errors.erase(id)
		_notify_audio(id)
	return result

func _cache_failed(id: String) -> void:
	_streams[id].cache_suppressed = true
	_cache.abort(id)
	_cache_errors[id] = "CACHE_WRITE_FAILED"
	_error_details[id] = "audio cache write failed"
	_log("cache_error",id,{"code":"CACHE_WRITE_FAILED", "detail":_error_details[id]})
	_notify_audio(id)

func _notify_audio(id: String) -> void:
	if not id.is_empty():
		message_audio_changed.emit(id,get_message_audio(id))

func _remember_metadata(id: String, data: Dictionary) -> void:
	_metadata[id] = data
	_metadata_order.erase(id)
	_metadata_order.append(id)
	while _metadata_order.size() > MAX_METADATA:
		var old: String = _metadata_order.pop_front()
		if old == _active or _streams.has(old) or _replay.id == old:
			_metadata_order.append(old)
			continue
		_metadata.erase(old)
		_cache_errors.erase(old)
		_error_details.erase(old)

func _notify_all_audio() -> void:
	for id in _metadata.keys():
		_notify_audio(id)

func _ensure_stream(id: String) -> bool:
	if not _streams.has(id):
		if _streams.size() >= 16:
			_completed[id] = true
			_error_details[id] = "audio stream limit of 16 reached"
			_log("audio_error", id, {"code":"BUFFER_LIMIT", "detail":_error_details[id]})
			_log("audio_receive_finished", id, {"code":"BUFFER_LIMIT", "detail":_error_details[id]})
			_log("audio_playback_finished", id, {"code":"BUFFER_LIMIT", "detail":_error_details[id]})
			receive_finished.emit(id, "BUFFER_LIMIT")
			playback_finished.emit(id, "BUFFER_LIMIT")
			return false
		_streams[id] = {"decoder":null, "final":false, "code":"", "stopped":not _auto_play,
			"updated":_clock.call(), "format_logged":false, "cache_started":false, "cache_suppressed":false}
	return true

func _append_encoded(id: String, item: Dictionary, encoded: String) -> bool:
	if not _valid_encoded_audio(encoded):
		_fail(id, "INVALID_BASE64", "audio fragment is not valid base64")
		return false
	var bytes := Marshalls.base64_to_raw(encoded)
	if bytes.is_empty() or Marshalls.raw_to_base64(bytes) != encoded:
		_fail(id, "INVALID_BASE64", "audio fragment failed base64 round-trip")
		return false
	_log("audio_received", id, {"bytes":bytes.size()})
	_append_cache(id, item, bytes)
	if not _ensure_decoder(id, item):
		return false
	var status: Dictionary = item.decoder.append(bytes)
	if not status.ok:
		_fail(id, status.code, str(status.get("detail", "decoder rejected audio fragment")))
		return false
	if status.sample_rate > 0 and not item.format_logged:
		_log("audio_format", id, status)
		item.format_logged = true
	_log("audio_decoded", id, {"frames":status.decoded_frames, "queued":status.queued_frames})
	if item.stopped or not _auto_play:
		item.decoder.read_frames(status.queued_frames)
	return _check_queued_frames(id)
func _append_cache(id: String, item: Dictionary, bytes: PackedByteArray) -> void:
	if _cache != null and not item.cache_suppressed:
		if not item.cache_started:
			var result: Error = _cache.begin(id)
			if result == ERR_ALREADY_EXISTS:
				item.cache_suppressed = true
			elif result != OK:
				_cache_failed(id)
			else:
				item.cache_started = true
		if item.cache_started and not item.cache_suppressed and _cache.append(id,bytes) != OK:
			_cache_failed(id)

func _check_queued_frames(id: String) -> bool:
	var queued_frames := 0
	for other in _streams.values():
		if other.decoder != null:
			queued_frames += int(other.decoder.get_status().queued_frames)
	if queued_frames > 128 * 1024 * 1024 / 8:
		_fail(id, "BUFFER_LIMIT", "decoder queue exceeds 16 MiB")
		return false
	return true

func _finish_receive(id: String, item: Dictionary) -> void:
	if item.decoder != null:
		var status: Dictionary = item.decoder.finish()
		if not status.ok:
			_fail(id, status.code, str(status.get("detail", "decoder failed to finish audio stream")))
			return
		_commit_cache(id, item, status)
	_end_receive(id)

func _commit_cache(id: String, item: Dictionary, status: Dictionary) -> void:
	if _cache != null and item.cache_started and not item.cache_suppressed:
		if _cache.commit(id,status,item.decoder.get_waveform()) != OK:
			_cache_failed(id)
		else:
			_metadata.erase(id)
			_metadata_order.erase(id)
			_notify_audio(id)

func _start_playback(item: Dictionary, status: Dictionary) -> bool:
	if status.sample_rate == 0 or status.queued_frames == 0 or (not item.final and status.queued_frames < status.sample_rate * .08):
		return false
	if not _replay.id.is_empty():
		_log("replay_preempted",_replay.id)
		stop_replay()
	var generator := AudioStreamGenerator.new()
	generator.mix_rate = status.sample_rate
	generator.buffer_length = .25
	_player.stream = generator
	_player.play()
	_playback = _player.get_stream_playback()
	_capacity = _playback.get_frames_available()
	_pushed = 0
	_skips = _playback.get_skips()
	_log("audio_playback_started", _active, {"sample_rate":status.sample_rate, "volume":_volume,
		"latency_ms":AudioServer.get_output_latency() * 1000})
	state_changed.emit(get_state())
	_notify_all_audio()
	return true

func _pump_playback(item: Dictionary, status: Dictionary, now: int) -> void:
	var available := _playback.get_frames_available()
	var buffered := _capacity - available
	var heard := _pushed - buffered - int(AudioServer.get_output_latency() * status.sample_rate * _playback_speed)
	mouth_changed.emit(clampf(item.decoder.get_amplitude(heard) * 3.0, 0, 1))
	var skips := _playback.get_skips()
	if skips > _skips and not item.final:
		_log("audio_underrun", _active, {"skips":skips - _skips})
	_skips = skips
	var count := mini(available, mini(int(status.queued_frames), 16384))
	if count > 0:
		var frames: PackedVector2Array = item.decoder.read_frames(count)
		if not _playback.push_buffer(frames):
			_fail(_active, "PLAYBACK_FAILED", "AudioStreamGeneratorPlayback.push_buffer failed")
			return
		_pushed += frames.size()
		_drain_at = 0
	elif item.final and buffered == 0:
		if _drain_at == 0:
			_drain_at = now + ceili((AudioServer.get_output_latency() + AudioServer.get_time_to_next_mix()) * 1000) + 10
		elif now >= _drain_at:
			_complete()

func _ensure_decoder(id: String, item: Dictionary) -> bool:
	if item.decoder == null:
		item.decoder = _decoder_factory.create_decoder()
		if item.decoder == null:
			_fail(id, "DECODER_UNAVAILABLE", "decoder factory returned null")
			return false
	return true

func _valid_encoded_audio(encoded: String) -> bool:
	return encoded.length() <= 12 * 1024 * 1024 and encoded.length() % 4 == 0 and _invalid_base64.search(encoded) != null
