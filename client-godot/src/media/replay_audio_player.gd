extends Node
## ReplyAudio-owned cached audio player. Pumps a decoder into an audio generator
## and reports playback position, mouth amplitude, and completion.

signal replay_state_changed
signal playback_finished(id: String, code: String)
signal mouth_changed(value: float)

enum Status { IDLE, PLAYING, PAUSED }

const DecoderFactory = preload("res://src/media/decoder_factory.gd")
const ReadStream = preload("res://src/storage/read_stream.gd")
const AudioLimits = preload("res://src/media/audio_playback_limits.gd")

var id: String:
	get:
		return _id
var status: Status:
	get:
		return _status
var position: float:
	get:
		return _position

var _id := ""
var _status: Status = Status.IDLE
var _position := 0.0
var _file: ReadStream
var _decoder: DecoderFactory.StreamDecoder
var _player := AudioStreamPlayer.new()
var _playback: AudioStreamGeneratorPlayback
var _capacity := 0
var _pushed := 0
var _drain_at := 0
var _notify_at := 0
var _duration := 0.0


func _init() -> void:
	process_mode = Node.PROCESS_MODE_ALWAYS
	add_child(_player)


func _exit_tree() -> void:
	stop()


func _process(_delta: float) -> void:
	if _status != Status.PLAYING or _decoder == null:
		return
	var decoded: Dictionary = _decoder.get_status()
	decoded = _read_more(decoded)
	if _status != Status.PLAYING:
		return
	if _playback == null:
		if int(decoded.get("sample_rate", 0)) == 0 or int(decoded.get("queued_frames", 0)) == 0:
			return
		var generator := AudioStreamGenerator.new()
		generator.mix_rate = int(decoded.get("sample_rate", 0))
		generator.buffer_length = AudioLimits.GENERATOR_BUFFER_SECONDS
		_player.stream = generator
		_player.play()
		_playback = _player.get_stream_playback()
		if _playback == null:
			_end("REPLAY_FAILED")
			return
		_capacity = _playback.get_frames_available()
	if not _pump_playback(decoded):
		return
	if Time.get_ticks_msec() >= _notify_at:
		_notify_at = Time.get_ticks_msec() + 50
		replay_state_changed.emit()


func start(
	reply_id: String, metadata: Dictionary, stream: ReadStream, factory: DecoderFactory
) -> Error:
	stop()
	_file = stream
	if _file == null:
		return ERR_CANT_OPEN
	_decoder = factory.create_decoder()
	if _decoder == null:
		stop()
		return ERR_UNAVAILABLE
	_id = reply_id
	_duration = float(metadata.get("duration", 0.0))
	_status = Status.PLAYING
	replay_state_changed.emit()
	return OK


func get_status() -> Status:
	return _status


func set_volume(value: float) -> void:
	_player.volume_linear = value


func set_playback_speed(speed: float) -> void:
	if speed in AudioLimits.PLAYBACK_SPEEDS:
		_player.pitch_scale = speed


func pause() -> void:
	if _status == Status.PLAYING:
		_player.stream_paused = true
		_status = Status.PAUSED
		mouth_changed.emit(AudioLimits.MOUTH_CLOSED)
		replay_state_changed.emit()


func resume() -> void:
	if _status == Status.PAUSED:
		_player.stream_paused = false
		_status = Status.PLAYING
		_drain_at = 0
		replay_state_changed.emit()


func stop() -> void:
	var previous := _id
	_player.stop()
	_player.stream_paused = false
	_playback = null
	if _file != null:
		_file.close()
	_file = null
	_decoder = null
	_status = Status.IDLE
	_position = 0.0
	_pushed = 0
	_drain_at = 0
	_id = ""
	if not previous.is_empty():
		mouth_changed.emit(AudioLimits.MOUTH_CLOSED)
		replay_state_changed.emit()


func _read_more(decoded: Dictionary) -> Dictionary:
	if (
		_file != null
		and (
			int(decoded.get("queued_frames", 0))
			< maxi(AudioLimits.APPEND_CHUNK_BYTES, int(decoded.get("sample_rate", 0)) / 2)
		)
	):
		decoded = _decoder.append(_file.get_buffer(AudioLimits.READ_CHUNK_BYTES))
		if _file.get_position() >= _file.get_length():
			_file.close()
			_file = null
			decoded = _decoder.finish()
		if not bool(decoded.get("ok", false)):
			_end("REPLAY_FAILED")
	return decoded


func _pump_playback(decoded: Dictionary) -> bool:
	var available := _playback.get_frames_available()
	var buffered := _capacity - available
	var sample_rate := int(decoded.get("sample_rate", 0))
	var latency := AudioServer.get_output_latency()
	var heard := maxi(0, _pushed - buffered - int(latency * sample_rate * _player.pitch_scale))
	_position = minf(_duration, float(heard) / maxf(1.0, float(sample_rate)))
	mouth_changed.emit(clampf(_decoder.get_amplitude(heard) * AudioLimits.MOUTH_GAIN, 0.0, 1.0))
	var count := mini(
		available, mini(int(decoded.get("queued_frames", 0)), AudioLimits.PUSH_CHUNK_FRAMES)
	)
	if count > 0:
		var frames: PackedVector2Array = _decoder.read_frames(count)
		if not _playback.push_buffer(frames):
			_end("REPLAY_FAILED")
			return false
		_pushed += frames.size()
		_drain_at = 0
	elif bool(decoded.get("finished", false)) and buffered == 0:
		if _drain_at == 0:
			_drain_at = (
				Time.get_ticks_msec()
				+ ceili((latency + AudioServer.get_time_to_next_mix()) * 1000.0)
				+ AudioLimits.DRAIN_MARGIN_MS
			)
		elif Time.get_ticks_msec() >= _drain_at:
			_end("")
			return false
	return true


func _end(code: String) -> void:
	var previous := _id
	stop()
	playback_finished.emit(previous, code)
