extends RefCounted
## Python 语音导入器：把 Python 客户端留在 `temp/tts_output/<uuid>.wav` 的文件
## 转成当前账号的播放缓存（`<sha256(uuid)>.audio` + `<sha256(uuid)>.json`）。
## 这里只做文件系统操作，不持有队列、不碰网络与界面；
## 线程安全的前提是「同一条目只由一个写者负责」，用 `.part` 的存在性判断避让。
## 一致性约定：
##   - 只写缓存目录，绝不改动消息库；
##   - 成对原子：`.part` → `.audio`，`.json.tmp` → `.json`，缺一半就清理；
##   - 已存在的条目一律不覆盖，导入天然幂等；
##   - 源文件只读，不移动、不删除。

const AtomicFileWriter = preload("res://src/storage/atomic_file_writer.gd")
const Wav = preload("res://src/storage/wav_metadata.gd")
const Locator = preload("res://src/storage/python_client_locator.gd")
const MediaImportStatus = preload("res://src/storage/media_import_status.gd")

const AUDIO_EXTENSION := ".audio"
const MANIFEST_EXTENSION := ".json"
const PART_SUFFIX := ".part"
const VERSION := 1
const MARKER_DIRECTORY := "migration"
const MARKER_LIMIT := 64 * 1024


static func import_file(cache_directory: String, id: String, source: String) -> Dictionary:
	if cache_directory.is_empty() or not Locator.is_uuid(id):
		return _result(MediaImportStatus.Status.FAILED, MediaImportStatus.CODE_INVALID_INPUT)
	var stem: String = cache_directory.path_join(id.sha256_text())
	if has_entry(cache_directory, id):
		return _result(MediaImportStatus.Status.SKIPPED, MediaImportStatus.CODE_ALREADY_CACHED)
	if FileAccess.file_exists(stem + PART_SUFFIX):
		# 在线播放正在写同一条目：让出，避免两个写者抢同一个临时文件。
		return _result(MediaImportStatus.Status.SKIPPED, MediaImportStatus.CODE_STREAM_ACTIVE)
	var bytes := _read(source)
	if bytes.is_empty():
		return _result(MediaImportStatus.Status.FAILED, MediaImportStatus.CODE_SOURCE_UNREADABLE)
	var decoded := _decode(bytes)
	if not bool(decoded.get("ok", false)):
		return _result(
			MediaImportStatus.Status.FAILED, str(decoded.get("code", "INVALID_WAV"))
		)
	var metadata: Dictionary = decoded.get("metadata", {})
	var waveform: PackedFloat32Array = decoded.get("waveform", PackedFloat32Array())
	if not _write(stem, bytes, metadata, waveform, _saved_at(source)):
		return _result(
			MediaImportStatus.Status.FAILED, MediaImportStatus.CODE_CACHE_WRITE_FAILED
		)
	return _result(MediaImportStatus.Status.IMPORTED, MediaImportStatus.CODE_OK)


static func has_entry(cache_directory: String, id: String) -> bool:
	if cache_directory.is_empty() or not Locator.is_uuid(id):
		return false
	var stem := cache_directory.path_join(id.sha256_text())
	return (
		FileAccess.file_exists(stem + AUDIO_EXTENSION)
		and FileAccess.file_exists(stem + MANIFEST_EXTENSION)
	)


static func marker_path(cache_directory: String) -> String:
	return cache_directory.get_base_dir().path_join(MARKER_DIRECTORY).path_join(
		cache_directory.get_file() + ".json"
	)


static func read_marker(cache_directory: String) -> Dictionary:
	var path := marker_path(cache_directory)
	var file := FileAccess.open(path, FileAccess.READ)
	if file == null:
		return {}
	var length := file.get_length()
	if length <= 0 or length > MARKER_LIMIT:
		file.close()
		return {}
	var text := file.get_as_text()
	file.close()
	var parsed: Variant = JSON.parse_string(text)
	return parsed if parsed is Dictionary else {}


static func write_marker(cache_directory: String, source_hash: String = "") -> void:
	var path := marker_path(cache_directory)
	if DirAccess.make_dir_recursive_absolute(path.get_base_dir()) != OK:
		return
	var temporary := path + ".tmp"
	var file := FileAccess.open(temporary, FileAccess.WRITE)
	if file == null:
		return
	file.store_string(JSON.stringify({
		"version": VERSION,
		"completed_at_unix": int(Time.get_unix_time_from_system()),
		"source_hash": source_hash,
	}))
	file.flush()
	var error := file.get_error()
	file.close()
	if error != OK or DirAccess.rename_absolute(temporary, path) != OK:
		DirAccess.remove_absolute(temporary)


## 当前账号缓存里已完成的音频条目数；与标记文件一起判断「是否已完成全量迁移」。
static func cached_count(cache_directory: String) -> int:
	var count := 0
	for name in DirAccess.get_files_at(cache_directory):
		if not name.ends_with(AUDIO_EXTENSION):
			continue
		var stem := name.trim_suffix(AUDIO_EXTENSION)
		if FileAccess.file_exists(cache_directory.path_join(stem + MANIFEST_EXTENSION)):
			count += 1
	return count


## 优先用原生解码器：它给出的帧数、格式和波形与在线播放口径完全一致。
## 原生扩展缺席时退回纯解析，保证功能仍可用。
static func _decode(bytes: PackedByteArray) -> Dictionary:
	var header := Wav.describe_wav(bytes)
	if not bool(header.get("ok", false)):
		return {"ok": false, "code": str(header.get("code", "INVALID_WAV"))}
	if ClassDB.class_exists("PcmStreamDecoder"):
		return _decode_with_native(bytes, header)
	var waveform := Wav.compute_waveform(bytes, header, Wav.BUCKETS)
	if waveform.size() != Wav.BUCKETS:
		return {"ok": false, "code": "INVALID_WAV"}
	return {"ok": true, "code": "OK", "metadata": header, "waveform": waveform}


## 原生解码器是运行时可选依赖：ClassDB 只按名字取，缺失时由调用方回退纯解析。
static func _decode_with_native(bytes: PackedByteArray, header: Dictionary) -> Dictionary:
	var decoder: Object = ClassDB.instantiate("PcmStreamDecoder")
	if decoder == null:
		return {"ok": false, "code": "UNPLAYABLE_AUDIO"}
	var appended: Dictionary = decoder.append(bytes)
	if not bool(appended.get("ok", false)):
		return {"ok": false, "code": "UNPLAYABLE_AUDIO"}
	var status: Dictionary = decoder.finish()
	if not _playable(status, bytes.size()):
		return {"ok": false, "code": "UNPLAYABLE_AUDIO"}
	var waveform: PackedFloat32Array = decoder.get_waveform(Wav.BUCKETS)
	if waveform.size() != Wav.BUCKETS:
		return {"ok": false, "code": "UNPLAYABLE_AUDIO"}
	return {"ok": true, "code": "OK", "metadata": {
		"sample_rate": int(status.get("sample_rate", 0)),
		"channels": int(status.get("channels", 0)),
		"bits": int(status.get("bits", 0)),
		"frames": int(status.get("decoded_frames", 0)),
		"bytes": int(status.get("input_bytes", 0)),
		"data_offset": int(header.get("data_offset", 0)),
		"data_size": int(header.get("data_size", 0)),
		"format": int(header.get("format", Wav.WAVE_FORMAT_PCM)),
	}, "waveform": waveform}


static func _playable(status: Dictionary, size: int) -> bool:
	if not bool(status.get("ok", false)) or not bool(status.get("finished", false)):
		return false
	if int(status.get("input_bytes", 0)) != size:
		return false
	var frames := int(status.get("decoded_frames", 0))
	if frames <= 0:
		return false
	var rate := int(status.get("sample_rate", 0))
	return (
		rate >= Wav.MIN_RATE and rate <= Wav.MAX_RATE
		and frames <= rate * Wav.MAX_SECONDS
	)


## 先写 `.part` 再改名，最后写 manifest；任何一步失败都回收半成品，
## 这样 `AudioCache.lookup()` 要么看到完整一对，要么什么都看不到。
static func _write(
	stem: String,
	bytes: PackedByteArray,
	metadata: Dictionary,
	waveform: PackedFloat32Array,
	saved_at: int
) -> bool:
	var audio_path := stem + AUDIO_EXTENSION
	var manifest_path := stem + MANIFEST_EXTENSION
	if AtomicFileWriter.write_bytes(audio_path, bytes, PART_SUFFIX) != OK:
		return false
	var manifest := {
		"version": VERSION,
		"sample_rate": int(metadata.get("sample_rate", 0)),
		"channels": int(metadata.get("channels", 0)),
		"bits": int(metadata.get("bits", 0)),
		"frames": int(metadata.get("frames", 0)),
		"bytes": bytes.size(),
		"waveform": Array(waveform),
		"saved_at_unix": saved_at,
	}
	if AtomicFileWriter.write_text(manifest_path, JSON.stringify(manifest)) != OK:
		_remove([audio_path])
		return false
	return true


static func _read(path: String) -> PackedByteArray:
	var file := FileAccess.open(path, FileAccess.READ)
	if file == null:
		return PackedByteArray()
	var length := file.get_length()
	if length < Wav.HEADER_BYTES or length > Wav.MAX_BYTES:
		file.close()
		return PackedByteArray()
	var bytes := file.get_buffer(length)
	file.close()
	return bytes


## 保留源文件的修改时间：清理「N 天之前」按真实录制时间生效。
static func _saved_at(source: String) -> int:
	var modified := FileAccess.get_modified_time(source)
	return modified if modified > 0 else int(Time.get_unix_time_from_system())


static func _remove(paths: Array[String]) -> void:
	for path in paths:
		if FileAccess.file_exists(path):
			DirAccess.remove_absolute(path)


static func _result(status: int, code: String) -> Dictionary:
	return {"status": MediaImportStatus.to_text(status), "code": code}
