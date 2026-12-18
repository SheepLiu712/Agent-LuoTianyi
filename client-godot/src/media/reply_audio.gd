extends Node
## Receives streamed TTS audio, caches it, and owns online playback and replay.
## ChatSession owns this node. `get_state()` returns active_id/is_playing/queued/volume;
## `get_message_audio()` returns availability, duration_seconds, position_seconds,
## waveform, playback status, and cache/error details.
signal message_audio_changed(id: String, state: Dictionary)
signal playback_finished(id: String, code: String)
signal mouth_changed(value: float)
signal state_changed(state: Dictionary)

const DecoderFactory = preload("res://src/media/decoder_factory.gd")
const ReplayAudioPlayer = preload("res://src/media/replay_audio_player.gd")
const AudioLimits = preload("res://src/media/audio_playback_limits.gd")
const AudioCache = preload("res://src/storage/audio_cache.gd")
const ClientLog = preload("res://src/logging/client_log.gd")
const LogSchema = preload("res://src/logging/log_schema.gd")
const MAX_METADATA := 256
const SKIPPED := "SKIPPED"


class StreamState:
	extends RefCounted
	var is_final := false
	var waiting_bytes := PackedByteArray()
	var read_offset := 0
	var is_stopped := false
	var code := ""
	var decoder: DecoderFactory.StreamDecoder
	var updated_ms := 0
	var has_cache_started := false
	var is_cache_suppressed := false
	var has_format_logged := false
	var underrun_logged := false


const EVENT_MAP: Dictionary[String, Dictionary] = {
	"replay_finished":
	{
		"category": "business",
		"event": "audio_replay_finished",
		"level": "INFO",
		"phase": LogSchema.PHASE_COMPLETE
	},
	"audio_playback_finished":
	{
		"category": "business",
		"event": "audio_playback_finished",
		"level": "INFO",
		"phase": LogSchema.PHASE_COMPLETE
	},
	"audio_error":
	{
		"category": "business",
		"event": "audio_error",
		"level": "ERROR",
		"phase": LogSchema.PHASE_ERROR
	},
	"cache_error":
	{
		"category": "storage",
		"event": "storage_cache_write_failed",
		"level": "ERROR",
		"phase": LogSchema.PHASE_ERROR
	},
	"replay_started":
	{
		"category": "business",
		"event": "audio_replay_started",
		"level": "INFO",
		"phase": LogSchema.PHASE_PLAYING
	},
	"replay_paused":
	{
		"category": "business",
		"event": "audio_replay_paused",
		"level": "INFO",
		"phase": LogSchema.PHASE_PAUSED
	},
	"replay_resumed":
	{
		"category": "business",
		"event": "audio_replay_resumed",
		"level": "INFO",
		"phase": LogSchema.PHASE_PLAYING
	},
	"replay_stopped":
	{
		"category": "business",
		"event": "audio_replay_stopped",
		"level": "INFO",
		"phase": LogSchema.PHASE_STOPPED
	},
	"audio_received":
	{
		"category": "business",
		"event": "audio_frames_received",
		"level": "DEBUG",
		"phase": LogSchema.PHASE_RECEIVING
	},
	"audio_format":
	{
		"category": "business",
		"event": "audio_format_detected",
		"level": "DEBUG",
		"phase": LogSchema.PHASE_DECODED
	},
	"audio_decoded":
	{
		"category": "business",
		"event": "audio_decoded",
		"level": "DEBUG",
		"phase": LogSchema.PHASE_DECODED
	},
	"audio_receive_finished":
	{
		"category": "business",
		"event": "audio_receive_finished",
		"level": "INFO",
		"phase": LogSchema.PHASE_COMPLETE
	},
	"replay_preempted":
	{
		"category": "business",
		"event": "audio_replay_preempted",
		"level": "WARN",
		"phase": LogSchema.PHASE_WARNING
	},
	"audio_playback_started":
	{
		"category": "business",
		"event": "audio_playback_started",
		"level": "INFO",
		"phase": LogSchema.PHASE_PLAYING
	},
	"audio_underrun":
	{
		"category": "business",
		"event": "audio_underrun",
		"level": "WARN",
		"phase": LogSchema.PHASE_WARNING
	},
}

var _decoder_factory: DecoderFactory
var _cache: AudioCache
var _metadata: Dictionary[String, Dictionary] = {}
var _metadata_order: Array[String] = []
var _cache_errors: Dictionary[String, String] = {}
var _error_details: Dictionary[String, String] = {}
var _replay: ReplayAudioPlayer = ReplayAudioPlayer.new()
var _logger: ClientLog
var _streams: Dictionary[String, StreamState] = {}
var _completed: Dictionary[String, bool] = {}
var _clock: Callable
var _active := ""
var _player := AudioStreamPlayer.new()
var _playback: AudioStreamGeneratorPlayback
var _capacity := 0
var _pushed := 0
var _drain_at := 0
var _volume := 1.0
var _is_auto_play_enabled := true
var _playback_speed := 1.0
var _skips := 0
var _invalid_base64 := RegEx.new()


func _init(
	logger: ClientLog,
	clock: Callable = Callable(),
	cache: AudioCache = null,
	decoder_factory: DecoderFactory = null
) -> void:
	_decoder_factory = decoder_factory if decoder_factory != null else DecoderFactory.new()
	_cache = cache
	add_child(_replay)
	_replay.replay_state_changed.connect(func() -> void: _notify_audio(_replay.id))
	_replay.mouth_changed.connect(func(value: float) -> void: mouth_changed.emit(value))
	_replay.playback_finished.connect(
		func(id: String, code: String) -> void:
			if not code.is_empty():
				_cache_errors[id] = code
				_remember_metadata(id, {})
			_notify_audio(id)
			_log("replay_finished", id, {"code": code})
	)
	_logger = logger
	_clock = clock if clock.is_valid() else Time.get_ticks_msec
	process_mode = Node.PROCESS_MODE_ALWAYS
	_invalid_base64.compile("^[A-Za-z0-9+/]*={0,2}$")
	add_child(_player)
	set_process(false)


func _exit_tree() -> void:
	reset()


func _process(_delta: float) -> void:
	if _streams.is_empty():
		set_process(false)
		return
	var now: int = _clock.call()
	_expire_streams(now)
	if not _streams.has(_active):
		return
	_pump_active(_streams[_active], now)


func append_reply_audio(
	id: String,
	encoded: String,
	options: Dictionary = {}
) -> void:
	var is_final := bool(options.get("is_final", false))
	var has_audio_error := bool(options.get("has_audio_error", false))
	var is_ephemeral := bool(options.get("is_ephemeral", false))
	var audio_detail := str(options.get("detail", ""))
	set_process(true)
	if _completed.has(id):
		return
	if not _ensure_stream(id):
		return
	var item: StreamState = _streams[id]
	if item.is_final:
		return
	item.updated_ms = int(_clock.call())
	if is_ephemeral:
		item.is_cache_suppressed = true
		if _cache != null:
			_cache.abort(id)
	if has_audio_error and is_final:
		_fail(id, "REMOTE_AUDIO_ERROR", audio_detail)
		return
	if has_audio_error:
		_log("audio_error", id, {"code": "REMOTE_AUDIO_ERROR", "detail": audio_detail})
	if not encoded.is_empty():
		if not _append_encoded(id, item, encoded):
			return
	if is_final:
		_finish_receive(id, item)


func play_reply(id: String) -> void:
	if _active.is_empty() and _streams.has(id):
		_active = id
		var item: StreamState = _streams[id]
		# 接收中转为播放时沿用已有解码器，避免重复播放前缀。
		if not item.is_final:
			item.waiting_bytes.clear()
		state_changed.emit(get_state())


## 用户语音与回复语音使用同一注入工厂。
func get_decoder_factory() -> DecoderFactory:
	return _decoder_factory


func get_state() -> Dictionary:
	return {
		"active_id": _active,
		"is_playing": _player.playing,
		"queued": _streams.size(),
		"volume": _volume
	}


## 用户语音播放器用它判断 TTS 是否占用输出；缓存重放也算 TTS 占用。
func is_tts_playing() -> bool:
	return _player.playing or _replay.status == ReplayAudioPlayer.Status.PLAYING


## 用户语音下载缓存与 TTS 共用同一账号作用域，避免装配层再传一次路径。
func get_audio_cache() -> AudioCache:
	return _cache


func set_volume(value: float) -> void:
	if not is_finite(value):
		return
	# 70% is the server audio baseline, so 100% is a valid 1.43x gain.
	_volume = clampf(value, 0, AudioLimits.MAX_VOLUME_GAIN)
	_player.volume_linear = _volume
	_replay.set_volume(_volume)
	state_changed.emit(get_state())


func set_auto_play(enabled: bool) -> void:
	_is_auto_play_enabled = enabled
	if not enabled:
		stop_current()
		_silence_queued_streams()


func set_playback_speed(speed: float) -> void:
	if speed not in AudioLimits.PLAYBACK_SPEEDS:
		return
	_playback_speed = speed
	_player.pitch_scale = speed
	_replay.set_playback_speed(speed)


func pause_active_audio() -> void:
	if _player.playing or not _active.is_empty():
		stop_current()
	if _replay.status == ReplayAudioPlayer.Status.PLAYING:
		pause_replay()


func stop_current() -> void:
	if _streams.has(_active):
		var item: StreamState = _streams[_active]
		if item.code.is_empty() and not item.is_stopped:
			item.code = "STOPPED"
		if not item.is_final and _cache != null:
			_cache.abort(_active)
		_complete()


func reset() -> void:
	stop_replay()
	if _cache != null:
		_cache.abort_all()
	for id in _streams:
		_log("audio_playback_finished", id, {"code": "INTERRUPTED"})
	_streams.clear()
	_completed.clear()
	_active = ""
	_stop_player()
	set_process(false)


func set_scope(scope: String) -> Error:
	reset()
	_metadata.clear()
	_metadata_order.clear()
	_cache_errors.clear()
	_error_details.clear()
	# 缓存对纯文字聊天可选：缺少重放能力不得让 transport/账号会话启动失败。
	return _cache.set_scope(scope) if _cache != null else OK


func get_message_audio(id: String) -> Dictionary:
	if not _metadata.has(id):
		_remember_metadata(id, _cache.lookup(id) if _cache != null else {})
	var data: Dictionary = _metadata[id]
	return {
		"available": not data.is_empty(),
		"duration_seconds": data.get("duration", 0.0),
		"waveform": data.get("waveform", PackedFloat32Array()),
		"is_playback_blocked": _player.playing,
		"status": _replay_status_name() if _replay.id == id else "idle",
		"position_seconds": _replay.position if _replay.id == id else 0.0,
		"code": _cache_errors.get(id, ""),
		"detail": _error_details.get(id, "")
	}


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
	if _cache == null:
		return ERR_UNCONFIGURED
	if _player.playing:
		return ERR_BUSY
	if _replay.id == id and _replay.status == ReplayAudioPlayer.Status.PLAYING:
		return OK
	_metadata.erase(id)
	_metadata_order.erase(id)
	if not get_message_audio(id).available:
		_notify_audio(id)
		return ERR_DOES_NOT_EXIST
	stop_replay()
	var result: Error = _replay.start(id, _metadata[id], _cache.open_stream(id), _decoder_factory)
	if result != OK:
		_cache_errors[id] = "REPLAY_FAILED"
		_remember_metadata(id, {})
		_notify_audio(id)
	else:
		_log("replay_started", id)
	return result


func pause_replay() -> void:
	if _replay.status == ReplayAudioPlayer.Status.PLAYING:
		_log("replay_paused", _replay.id)
		_replay.pause()


func resume_replay() -> void:
	if not _player.playing and _replay.status == ReplayAudioPlayer.Status.PAUSED:
		_log("replay_resumed", _replay.id)
		_replay.resume()


func stop_replay() -> void:
	var replay_id := _replay.id
	if not replay_id.is_empty():
		_log("replay_stopped", replay_id)
		_replay.stop()
		_notify_audio(replay_id)


func _silence_queued_streams() -> void:
	for item: StreamState in _streams.values():
		item.is_stopped = true
		item.waiting_bytes.clear()
		if item.decoder != null:
			item.decoder.read_frames(item.decoder.get_status().get("queued_frames", 0))


func _log(event: String, id: String, fields: Dictionary = {}) -> void:
	var mapped: Dictionary = EVENT_MAP.get(
		event,
		{"category": "business", "event": event, "level": "INFO", "phase": LogSchema.PHASE_UNKNOWN}
	)
	var scoped := _log_fields(event, id, fields, mapped)
	_logger.record_as(mapped.get("category", "business"), mapped.get("event", event), scoped)


func _log_fields(event: String, id: String, fields: Dictionary, mapped: Dictionary) -> Dictionary:
	var scoped := fields.duplicate(true)
	scoped["reply_id"] = id
	scoped["phase"] = mapped.get("phase", LogSchema.PHASE_UNKNOWN)
	scoped["level"] = mapped.get("level", "INFO")
	if mapped.get("category", "") == "storage":
		scoped["scope"] = "file"
		scoped["operation"] = "cache_write"
		scoped["outcome"] = "failure"
		scoped["duration_ms"] = 0
	_apply_audio_defaults(event, mapped, scoped)
	return scoped


func _apply_audio_defaults(event: String, mapped: Dictionary, scoped: Dictionary) -> void:
	if event == "audio_underrun" and not scoped.has("code"):
		scoped["code"] = "BUFFER_LIMIT"
	if event == "replay_preempted" and not scoped.has("code"):
		scoped["code"] = "INTERRUPTED"
	if mapped.get("level", "INFO") in ["ERROR", "WARN"] and not scoped.has("code"):
		scoped["code"] = (
			"AUDIO_ERROR" if mapped.get("category", "") == "business" else "CACHE_WRITE_FAILED"
		)


func _end_receive(id: String) -> void:
	var item: StreamState = _streams[id]
	if not item.is_final:
		item.is_final = true
		_log(
			"audio_receive_finished", id, {"code": item.code, "detail": _error_details.get(id, "")}
		)


func _fail(id: String, code: String, detail: String = "") -> void:
	var item: StreamState = _streams[id]
	item.code = code
	item.waiting_bytes.clear()
	_error_details[id] = detail
	if _cache != null:
		_cache.abort(id)
	item.decoder = null
	_log("audio_error", id, {"code": code, "detail": detail})
	_end_receive(id)
	if id == _active:
		_stop_player()


func _stop_player() -> void:
	_player.stop()
	_playback = null
	_pushed = 0
	_drain_at = 0
	mouth_changed.emit(AudioLimits.MOUTH_CLOSED)
	state_changed.emit(get_state())
	_notify_all_audio()


func _complete() -> void:
	var id := _active
	var code: String = _streams[id].code
	if code.is_empty() and _streams[id].is_stopped:
		code = SKIPPED
	_completed[id] = true
	_streams.erase(id)
	_active = ""
	_stop_player()
	_log("audio_playback_finished", id, {"code": code, "detail": _error_details.get(id, "")})
	playback_finished.emit(id, code)


func _expire_streams(now: int) -> void:
	for id in _streams.keys():
		if (
			not _streams[id].is_final
			and now - int(_streams[id].updated_ms) >= AudioLimits.RECEIVE_TIMEOUT_MS
		):
			_fail(id, "AUDIO_TIMEOUT", "no audio received for 60 seconds")


func _pump_active(item: StreamState, now: int) -> void:
	if not item.waiting_bytes.is_empty() and not _restore_chunk(item):
		return
	if item.decoder == null or item.is_stopped or not _is_auto_play_enabled:
		if item.is_final:
			_complete()
		return
	var status: Dictionary = item.decoder.get_status()
	if _playback == null:
		if not _start_playback(item, status):
			return
	_pump_playback(item, status, now)


func _cache_failed(id: String) -> void:
	_streams[id].is_cache_suppressed = true
	_cache.abort(id)
	_cache_errors[id] = "CACHE_WRITE_FAILED"
	_error_details[id] = "audio cache write failed"
	_log("cache_error", id, {"code": "CACHE_WRITE_FAILED", "detail": _error_details[id]})
	_notify_audio(id)


func _notify_audio(id: String) -> void:
	if not id.is_empty():
		message_audio_changed.emit(id, get_message_audio(id))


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


func _stream_limit() -> String:
	if _streams.size() >= AudioLimits.MAX_PENDING_REPLIES:
		return "pending reply limit reached"
	var receiving := 0
	for item: StreamState in _streams.values():
		if not item.is_final:
			receiving += 1
	if receiving >= AudioLimits.MAX_RECEIVING_STREAMS:
		return "concurrent audio receive limit reached"
	return ""


func _ensure_stream(id: String) -> bool:
	if not _streams.has(id):
		var limit := _stream_limit()
		if not limit.is_empty():
			_completed[id] = true
			_error_details[id] = limit
			_log("audio_error", id, {"code": "BUFFER_LIMIT", "detail": _error_details[id]})
			_log(
				"audio_receive_finished", id, {"code": "BUFFER_LIMIT", "detail": _error_details[id]}
			)
			_log(
				"audio_playback_finished",
				id,
				{"code": "BUFFER_LIMIT", "detail": _error_details[id]}
			)
			playback_finished.emit(id, "BUFFER_LIMIT")
			return false
		var item := StreamState.new()
		item.is_stopped = not _is_auto_play_enabled
		item.updated_ms = int(_clock.call())
		_streams[id] = item
	return true


func _append_encoded(id: String, item: StreamState, encoded: String) -> bool:
	if not _valid_encoded_audio(encoded):
		_fail(id, "INVALID_BASE64", "audio fragment is not valid base64")
		return false
	var bytes := Marshalls.base64_to_raw(encoded)
	if bytes.is_empty() or Marshalls.raw_to_base64(bytes) != encoded:
		_fail(id, "INVALID_BASE64", "audio fragment failed base64 round-trip")
		return false
	_log("audio_received", id, {"bytes": bytes.size()})
	if id != _active and not item.is_stopped and not _queue_bytes(id, item, bytes):
		return false
	_append_cache(id, item, bytes)
	if not _ensure_decoder(id, item):
		return false
	var status: Dictionary = item.decoder.append(bytes)
	if not status.get("ok", false):
		_fail(
			id,
			status.get("code", "AUDIO_ERROR"),
			str(status.get("detail", "decoder rejected audio fragment"))
		)
		return false
	if status.get("sample_rate", 0) > 0 and not item.has_format_logged:
		_log("audio_format", id, status)
		item.has_format_logged = true
	_log(
		"audio_decoded",
		id,
		{"frames": status.get("decoded_frames", 0), "queued": status.get("queued_frames", 0)}
	)
	if item.is_stopped or not _is_auto_play_enabled:
		item.decoder.read_frames(status.get("queued_frames", 0))
	return _check_queued_frames(id)


# 等待播放时只保留原始字节，不依赖磁盘缓存，临时语音也能按序播放。
func _queue_bytes(id: String, item: StreamState, bytes: PackedByteArray) -> bool:
	var total := bytes.size()
	for other: StreamState in _streams.values():
		total += other.waiting_bytes.size()
	if total > AudioLimits.MAX_WAITING_BYTES:
		_fail(id, "BUFFER_LIMIT", "waiting audio exceeds 16 MiB")
		return false
	item.waiting_bytes.append_array(bytes)
	return true


# 每帧至多补一块，避免长句轮到播放时在主线程一次性重新解码整句。
func _restore_chunk(item: StreamState) -> bool:
	if not _ensure_decoder(_active, item):
		return false
	var status := item.decoder.get_status()
	if int(status.get("queued_frames", 0)) >= AudioLimits.PUSH_CHUNK_FRAMES:
		return true
	var chunk := item.waiting_bytes.slice(item.read_offset, item.read_offset + AudioLimits.READ_CHUNK_BYTES)
	item.read_offset += chunk.size()
	status = item.decoder.append(chunk)
	if status.get("ok", false) and item.read_offset == item.waiting_bytes.size():
		item.waiting_bytes.clear()
		status = item.decoder.finish()
	if not status.get("ok", false):
		_fail(_active, status.get("code", "AUDIO_ERROR"), "cannot decode queued audio")
		return false
	return _check_queued_frames(_active)


func _append_cache(id: String, item: StreamState, bytes: PackedByteArray) -> void:
	if _cache != null and not item.is_cache_suppressed:
		if not item.has_cache_started:
			var result: Error = _cache.begin(id)
			if result == ERR_ALREADY_EXISTS:
				item.is_cache_suppressed = true
			elif result != OK:
				_cache_failed(id)
			else:
				item.has_cache_started = true
		if (
			item.has_cache_started
			and not item.is_cache_suppressed
			and _cache.append(id, bytes) != OK
		):
			_cache_failed(id)


func _check_queued_frames(id: String) -> bool:
	var queued_frames := 0
	for other: StreamState in _streams.values():
		if other.decoder != null:
			queued_frames += int(other.decoder.get_status().get("queued_frames", 0))
	if queued_frames * 8 > AudioLimits.MAX_QUEUED_PCM_BYTES:
		_fail(id, "BUFFER_LIMIT", "decoder queue exceeds 16 MiB")
		return false
	return true


func _finish_receive(id: String, item: StreamState) -> void:
	if item.decoder != null:
		var status: Dictionary = item.decoder.finish()
		if not status.get("ok", false):
			_fail(
				id,
				status.get("code", "AUDIO_ERROR"),
				str(status.get("detail", "decoder failed to finish audio stream"))
			)
			return
		_commit_cache(id, item, status)
		if id != _active:
			item.decoder = null
	_end_receive(id)


func _commit_cache(id: String, item: StreamState, status: Dictionary) -> void:
	if _cache != null and item.has_cache_started and not item.is_cache_suppressed:
		if _cache.commit(id, status, item.decoder.get_waveform()) != OK:
			_cache_failed(id)
		else:
			_metadata.erase(id)
			_metadata_order.erase(id)
			_notify_audio(id)


func _start_playback(item: StreamState, status: Dictionary) -> bool:
	if (
		status.get("sample_rate", 0) == 0
		or status.get("queued_frames", 0) == 0
		or (
			not item.is_final
			and (
				status.get("queued_frames", 0)
				< status.get("sample_rate", 0) * AudioLimits.START_BUFFER_SECONDS
			)
		)
	):
		return false
	if not _replay.id.is_empty():
		_log("replay_preempted", _replay.id)
		stop_replay()
	var generator := AudioStreamGenerator.new()
	generator.mix_rate = status.get("sample_rate", 0)
	generator.buffer_length = AudioLimits.GENERATOR_BUFFER_SECONDS
	_player.stream = generator
	_player.play()
	_playback = _player.get_stream_playback()
	_capacity = _playback.get_frames_available()
	_pushed = 0
	_skips = _playback.get_skips()
	_log(
		"audio_playback_started",
		_active,
		{
			"sample_rate": status.get("sample_rate", 0),
			"volume": _volume,
			"latency_ms": AudioServer.get_output_latency() * 1000
		}
	)
	state_changed.emit(get_state())
	_notify_all_audio()
	return true


func _pump_playback(item: StreamState, status: Dictionary, now: int) -> void:
	var available := _playback.get_frames_available()
	var buffered := _capacity - available
	var heard := maxi(
		0,
		(
			_pushed
			- buffered
			- int(AudioServer.get_output_latency() * status.get("sample_rate", 0) * _playback_speed)
		)
	)
	mouth_changed.emit(clampf(item.decoder.get_amplitude(heard) * AudioLimits.MOUTH_GAIN, 0, 1))
	var skips := _playback.get_skips()
	if skips > _skips and not item.is_final:
		# 同一句只记一次：流式 TTS 短暂饥饿会连续触发很多帧，重复 WARN 只会淹没日志。
		if not item.underrun_logged:
			item.underrun_logged = true
			_log("audio_underrun", _active, {"skips": skips - _skips})
	_skips = skips
	var count := mini(
		available, mini(int(status.get("queued_frames", 0)), AudioLimits.PUSH_CHUNK_FRAMES)
	)
	if count > 0:
		var frames: PackedVector2Array = item.decoder.read_frames(count)
		if not _playback.push_buffer(frames):
			_fail(_active, "PLAYBACK_FAILED", "AudioStreamGeneratorPlayback.push_buffer failed")
			return
		_pushed += frames.size()
		_drain_at = 0
	elif item.is_final and item.waiting_bytes.is_empty() and buffered == 0:
		if _drain_at == 0:
			_drain_at = (
				now
				+ ceili(
					(AudioServer.get_output_latency() + AudioServer.get_time_to_next_mix()) * 1000
				)
				+ AudioLimits.DRAIN_MARGIN_MS
			)
		elif now >= _drain_at:
			_complete()


func _ensure_decoder(id: String, item: StreamState) -> bool:
	if item.decoder == null:
		item.decoder = _decoder_factory.create_decoder()
		if item.decoder == null:
			_fail(id, "DECODER_UNAVAILABLE", "decoder factory returned null")
			return false
	return true


func _valid_encoded_audio(encoded: String) -> bool:
	return (
		encoded.length() <= AudioLimits.MAX_BASE64_AUDIO_CHARS
		and encoded.length() % 4 == 0
		and _invalid_base64.search(encoded) != null
	)


func _replay_status_name() -> String:
	match _replay.status:
		ReplayAudioPlayer.Status.PLAYING:
			return "playing"
		ReplayAudioPlayer.Status.PAUSED:
			return "paused"
		_:
			return "idle"
