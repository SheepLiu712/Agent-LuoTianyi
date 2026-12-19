extends Node
## 历史用户语音：按 uuid 懒加载、本地缓存优先、同一时刻只播放一条。
## 服务端回复语音（reply_audio / TTS）优先：TTS 播放中拒绝启动用户语音，
## TTS 一开始播放就立刻中断用户语音。
## 媒体接口要求的 history_epoch 与 character_id 由历史同步通过 set_history_epoch 提供，
## 本地语音仅在同一角色、历史版本内复用。

signal playback_state_changed(id: String, state: Dictionary)

const MediaApi = preload("res://src/network/media_api.gd")
const AudioCache = preload("res://src/storage/audio_cache.gd")
const ClientLog = preload("res://src/logging/client_log.gd")
const ModuleLogger = preload("res://src/logging/module_logger.gd")
const ReplyAudio = preload("res://src/media/reply_audio.gd")
const AudioLimits = preload("res://src/media/audio_playback_limits.gd")
const Wav = preload("res://src/storage/wav_metadata.gd")
const DecoderFactory = preload("res://src/media/decoder_factory.gd")

const CACHE_PURPOSE := MediaApi.DEFAULT_PURPOSE
const MAX_DECODE_FRAMES := Wav.MAX_RATE * Wav.MAX_SECONDS
const STATE_EMIT_MS := 200

var _decoder_factory: DecoderFactory
var _api: MediaApi
var _cache: AudioCache
var _tts: ReplyAudio
var _logger: ClientLog
var _log: ModuleLogger
var _session: Dictionary = {}
var _history_epoch := ""
var _character_id := ""
var _states: Dictionary[String, Dictionary] = {}
var _generation := 0
var _active := ""
var _player := AudioStreamPlayer.new()
var _playback: AudioStreamGeneratorPlayback
var _frames := PackedVector2Array()
var _frame_offset := 0
var _sample_rate := 0
var _duration_ms := 0
var _started_ms := 0
var _end_ms := 0


func _init(
	cache: AudioCache,
	logger: ClientLog,
	tts: ReplyAudio = null,
	api: MediaApi = null,
	decoder_factory: DecoderFactory = null
) -> void:
	_decoder_factory = decoder_factory if decoder_factory != null else DecoderFactory.new()
	_cache = cache
	_logger = logger
	_log = logger.create_module_logger("audio")
	_tts = tts
	_api = api if api != null else MediaApi.new(logger)
	add_child(_api)
	add_child(_player)
	_player.process_mode = Node.PROCESS_MODE_ALWAYS
	set_process(false)
	if _tts != null and _tts.has_signal("state_changed"):
		_tts.state_changed.connect(_on_tts_state_changed)


## 切号/重连入口：丢弃旧代次的所有在途结果与播放状态。
func _process(_delta: float) -> void:
	if _active.is_empty() or _playback == null:
		set_process(false)
		return
	var available := _playback.get_frames_available()
	var remaining := _frames.size() - _frame_offset
	if remaining > 0 and available > 0:
		var count := mini(available, mini(remaining, AudioLimits.PUSH_CHUNK_FRAMES))
		var chunk := _frames.slice(_frame_offset, _frame_offset + count)
		if _playback.push_buffer(chunk):
			_frame_offset += count
	var now := Time.get_ticks_msec()
	if _frame_offset >= _frames.size() and now >= _end_ms:
		_complete()
		return
	if now - int(_states.get(_active, {}).get("emitted_ms", 0)) >= STATE_EMIT_MS:
		_emit_active_position()


static func _decode_failure(code: String) -> Dictionary:
	return {"ok": false, "code": code}


func start(session: Dictionary) -> void:
	stop()
	_session = session.duplicate(true)
	_history_epoch = ""
	_character_id = ""
	_states.clear()


## 历史同步得到（或换成）新的历史版本时调用；空版本表示还没同步或已停止。
## 相同 UUID 在新版历史中可能对应另一段录音。先停止旧播放，再废弃状态和在途请求。
func set_history_epoch(epoch: String, character_id: String = "") -> void:
	if epoch == _history_epoch and character_id == _character_id:
		return
	_stop_playback()
	_history_epoch = epoch
	_character_id = character_id
	_forget_statuses()


func stop() -> void:
	_generation += 1
	if _api != null:
		_api.cancel()
	_stop_playback()


## TTS 启动时的抢占入口；与 stop 一样使在途下载失效。
func interrupt() -> void:
	stop()


## 未知 id 返回空字典：界面用历史 media 字段自行展示时长，不触发磁盘或网络。
func get_state(id: String) -> Dictionary:
	return _states.get(id, {})


## 点击播放/停止。返回本次操作后的状态；协程未 await 时界面仍会收到 changed。
func play_async(id: String, should_ignore_cache: bool = false) -> Dictionary:
	if id.is_empty():
		return _publish(id, _error_state(id, "INVALID_INPUT"))
	if _is_tts_busy():
		return _publish(id, _error_state(id, "TTS_PLAYING", _known_duration(id), _known_mime(id)))
	if _session.is_empty():
		return _publish(id, _error_state(id, "NOT_LOGGED_IN"))
	_generation += 1
	var generation := _generation
	if _api != null:
		_api.cancel()
	_stop_playback()
	_publish(
		id,
		{
			"id": id,
			"available": true,
			"status": "loading",
			"code": "",
			"detail": "",
			"duration_ms": _known_duration(id),
			"mime_type": _known_mime(id),
			"position": 0.0,
		}
	)
	var loaded: Dictionary = await _load_async(id, generation, should_ignore_cache)
	if not is_inside_tree() or generation != _generation:
		return get_state(id)
	if not loaded.ok:
		var code := str(loaded.get("code", "AUDIO_ERROR"))
		var detail := str(loaded.get("detail", ""))
		if code != "CANCELLED":
			_log.warn(
				"audio_error",
				{"operation": "play", "phase": "failed", "code": code, "detail": detail}
			)
		var state := _error_state(
			id,
			code,
			int(loaded.get("duration_ms", _known_duration(id))),
			str(loaded.get("mime_type", _known_mime(id)))
		)
		state["detail"] = detail
		return _publish(id, state)
	return _start_playback(id, loaded)


func _load_async(id: String, generation: int, should_ignore_cache: bool) -> Dictionary:
	if _history_epoch.is_empty() or _character_id.is_empty():
		return {"ok": false, "code": "HISTORY_NOT_READY"}
	if not should_ignore_cache:
		var cached := _load_cached(id)
		if not cached.is_empty():
			return cached
	if _api == null:
		return {"ok": false, "code": "NETWORK_UNAVAILABLE"}
	var request_session := _request_session()
	return await _fetch_remote_status_async(id, generation, request_session)


func _fetch_remote_status_async(
	id: String, generation: int, request_session: Dictionary
) -> Dictionary:
	await _wait_idle_async()
	if not is_inside_tree() or generation != _generation:
		return {"ok": false, "code": "CANCELLED"}
	var status: Dictionary = await _api.fetch_status_async(
		request_session, [{"message_uuid": id, "purpose": CACHE_PURPOSE}]
	)
	if not is_inside_tree() or generation != _generation:
		return {"ok": false, "code": "CANCELLED"}
	if not status.ok:
		return status
	var item := _first_item(status, id)
	if item.is_empty() or not bool(item.get("available", false)):
		return {
			"ok": false,
			"code": "MEDIA_UNAVAILABLE",
			"duration_ms": int(item.get("duration_ms", 0)),
			"mime_type": str(item.get("mime_type", ""))
		}
	return await _download_remote_audio_async(id, generation, request_session, item)


func _download_remote_audio_async(
	id: String, generation: int, request_session: Dictionary, item: Dictionary
) -> Dictionary:
	await _wait_idle_async()
	if not is_inside_tree() or generation != _generation:
		return {"ok": false, "code": "CANCELLED"}
	var downloaded: Dictionary = await _api.download_async(request_session, id, CACHE_PURPOSE)
	if not is_inside_tree() or generation != _generation:
		return {"ok": false, "code": "CANCELLED"}
	if not downloaded.ok:
		return downloaded
	return _accept_download(id, downloaded, item)


## 命中且能解码时返回加载结果；未命中返回空字典，缓存文件损坏时删掉后按未命中处理。
func _load_cached(id: String) -> Dictionary:
	var cached := _cached(id)
	if cached.is_empty():
		return {}
	var bytes: PackedByteArray = _cache.read_cached_bytes(str(cached.path))
	var decoded := _decode(bytes, _entry_mime(cached))
	if not decoded.ok:
		_cache.remove(id)
		return {}
	return {
		"ok": true,
		"bytes": bytes,
		"mime_type": _entry_mime(cached),
		"duration_ms":
		int(
			float(cached.get("frames", 0)) * 1000.0 / maxf(1.0, float(cached.get("sample_rate", 0)))
		),
		"decoded": decoded,
	}


func _accept_download(id: String, downloaded: Dictionary, item: Dictionary) -> Dictionary:
	var data: Dictionary = downloaded.get("data", {})
	var bytes: PackedByteArray = data.get("bytes", PackedByteArray())
	var mime := str(data.get("mime_type", ""))
	if mime.is_empty():
		mime = str(item.get("mime_type", ""))
	var decoded := _decode(bytes, mime)
	if not decoded.ok:
		return decoded
	_store(id, bytes, decoded, mime)
	var duration_ms := int(item.get("duration_ms", 0))
	if duration_ms <= 0:
		duration_ms = decoded.duration_ms
	return {
		"ok": true,
		"bytes": bytes,
		"mime_type": mime,
		"duration_ms": duration_ms,
		"decoded": decoded
	}


func _wait_idle_async() -> void:
	if _api == null:
		return
	var deadline := Time.get_ticks_msec() + AudioLimits.IDLE_WAIT_TIMEOUT_MS
	while _api.is_busy() and Time.get_ticks_msec() < deadline:
		if not is_inside_tree():
			return
		await get_tree().process_frame


func _cached(id: String) -> Dictionary:
	if _cache == null:
		return {}
	var entry: Dictionary = _cache.lookup(id)
	if entry.get("purpose") != CACHE_PURPOSE:
		return {}
	if entry.get("history_epoch") != _history_epoch or entry.get("character_id") != _character_id:
		# 同名的旧用户语音不能占住新录音的缓存位置。角色合成语音不会进入此分支。
		_cache.remove(id)
		return {}
	return entry


func _store(id: String, bytes: PackedByteArray, decoded: Dictionary, mime: String) -> void:
	if _cache == null:
		return
	if not _cached(id).is_empty():
		return
	var status := {
		"ok": true,
		"finished": true,
		"sample_rate": decoded.sample_rate,
		"channels": decoded.channels,
		"bits": decoded.bits,
		"decoded_frames": decoded.frames,
		"input_bytes": bytes.size(),
	}
	if _cache.begin(id) != OK:
		return
	if _cache.append(id, bytes) != OK:
		_cache.abort(id)
		return
	var result: Error = _cache.commit(
		id,
		status,
		decoded.waveform,
		CACHE_PURPOSE,
		{"mime_type": mime, "history_epoch": _history_epoch, "character_id": _character_id}
	)
	if result != OK:
		_cache.abort(id)


func _decode(bytes: PackedByteArray, mime: String) -> Dictionary:
	if bytes.is_empty():
		return _decode_failure("EMPTY_AUDIO")
	if _looks_like_mp4(bytes, mime):
		return _decode_m4a(bytes)
	return _decode_wav(bytes)


func _decode_m4a(bytes: PackedByteArray) -> Dictionary:
	var decoder: DecoderFactory.M4aDecoderPort = _decoder_factory.create_m4a()
	if decoder == null:
		return _decode_failure("AAC_DECODER_UNAVAILABLE")
	if not decoder.open(bytes):
		var status: Dictionary = decoder.get_status()
		decoder.close()
		return _decode_failure(str(status.get("code", "AAC_DECODE_FAILED")))
	var status: Dictionary = decoder.get_status()
	var frames := int(status.get("frames", 0))
	var rate := int(status.get("sample_rate", 0))
	var channels := int(status.get("channels", 0))
	if (
		not bool(status.get("ok", false))
		or frames <= 0
		or rate <= 0
		or channels <= 0
		or frames > MAX_DECODE_FRAMES
	):
		decoder.close()
		return _decode_failure(str(status.get("code", "AAC_DECODE_FAILED")))
	var pcm: PackedVector2Array = decoder.read_frames(frames)
	decoder.close()
	if pcm.size() != frames:
		return _decode_failure("AAC_DECODE_FAILED")
	return {
		"ok": true,
		"code": "OK",
		"frames": frames,
		"sample_rate": rate,
		"channels": channels,
		"bits": 32,
		"duration_ms": int(float(frames) * 1000.0 / maxf(1.0, float(rate))),
		"pcm": pcm,
		"waveform": _waveform(pcm),
	}


func _decode_wav(bytes: PackedByteArray) -> Dictionary:
	var decoder: DecoderFactory.StreamDecoder = _decoder_factory.create_decoder()
	if decoder != null:
		var status: Dictionary = decoder.append(bytes)
		if bool(status.get("ok", false)):
			status = decoder.finish()
		if not bool(status.get("ok", false)):
			return _decode_failure(str(status.get("code", "INVALID_WAV")))
		var frames := int(status.get("decoded_frames", 0))
		var rate := int(status.get("sample_rate", 0))
		var channels := int(status.get("channels", 0))
		if frames <= 0 or rate <= 0 or channels <= 0 or frames > MAX_DECODE_FRAMES:
			return _decode_failure("INVALID_WAV")
		var pcm: PackedVector2Array = decoder.read_frames(frames)
		var waveform: PackedFloat32Array = decoder.get_waveform(Wav.BUCKETS)
		return {
			"ok": true,
			"code": "OK",
			"frames": frames,
			"sample_rate": rate,
			"channels": channels,
			"bits": int(status.get("bits", 16)),
			"duration_ms": int(float(frames) * 1000.0 / maxf(1.0, float(rate))),
			"pcm": pcm,
			"waveform": waveform if waveform.size() == Wav.BUCKETS else _waveform(pcm),
		}
	return _decode_wav_fallback(bytes)


## 原生扩展缺席时的纯 GDScript WAV 解析；只为 WAV 兜底，绝不为 M4A 伪造支持。
func _decode_wav_fallback(bytes: PackedByteArray) -> Dictionary:
	var info := Wav.describe_wav(bytes)
	if not bool(info.get("ok", false)):
		return _decode_failure(str(info.get("code", "INVALID_WAV")))
	var frames := int(info.get("frames", 0))
	if frames <= 0 or frames > MAX_DECODE_FRAMES:
		return _decode_failure("INVALID_WAV")
	var pcm := Wav.decode_pcm(bytes, info)
	if pcm.size() != frames:
		return _decode_failure("INVALID_WAV")
	return {
		"ok": true,
		"code": "OK",
		"frames": frames,
		"sample_rate": int(info.get("sample_rate", 0)),
		"channels": int(info.get("channels", 0)),
		"bits": int(info.get("bits", 0)),
		"duration_ms": int(float(frames) * 1000.0 / maxf(1.0, float(info.get("sample_rate", 0)))),
		"pcm": pcm,
		"waveform": Wav.compute_waveform(bytes, info, Wav.BUCKETS),
	}


func _start_playback(id: String, loaded: Dictionary) -> Dictionary:
	var decoded: Dictionary = loaded.decoded
	var pcm: PackedVector2Array = decoded.pcm
	if pcm.is_empty():
		return _publish(
			id, _error_state(id, "EMPTY_AUDIO", int(loaded.duration_ms), str(loaded.mime_type))
		)
	_active = id
	_frames = pcm
	_frame_offset = 0
	_sample_rate = int(decoded.sample_rate)
	_duration_ms = int(loaded.get("duration_ms", decoded.duration_ms))
	if _duration_ms <= 0:
		_duration_ms = int(decoded.duration_ms)
	var generator := AudioStreamGenerator.new()
	generator.mix_rate = _sample_rate
	generator.buffer_length = AudioLimits.USER_GENERATOR_BUFFER_SECONDS
	_player.stream = generator
	_player.play()
	_playback = _player.get_stream_playback()
	if _playback == null:
		_log.warn(
			"audio_error",
			{
				"operation": "play",
				"phase": "playback",
				"code": "PLAYBACK_FAILED",
				"detail": "AudioStreamGeneratorPlayback unavailable"
			}
		)
		_stop_playback()
		return _publish(
			id, _error_state(id, "PLAYBACK_FAILED", _duration_ms, str(loaded.mime_type))
		)
	if _cache != null:
		var pin_error: Error = _cache.set_pinned(id, true)
		if pin_error != OK:
			_log.warn(
				"storage_cache_write_failed",
				{"operation": "pin", "code": "CACHE_PIN_FAILED", "detail": error_string(pin_error)}
			)
	_started_ms = Time.get_ticks_msec()
	_end_ms = _started_ms + int(decoded.duration_ms) + AudioLimits.USER_PLAYBACK_TAIL_MS
	set_process(true)
	return _publish(
		id,
		{
			"id": id,
			"available": true,
			"status": "playing",
			"code": "",
			"detail": "",
			"duration_ms": _duration_ms,
			"mime_type": str(loaded.mime_type),
			"position": 0.0,
		}
	)


func _emit_active_position() -> void:
	var state: Dictionary = _states.get(_active, {})
	if state.is_empty():
		return
	state["position"] = minf(
		float(_duration_ms) / 1000.0, float(Time.get_ticks_msec() - _started_ms) / 1000.0
	)
	state["emitted_ms"] = Time.get_ticks_msec()
	_states[_active] = state
	playback_state_changed.emit(_active, state.duplicate(true))


func _complete() -> void:
	var id := _active
	var duration := _duration_ms
	var mime := str(_states.get(id, {}).get("mime_type", ""))
	_stop_playback()
	_publish(
		id,
		{
			"id": id,
			"available": true,
			"status": "idle",
			"code": "",
			"detail": "",
			"duration_ms": duration,
			"mime_type": mime,
			"position": duration / 1000.0,
		}
	)


func _stop_playback() -> void:
	if not _active.is_empty():
		_player.stop()
		if _cache != null:
			# 停止播放时取消缓存锁定仅影响后续淘汰顺序，不影响当前播放状态。
			_cache.set_pinned(_active, false)
		var state: Dictionary = _states.get(_active, {})
		if not state.is_empty():
			state["status"] = "idle"
			state["position"] = 0.0
			state["code"] = ""
			state["detail"] = ""
			_states[_active] = state
			playback_state_changed.emit(_active, state.duplicate(true))
	_active = ""
	_playback = null
	_frames = PackedVector2Array()
	_frame_offset = 0
	_sample_rate = 0
	_duration_ms = 0
	_started_ms = 0
	_end_ms = 0
	set_process(false)


func _on_tts_state_changed(state: Dictionary) -> void:
	if bool(state.get("is_playing", false)) and not _active.is_empty():
		interrupt()


func _is_tts_busy() -> bool:
	return _tts != null and _tts.is_tts_playing()


## 账号 session 加上历史同步给出的版本与角色：服务端 /media/status 与
## /media/messages/{uuid}/{purpose} 都要求 character_id 和 history_epoch（history_routes.py）。
func _request_session() -> Dictionary:
	var session := _session.duplicate(true)
	session["history_epoch"] = _history_epoch
	if not _character_id.is_empty():
		session["character_id"] = _character_id
	return session


## 手动清理只取消下载，保留正在播放的录音。历史版本切换则先停止播放。
func cancel_downloads() -> void:
	_forget_statuses("CANCELLED")


func _forget_statuses(reason: String = "HISTORY_EPOCH_MISMATCH") -> void:
	var stale: Dictionary = {}
	var cleared: Array = []
	for id in _states:
		if str(_states[id].get("status", "")) == "loading":
			stale[id] = _states[id]
		elif id != _active:
			cleared.append(id)
	_generation += 1
	if _api != null:
		_api.cancel()
	var active: Dictionary = _states.get(_active, {})
	_states.clear()
	if not active.is_empty():
		_states[_active] = active
	for id in stale:
		_publish(
			id,
			_error_state(
				id,
				reason,
				int(stale[id].get("duration_ms", 0)),
				str(stale[id].get("mime_type", ""))
			)
		)
	# 不写回 _states：get_state 仍返回空，下次点击按新版本重新查询。
	# 不带 available 和时长，气泡沿用历史记录里的媒体信息。
	for id in cleared:
		playback_state_changed.emit(
			id, {"id": id, "status": "idle", "code": "", "detail": "", "position": 0.0}
		)


func _first_item(response: Dictionary, id: String) -> Dictionary:
	for raw in response.get("data", {}).get("items", []):
		if (
			raw is Dictionary
			and str(raw.get("message_uuid", "")) == id
			and str(raw.get("purpose", "")) == CACHE_PURPOSE
		):
			return raw
	return {}


func _known_duration(id: String) -> int:
	return int(_states.get(id, {}).get("duration_ms", 0))


func _known_mime(id: String) -> String:
	return str(_states.get(id, {}).get("mime_type", ""))


func _entry_mime(entry: Dictionary) -> String:
	return str(entry.get("mime_type", "audio/wav"))


func _error_state(id: String, code: String, duration_ms: int = 0, mime: String = "") -> Dictionary:
	return {
		"id": id,
		"available": false,
		"status": "error",
		"code": code,
		"detail": "",
		"duration_ms": duration_ms,
		"mime_type": mime,
		"position": 0.0,
	}


func _publish(id: String, state: Dictionary) -> Dictionary:
	state["emitted_ms"] = Time.get_ticks_msec()
	_states[id] = state
	playback_state_changed.emit(id, state.duplicate(true))
	return get_state(id)


func _looks_like_mp4(bytes: PackedByteArray, mime: String) -> bool:
	if (
		mime.to_lower().begins_with("audio/mp4")
		or mime.to_lower().begins_with("audio/aac")
		or mime.to_lower().contains("m4a")
	):
		return true
	return bytes.size() >= 12 and bytes.slice(4, 8).get_string_from_ascii() == "ftyp"


func _waveform(pcm: PackedVector2Array) -> PackedFloat32Array:
	var output := PackedFloat32Array()
	output.resize(Wav.BUCKETS)
	if pcm.is_empty():
		return output
	for bucket in Wav.BUCKETS:
		var start := int(float(bucket) * pcm.size() / Wav.BUCKETS)
		var end := mini(
			pcm.size(), maxi(start + 1, int(float(bucket + 1) * pcm.size() / Wav.BUCKETS))
		)
		var peak := 0.0
		for index in range(start, end):
			var value: Vector2 = pcm[index]
			peak = maxf(peak, sqrt((value.x * value.x + value.y * value.y) * 0.5))
		output[bucket] = clampf(peak, 0.0, 1.0)
	return output
