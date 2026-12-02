extends "res://src/platform/audio_device_service.gd"
const SAMPLE_RATE := 22050
const DURATION := 0.28

func list_output_devices() -> Array[String]:
	var devices: Array[String] = ["Default"]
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

func play_test_tone(host: Node, volume_linear: float, speed: float = 1.0) -> void:
	if DisplayServer.get_name() == "headless" or not is_instance_valid(host):
		return
	if not host.is_inside_tree():
		return
	var player := AudioStreamPlayer.new()
	player.stream = _test_stream()
	player.volume_linear = clampf(volume_linear, 0.0, 1.0)
	player.pitch_scale = clampf(speed, 0.8, 1.5)
	host.add_child(player)
	player.finished.connect(player.queue_free)
	player.play()

func _test_stream() -> AudioStreamWAV:
	var bytes := PackedByteArray()
	var samples := int(SAMPLE_RATE * DURATION)
	bytes.resize(samples * 2)
	for index in samples:
		var time := float(index) / SAMPLE_RATE
		var envelope := sin(PI * time / DURATION) * exp(-5.0 * time)
		var wave := sin(TAU * 523.25 * time) * 0.55 + sin(TAU * 659.25 * time) * 0.35
		bytes.encode_s16(index * 2, int(wave * envelope * 16000.0))
	var stream := AudioStreamWAV.new()
	stream.format = AudioStreamWAV.FORMAT_16_BITS
	stream.mix_rate = SAMPLE_RATE
	stream.data = bytes
	return stream
