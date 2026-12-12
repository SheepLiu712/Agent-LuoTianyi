extends "res://tests/support/test_harness.gd"

const Wav = preload("res://src/storage/wav_metadata.gd")


func _run_all() -> void:
	var short_bytes: PackedByteArray = PackedByteArray()
	short_bytes.resize(43)
	_eq(Wav.describe_wav(short_bytes).get("code", ""), "TRUNCATED_AUDIO", "43 bytes is truncated")
	short_bytes.resize(44)
	_eq(Wav.describe_wav(short_bytes).get("code", ""), "INVALID_WAV", "44 bytes without RIFF is invalid")
	var bytes: PackedByteArray = _pcm_wav()
	var metadata: Dictionary = Wav.describe_wav(bytes)
	_eq(metadata.get("ok", false), true, "valid PCM WAV accepted")
	_eq(metadata.get("frames", 0), 8000, "data length yields 8000 frames")
	_eq(metadata.get("data_offset", 0), 44, "standard header data offset")
	_eq(metadata.get("data_size", 0), 16000, "data chunk size")
	_eq(metadata.get("sample_rate", 0), 16000, "sample rate")
	_eq(metadata.get("channels", 0), 1, "mono channel")
	_eq(metadata.get("bits", 0), 16, "16-bit samples")
	for count: int in [0, 129]:
		_check(Wav.compute_waveform(bytes, metadata, count).is_empty(), "invalid bucket count %d" % count)
	_check(Wav.compute_waveform(bytes, {}, 24).is_empty(), "missing metadata has no waveform")
	for count: int in [1, 24, 128]:
		var waveform: PackedFloat32Array = Wav.compute_waveform(bytes, metadata, count)
		_eq(waveform.size(), count, "valid waveform bucket count")
		for amplitude: float in waveform:
			_check(is_equal_approx(amplitude, 0.5), "constant half-scale PCM has half-scale RMS")
	bytes.resize(bytes.size() - 1)
	_eq(Wav.describe_wav(bytes).get("code", ""), "TRUNCATED_AUDIO", "declared data cannot exceed file")


func _pcm_wav() -> PackedByteArray:
	var bytes: PackedByteArray = PackedByteArray()
	bytes.resize(16044)
	for index: int in range(4):
		bytes[index] = "RIFF".unicode_at(index)
		bytes[8 + index] = "WAVE".unicode_at(index)
		bytes[12 + index] = "fmt ".unicode_at(index)
		bytes[36 + index] = "data".unicode_at(index)
	bytes.encode_u32(4, 16036)
	bytes.encode_u32(16, 16)
	bytes.encode_u16(20, 1)
	bytes.encode_u16(22, 1)
	bytes.encode_u32(24, 16000)
	bytes.encode_u32(28, 32000)
	bytes.encode_u16(32, 2)
	bytes.encode_u16(34, 16)
	bytes.encode_u32(40, 16000)
	for offset: int in range(44, bytes.size(), 2):
		bytes.encode_s16(offset, 16384)
	return bytes
