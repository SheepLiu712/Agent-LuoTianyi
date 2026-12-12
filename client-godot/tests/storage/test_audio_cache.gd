extends "res://tests/support/test_harness.gd"

const AudioCache = preload("res://src/storage/audio_cache.gd")
const Policy = preload("res://src/storage/cache_policy.gd")
const ClientLog = preload("res://src/logging/client_log.gd")


class ObservedCache:
	extends AudioCache
	var observations: Array[bool] = []

	func _write_manifest(identity: String, metadata: Dictionary) -> Error:
		var stem: String = get_directory().path_join(identity.sha256_text())
		observations.append(FileAccess.file_exists(stem + ".audio"))
		observations.append(not FileAccess.file_exists(stem + ".part"))
		observations.append(not FileAccess.file_exists(stem + ".json"))
		var result: Error = super._write_manifest(identity, metadata)
		observations.append(FileAccess.file_exists(stem + ".json.tmp"))
		observations.append(not FileAccess.file_exists(stem + ".json"))
		return result


func _run_all() -> void:
	var root: String = _temp_dir("storage-audio")
	var logger: ClientLog = ClientLog.new(root.path_join("logs"))
	var clock := [1700000000]
	var cache: ObservedCache = ObservedCache.new(root.path_join("audio"), logger, func(): return clock[0])
	_eq(cache.set_scope("a".repeat(64)), OK, "select isolated audio scope")
	_store(cache, "user", "user_audio")
	for observed: bool in cache.observations:
		_check(observed, "commit order is part -> audio -> temporary manifest -> final manifest")
	_eq(cache.observations.size(), 5, "manifest hook observed commit stages")
	var stem: String = cache.get_directory().path_join("user".sha256_text())
	_check(FileAccess.file_exists(stem + ".audio"), "audio published")
	_check(FileAccess.file_exists(stem + ".json"), "manifest published")
	_check(not FileAccess.file_exists(stem + ".part"), "part removed after commit")
	_check(not FileAccess.file_exists(stem + ".json.tmp"), "temporary manifest removed")
	_eq(cache.lookup("user").get("bytes", -1), 48, "read validates committed length")
	_check(cache.lookup("user").get("waveform", PackedFloat32Array()).size() == 24, "waveform restored")
	_check_length(cache)
	clock[0] += 90 * 86400
	var mode := Policy.create_months_mode(1)
	var old := Policy.create_cleanup_plan(Policy.scan_audio(cache.get_directory()), mode, clock[0])
	_eq(old.count, 1, "unused recording is eligible after a month")
	_eq(cache.set_pinned("user", true), OK, "pin user audio")
	_eq(cache.remove("user"), ERR_UNAUTHORIZED, "pin prevents removal")
	_store(cache, "tts", "assistant_tts")
	_eq(cache.remove("tts"), ERR_UNAUTHORIZED, "assistant TTS prevents removal")
	_eq(cache.clear_user_audio(), OK, "clear user audio")
	_check(not cache.lookup("user").is_empty(), "clear preserves pinned user audio")
	_check(not cache.lookup("tts").is_empty(), "clear preserves assistant TTS")
	_eq(cache.set_pinned("user", false), OK, "unpin user audio")
	var fresh := Policy.create_cleanup_plan(Policy.scan_audio(cache.get_directory()), mode, clock[0])
	_eq(fresh.count, 0, "recent playback prevents age-based cleanup")
	_eq(cache.remove("user"), OK, "unprotected user audio removable")
	_eq(cache.lookup("user"), {}, "removed audio is not readable")
	cache.abort_all()
	cache = null
	logger.finish()
	logger = null
	_remove_tree(root)
	_check(not DirAccess.dir_exists_absolute(root), "temporary audio and logs removed")


func _store(cache: AudioCache, identity: String, purpose: String) -> void:
	_eq(cache.begin(identity), OK, "begin " + identity)
	var stem: String = cache.get_directory().path_join(identity.sha256_text())
	_check(FileAccess.file_exists(stem + ".part"), "begin creates part")
	_check(not FileAccess.file_exists(stem + ".audio"), "begin does not publish audio")
	_check(not FileAccess.file_exists(stem + ".json"), "begin does not publish manifest")
	var bytes: PackedByteArray = PackedByteArray()
	bytes.resize(48)
	_eq(cache.append(identity, bytes), OK, "append " + identity)
	_eq(cache.lookup(identity), {}, "in-progress audio is invisible")
	_eq(cache.commit(identity, _status(48), _waveform(), purpose), OK, "commit " + identity)
	_eq(cache.lookup(identity).get("purpose", ""), purpose, "purpose persisted")


func _check_length(cache: AudioCache) -> void:
	_eq(cache.begin("bad-length"), OK, "begin length mismatch")
	var bytes: PackedByteArray = PackedByteArray()
	bytes.resize(48)
	_eq(cache.append("bad-length", bytes), OK, "append mismatch fixture")
	_eq(cache.commit("bad-length", _status(47), _waveform(), "user_audio"), ERR_INVALID_DATA,
		"completion byte count mismatch rejected")
	var stem: String = cache.get_directory().path_join("bad-length".sha256_text())
	for extension: String in [".part", ".audio", ".json", ".json.tmp"]:
		_check(not FileAccess.file_exists(stem + extension), "mismatched completion cleans " + extension)
	_store(cache, "truncated", "user_audio")
	var path: String = str(cache.lookup("truncated").get("path", ""))
	var file: FileAccess = FileAccess.open(path, FileAccess.WRITE)
	_check(file != null, "open truncation fixture")
	if file != null:
		file.store_8(0)
		file.close()
	_eq(cache.lookup("truncated"), {}, "lookup rejects audio/manifest length mismatch")
	_eq(cache.remove("truncated"), OK, "remove corrupt user pair")


func _status(size: int) -> Dictionary:
	return {
		"ok": true, "finished": true, "input_bytes": size, "sample_rate": 8000,
		"channels": 1, "bits": 16, "decoded_frames": 2,
	}


func _waveform() -> PackedFloat32Array:
	var waveform: PackedFloat32Array = PackedFloat32Array()
	waveform.resize(24)
	waveform.fill(0.25)
	return waveform
