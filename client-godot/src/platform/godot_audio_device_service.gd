extends "res://src/platform/audio_device_service.gd"
## 通过 Godot 音频单例选择输出设备并生成短试听音。

const HEADLESS_DISPLAY_SERVER := "headless"
const TEST_TONE_SAMPLE_RATE_HZ := 22050
const TEST_TONE_DURATION_SECONDS := 0.28
const TONE_A_HZ := 523.25
const TONE_B_HZ := 659.25
const TONE_A_GAIN := 0.55
const TONE_B_GAIN := 0.35
const TONE_AMPLITUDE := 16000.0
const DECAY_RATE := 5.0
const PITCH_RANGE := Vector2(0.8, 1.5)
const BYTES_PER_SAMPLE := 2


func list_output_devices() -> Array[String]:
	var devices: Array[String] = [DEFAULT_OUTPUT_DEVICE]
	for device in AudioServer.get_output_device_list():
		if not devices.has(device):
			devices.append(device)
	return devices


func get_output_device() -> String:
	return AudioServer.output_device


func set_output_device(device_name: String) -> bool:
	if not list_output_devices().has(device_name):
		return false
	AudioServer.output_device = device_name
	return AudioServer.output_device == device_name


func play_test_tone(parent: Node, volume_linear: float, pitch_scale: float = 1.0) -> bool:
	if DisplayServer.get_name() == HEADLESS_DISPLAY_SERVER or not is_instance_valid(parent):
		return false
	if not parent.is_inside_tree():
		return false
	var player := AudioStreamPlayer.new()
	player.stream = _test_stream()
	player.volume_linear = clampf(volume_linear, 0.0, 1.0)
	player.pitch_scale = clampf(pitch_scale, PITCH_RANGE.x, PITCH_RANGE.y)
	parent.add_child(player)
	player.finished.connect(player.queue_free)
	player.play()
	return true


func _test_stream() -> AudioStreamWAV:
	var bytes := PackedByteArray()
	var samples := int(TEST_TONE_SAMPLE_RATE_HZ * TEST_TONE_DURATION_SECONDS)
	bytes.resize(samples * BYTES_PER_SAMPLE)
	for index in samples:
		var time := float(index) / TEST_TONE_SAMPLE_RATE_HZ
		var envelope := sin(PI * time / TEST_TONE_DURATION_SECONDS) * exp(-DECAY_RATE * time)
		var wave := sin(TAU * TONE_A_HZ * time) * TONE_A_GAIN + sin(TAU * TONE_B_HZ * time) * TONE_B_GAIN
		bytes.encode_s16(index * BYTES_PER_SAMPLE, int(wave * envelope * TONE_AMPLITUDE))
	var stream := AudioStreamWAV.new()
	stream.format = AudioStreamWAV.FORMAT_16_BITS
	stream.mix_rate = TEST_TONE_SAMPLE_RATE_HZ
	stream.data = bytes
	return stream
