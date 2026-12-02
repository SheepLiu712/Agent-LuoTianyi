extends Node
## 历史用户语音：按 uuid 懒加载、本地缓存优先、同一时刻只播放一条。
## 服务端回复语音（reply_audio / TTS）优先：TTS 播放中拒绝启动用户语音，
## TTS 一开始播放就立刻中断用户语音。
## 媒体接口要求的 history_epoch 与 character_id 由历史同步通过 set_history_epoch 提供，
## 账号 session 里没有这两项。

signal changed(id: String, state: Dictionary)

const MediaApi = preload("res://src/network/media_api.gd")
const Wav = preload("res://src/storage/wav_metadata.gd")
const NativeDecoderFactory = preload("res://src/platform/native_decoder_factory.gd")

const CACHE_PURPOSE := "user_audio"
const MAX_DECODE_FRAMES := 192000 * 1800
const STATE_EMIT_MS := 200

var _api: Node
var _cache: RefCounted
var _tts: Node
var _logger: RefCounted
var _log: RefCounted
var _session: Dictionary = {}
var _history_epoch := ""
var _character_id := ""
var _states: Dictionary = {}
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


func _init(cache: RefCounted, logger: RefCounted, tts: Node = null, api: Node = null) -> void:
	_cache = cache
	_logger = logger
	_log = logger.for_module("audio")
	_tts = tts
	_api = api if api != null else MediaApi.new(logger)
	add_child(_api)
	add_child(_player)
	_player.process_mode = Node.PROCESS_MODE_ALWAYS
	set_process(false)
	if _tts != null and _tts.has_signal("state_changed"):
		_tts.state_changed.connect(_on_tts_state_changed)


## 切号/重连入口：丢弃旧代次的所有在途结果与播放状态。
func start(session: Dictionary) -> void:
	stop()
	_session = session.duplicate(true)
	_history_epoch = ""
	_character_id = ""
	_states.clear()


## 历史同步得到（或换成）新的历史版本时调用；空版本表示还没同步或已停止。
## 版本变化后，内存里按旧版本查到的 /media/status 结果作废，按旧版本发出的请求一并作废。
## 磁盘上的语音文件按消息 uuid 缓存、内容不随历史版本变化，不删除，之后照常命中。
func set_history_epoch(epoch: String, character_id: String = "") -> void:
	if epoch == _history_epoch and character_id == _character_id:
		return
	_history_epoch = epoch
	_character_id = character_id
	_forget_statuses()


func stop() -> void:
	_generation += 1
	if _api != null and _api.has_method("cancel"):
		_api.cancel()
	_stop_playback()


## TTS 启动时的抢占入口；与 stop 一样使在途下载失效。
func interrupt() -> void:
	stop()


func has_state(id: String) -> bool:
	return _states.has(id) and not _states[id].is_empty()


## 未知 id 返回空字典：界面用历史 media 字段自行展示时长，不触发磁盘或网络。
func get_state(id: String) -> Dictionary:
	return _states.get(id, {})


## 点击播放/停止。返回本次操作后的状态；协程未 await 时界面仍会收到 changed。
func play(id: String, force: bool = false) -> Dictionary:
	if id.is_empty():
		return _publish(id, _error_state(id, "INVALID_INPUT"))
	if _tts_busy():
		return _publish(id, _error_state(id, "TTS_PLAYING", _known_duration(id), _known_mime(id)))
	if _session.is_empty():
		return _publish(id, _error_state(id, "NOT_LOGGED_IN"))
	_generation += 1
	var generation := _generation
	if _api != null and _api.has_method("cancel"):
		_api.cancel()
	_stop_playback()
	_publish(id, {
		"id": id, "available": true, "status": "loading", "code": "", "detail": "",
		"duration_ms": _known_duration(id), "mime_type": _known_mime(id), "position": 0.0,
	})
	var loaded: Dictionary = await _load(id, generation, force)
	if generation != _generation:
		return get_state(id)
	if not loaded.ok:
		var code := str(loaded.get("code", "AUDIO_ERROR"))
		var detail := str(loaded.get("detail", ""))
		if code != "CANCELLED":
			_log.warn("audio_error", {"operation": "play", "phase": "failed", "code": code, "detail": detail})
		var state := _error_state(id, code,
			int(loaded.get("duration_ms", _known_duration(id))), str(loaded.get("mime_type", _known_mime(id))))
		state.detail = detail
		return _publish(id, state)
	return _start_playback(id, loaded)


func toggle(id: String) -> Dictionary:
	if _active == id and not _active.is_empty():
		stop()
		return get_state(id)
	return await play(id)


func _load(id: String, generation: int, force: bool) -> Dictionary:
	if not force:
		var cached := _load_cached(id)
		if not cached.is_empty():
			return cached
	if _api == null:
		return {"ok": false, "code": "NETWORK_UNAVAILABLE"}
	# 历史同步还没给出历史版本：服务端会拒绝不带版本的请求，所以先不发。
	if _history_epoch.is_empty():
		return {"ok": false, "code": "HISTORY_NOT_READY"}
	var request_session := _request_session()
	await _wait_idle()
	if generation != _generation:
		return {"ok": false, "code": "CANCELLED"}
	var status: Dictionary = await _api.status(request_session, [{"message_uuid": id, "purpose": CACHE_PURPOSE}])
	if generation != _generation:
		return {"ok": false, "code": "CANCELLED"}
	if not status.ok:
		return status
	var item := _first_item(status, id)
	if item.is_empty() or not bool(item.get("available", false)):
		return {"ok": false, "code": "MEDIA_UNAVAILABLE", "duration_ms": int(item.get("duration_ms", 0)),
			"mime_type": str(item.get("mime_type", ""))}
	await _wait_idle()
	if generation != _generation:
		return {"ok": false, "code": "CANCELLED"}
	var downloaded: Dictionary = await _api.download(request_session, id, CACHE_PURPOSE)
	if generation != _generation:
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
		"ok": true, "bytes": bytes, "mime_type": _entry_mime(cached),
		"duration_ms": int(float(cached.get("frames", 0)) * 1000.0 / maxf(1.0, float(cached.get("sample_rate", 0)))),
		"decoded": decoded,
	}


func _accept_download(id: String, downloaded: Dictionary, item: Dictionary) -> Dictionary:
	var bytes: PackedByteArray = downloaded.data.bytes
	var mime := str(downloaded.data.mime_type)
	if mime.is_empty():
		mime = str(item.get("mime_type", ""))
	var decoded := _decode(bytes, mime)
	if not decoded.ok:
		return decoded
	_store(id, bytes, decoded, mime)
	var duration_ms := int(item.get("duration_ms", 0))
	if duration_ms <= 0:
		duration_ms = decoded.duration_ms
	return {"ok": true, "bytes": bytes, "mime_type": mime, "duration_ms": duration_ms, "decoded": decoded}


func _wait_idle() -> void:
	if _api == null or not _api.has_method("is_busy"):
		return
	var deadline := Time.get_ticks_msec() + 2000
	while _api.is_busy() and Time.get_ticks_msec() < deadline:
		await get_tree().process_frame


func _cached(id: String) -> Dictionary:
	if _cache == null:
		return {}
	var entry: Dictionary = _cache.lookup(id)
	if entry.is_empty() or str(entry.get("purpose", "")) != CACHE_PURPOSE:
		return {}
	return entry


func _store(id: String, bytes: PackedByteArray, decoded: Dictionary, mime: String) -> void:
	if _cache == null:
		return
	if not _cached(id).is_empty():
		return
	var status := {
		"ok": true, "finished": true,
		"sample_rate": decoded.sample_rate, "channels": decoded.channels, "bits": decoded.bits,
		"decoded_frames": decoded.frames, "input_bytes": bytes.size(),
	}
	if _cache.begin(id) != OK:
		return
	if _cache.append(id, bytes) != OK:
		_cache.abort(id)
		return
	var result: Error = _cache.commit(id, status, decoded.waveform, CACHE_PURPOSE,
		{"mime_type": mime, "history_epoch": _history_epoch})
	if result != OK:
		_cache.abort(id)


func _decode(bytes: PackedByteArray, mime: String) -> Dictionary:
	if bytes.is_empty():
		return _decode_failure("EMPTY_AUDIO")
	if _looks_like_mp4(bytes, mime):
		return _decode_m4a(bytes)
	return _decode_wav(bytes)


func _decode_m4a(bytes: PackedByteArray) -> Dictionary:
	var decoder = NativeDecoderFactory.new().create_m4a()
	if decoder == null:
		return _decode_failure("AAC_DECODER_UNAVAILABLE")
	if decoder == null or not decoder.open(bytes):
		var status: Dictionary = decoder.get_status()
		decoder.close()
		return _decode_failure(str(status.get("code", "AAC_DECODE_FAILED")))
	var status: Dictionary = decoder.get_status()
	var frames := int(status.get("frames", 0))
	var rate := int(status.get("sample_rate", 0))
	var channels := int(status.get("channels", 0))
	if not bool(status.get("ok", false)) or frames <= 0 or rate <= 0 or channels <= 0 or frames > MAX_DECODE_FRAMES:
		decoder.close()
		return _decode_failure(str(status.get("code", "AAC_DECODE_FAILED")))
	var pcm: PackedVector2Array = decoder.read_frames(frames)
	decoder.close()
	if pcm.size() != frames:
		return _decode_failure("AAC_DECODE_FAILED")
	return {
		"ok": true, "code": "OK", "frames": frames, "sample_rate": rate, "channels": channels, "bits": 32,
		"duration_ms": int(float(frames) * 1000.0 / maxf(1.0, float(rate))), "pcm": pcm, "waveform": _waveform(pcm),
	}


func _decode_wav(bytes: PackedByteArray) -> Dictionary:
	var decoder = NativeDecoderFactory.new().create_decoder()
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
		var waveform: PackedFloat32Array = decoder.get_waveform(24)
		return {
			"ok": true, "code": "OK", "frames": frames, "sample_rate": rate, "channels": channels,
			"bits": int(status.get("bits", 16)), "duration_ms": int(float(frames) * 1000.0 / maxf(1.0, float(rate))),
			"pcm": pcm, "waveform": waveform if waveform.size() == 24 else _waveform(pcm),
		}
	return _decode_wav_fallback(bytes)


## 原生扩展缺席时的纯 GDScript WAV 解析；只为 WAV 兜底，绝不为 M4A 伪造支持。
func _decode_wav_fallback(bytes: PackedByteArray) -> Dictionary:
	var info := Wav.describe(bytes)
	if not bool(info.get("ok", false)):
		return _decode_failure(str(info.get("code", "INVALID_WAV")))
	var frames := int(info.frames)
	if frames <= 0 or frames > MAX_DECODE_FRAMES:
		return _decode_failure("INVALID_WAV")
	var channels := int(info.channels)
	var bits := int(info.bits)
	var format := int(info.format)
	var width := bits / 8
	var step := channels * width
	var pcm := PackedVector2Array()
	pcm.resize(frames)
	for frame in frames:
		var base := int(info.data_offset) + frame * step
		var left := Wav._sample(bytes, base, bits, format)
		var right := left if channels == 1 else Wav._sample(bytes, base + width, bits, format)
		pcm[frame] = Vector2(left, right)
	return {
		"ok": true, "code": "OK", "frames": frames, "sample_rate": int(info.sample_rate),
		"channels": channels, "bits": bits,
		"duration_ms": int(float(frames) * 1000.0 / maxf(1.0, float(info.sample_rate))),
		"pcm": pcm, "waveform": Wav.waveform(bytes, info, 24),
	}


func _start_playback(id: String, loaded: Dictionary) -> Dictionary:
	var decoded: Dictionary = loaded.decoded
	var pcm: PackedVector2Array = decoded.pcm
	if pcm.is_empty():
		return _publish(id, _error_state(id, "EMPTY_AUDIO", int(loaded.duration_ms), str(loaded.mime_type)))
	_active = id
	_frames = pcm
	_frame_offset = 0
	_sample_rate = int(decoded.sample_rate)
	_duration_ms = int(loaded.get("duration_ms", decoded.duration_ms))
	if _duration_ms <= 0:
		_duration_ms = int(decoded.duration_ms)
	var generator := AudioStreamGenerator.new()
	generator.mix_rate = _sample_rate
	generator.buffer_length = 0.4
	_player.stream = generator
	_player.play()
	_playback = _player.get_stream_playback()
	if _playback == null:
		_log.warn("audio_error", {"operation": "play", "phase": "playback", "code": "PLAYBACK_FAILED", "detail": "AudioStreamGeneratorPlayback unavailable"})
		_stop_playback()
		return _publish(id, _error_state(id, "PLAYBACK_FAILED", _duration_ms, str(loaded.mime_type)))
	if _cache != null:
		var pin_err: Error = _cache.set_pinned(id, true)
		if pin_err != OK:
			_log.warn("storage_cache_write_failed", {"operation": "pin", "code": "CACHE_PIN_FAILED", "detail": error_string(pin_err)})
	_started_ms = Time.get_ticks_msec()
	_end_ms = _started_ms + int(decoded.duration_ms) + 150
	set_process(true)
	return _publish(id, {
		"id": id, "available": true, "status": "playing", "code": "", "detail": "",
		"duration_ms": _duration_ms, "mime_type": str(loaded.mime_type), "position": 0.0,
	})


func _process(_delta: float) -> void:
	if _active.is_empty() or _playback == null:
		set_process(false)
		return
	var available := _playback.get_frames_available()
	var remaining := _frames.size() - _frame_offset
	if remaining > 0 and available > 0:
		var count := mini(available, mini(remaining, 16384))
		var chunk := _frames.slice(_frame_offset, _frame_offset + count)
		if _playback.push_buffer(chunk):
			_frame_offset += count
	var now := Time.get_ticks_msec()
	if _frame_offset >= _frames.size() and now >= _end_ms:
		_complete()
		return
	if now - int(_states.get(_active, {}).get("emitted_ms", 0)) >= STATE_EMIT_MS:
		_emit_active_position()


func _emit_active_position() -> void:
	var state: Dictionary = _states.get(_active, {})
	if state.is_empty():
		return
	state.position = minf(float(_duration_ms) / 1000.0,
		float(Time.get_ticks_msec() - _started_ms) / 1000.0)
	state.emitted_ms = Time.get_ticks_msec()
	_states[_active] = state
	changed.emit(_active, state.duplicate(true))


func _complete() -> void:
	var id := _active
	var duration := _duration_ms
	var mime := str(_states.get(id, {}).get("mime_type", ""))
	_stop_playback()
	_publish(id, {
		"id": id, "available": true, "status": "idle", "code": "", "detail": "",
		"duration_ms": duration, "mime_type": mime, "position": duration / 1000.0,
	})


func _stop_playback() -> void:
	if not _active.is_empty():
		_player.stop()
		if _cache != null:
			# 停止播放时取消缓存锁定仅影响后续淘汰顺序，不影响当前播放状态。
			var _unpin_err: Error = _cache.set_pinned(_active, false)
		var state: Dictionary = _states.get(_active, {})
		if not state.is_empty():
			state.status = "idle"
			state.position = 0.0
			state.code = ""
			state.detail = ""
			_states[_active] = state
			changed.emit(_active, state.duplicate(true))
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
	if bool(state.get("playing", false)) and not _active.is_empty():
		interrupt()


func _tts_busy() -> bool:
	if _tts == null:
		return false
	if _tts.has_method("is_tts_playing"):
		return bool(_tts.is_tts_playing())
	if _tts.has_method("get_state"):
		return bool(_tts.get_state().get("playing", false))
	return false


## 账号 session 加上历史同步给出的版本与角色：服务端 /media/status 与
## /media/messages/{uuid}/{purpose} 都要求 character_id 和 history_epoch（history_routes.py）。
func _request_session() -> Dictionary:
	var session := _session.duplicate(true)
	session.history_epoch = _history_epoch
	if not _character_id.is_empty():
		session.character_id = _character_id
	return session


## 正在加载的条目按旧版本发出了请求：作废这些请求，并把它们标成"聊天记录已更新"，
## 让界面恢复可点击。正在播放的语音来自已下载的数据，不受影响，保留它的状态。
## 其余条目（例如"聊天记录还在同步"之类的旧错误）发一次空闲状态，气泡据此清掉旧提示。
func _forget_statuses() -> void:
	var stale: Dictionary = {}
	var cleared: Array = []
	for id in _states:
		if str(_states[id].get("status", "")) == "loading":
			stale[id] = _states[id]
		elif id != _active:
			cleared.append(id)
	if not stale.is_empty():
		_generation += 1
		if _api != null and _api.has_method("cancel"):
			_api.cancel()
	var active: Dictionary = _states.get(_active, {})
	_states.clear()
	if not active.is_empty():
		_states[_active] = active
	for id in stale:
		_publish(id, _error_state(id, "HISTORY_EPOCH_MISMATCH",
			int(stale[id].get("duration_ms", 0)), str(stale[id].get("mime_type", ""))))
	# 不写回 _states：get_state 仍返回空，下次点击按新版本重新查询。
	# 不带 available 和时长，气泡沿用历史记录里的媒体信息。
	for id in cleared:
		changed.emit(id, {"id": id, "status": "idle", "code": "", "detail": "", "position": 0.0})


func _first_item(response: Dictionary, id: String) -> Dictionary:
	for raw in response.get("data", {}).get("items", []):
		if raw is Dictionary and str(raw.get("message_uuid", "")) == id \
				and str(raw.get("purpose", "")) == CACHE_PURPOSE:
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
		"id": id, "available": false, "status": "error", "code": code, "detail": "",
		"duration_ms": duration_ms, "mime_type": mime, "position": 0.0,
	}


func _publish(id: String, state: Dictionary) -> Dictionary:
	state.emitted_ms = Time.get_ticks_msec()
	_states[id] = state
	changed.emit(id, state.duplicate(true))
	return get_state(id)


func _looks_like_mp4(bytes: PackedByteArray, mime: String) -> bool:
	if mime.to_lower().begins_with("audio/mp4") or mime.to_lower().begins_with("audio/aac") \
			or mime.to_lower().contains("m4a"):
		return true
	return bytes.size() >= 12 and bytes.slice(4, 8).get_string_from_ascii() == "ftyp"


func _waveform(pcm: PackedVector2Array) -> PackedFloat32Array:
	var output := PackedFloat32Array()
	output.resize(24)
	if pcm.is_empty():
		return output
	for bucket in 24:
		var start := int(float(bucket) * pcm.size() / 24.0)
		var end := mini(pcm.size(), maxi(start + 1, int(float(bucket + 1) * pcm.size() / 24.0)))
		var peak := 0.0
		for index in range(start, end):
			var value: Vector2 = pcm[index]
			peak = maxf(peak, sqrt((value.x * value.x + value.y * value.y) * 0.5))
		output[bucket] = clampf(peak, 0.0, 1.0)
	return output


static func _decode_failure(code: String) -> Dictionary:
	return {"ok": false, "code": code}
