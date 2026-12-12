extends "res://tests/support/test_harness.gd"

const Player = preload("res://src/media/user_audio_player.gd")
const Cache = preload("res://src/storage/audio_cache.gd")
const ClientLog = preload("res://src/logging/client_log.gd")
const MediaApi = preload("res://src/network/media_api.gd")
const ID := "7bd03cf4-6cd4-47a7-9e37-3898429afae3"


class Media:
	extends MediaApi
	signal released
	var available := true
	var delayed := false
	var bytes := PackedByteArray()

	func fetch_status_async(_session: Dictionary, items: Array) -> Dictionary:
		var item: Dictionary = items[0].duplicate()
		item["available"] = available
		return {"ok": true, "data": {"items": [item]}}

	func download_async(_session: Dictionary, _id: String, _purpose: String = DEFAULT_PURPOSE) -> Dictionary:
		if delayed:
			await released
		return {"ok": true, "data": {"bytes": bytes, "mime_type": "audio/wav"}}


func _run_all() -> void:
	var path := _temp_dir("user-audio")
	var logger := ClientLog.new(path.path_join("logs"))
	var cache := Cache.new(path.path_join("audio"), logger)
	_eq(cache.set_scope("a".repeat(64)), OK, "open isolated audio cache")
	var api := Media.new(logger)
	var player := Player.new(cache, logger, null, api)
	root.add_child(player)
	player.start({"server": "https://example.test", "user_id": "test"})
	player.set_history_epoch("first", "character")
	api.bytes = _wav(16000)
	var first := await player.play_async(ID)
	_eq(first.status, "playing", "playing original recording")
	_eq(first.duration_ms, 1000, "original duration")
	player.set_history_epoch("second", "character")
	_ne(player.get_state(ID).get("status"), "playing", "replacing history stops playback")
	api.available = false
	_eq((await player.play_async(ID)).code, "MEDIA_UNAVAILABLE", "old recording cannot replace missing audio")
	api.available = true
	api.bytes = _wav(8000)
	_eq((await player.play_async(ID)).duration_ms, 500, "same UUID plays replacement recording")
	player.stop()
	api.available = false
	var replay := await player.play_async(ID)
	_eq(replay.status, "playing", "cached recording plays without network")
	_eq(replay.duration_ms, 500, "offline replay uses new recording")
	player.set_history_epoch("second", "other")
	_eq((await player.play_async(ID)).code, "MEDIA_UNAVAILABLE", "another character cannot play cached audio")
	api.available = true
	api.delayed = true
	player.play_async(ID)
	_eq(player.get_state(ID).status, "loading", "old download is pending")
	player.set_history_epoch("third", "other")
	api.released.emit()
	await process_frame
	_ne(player.get_state(ID).get("status"), "playing", "late download cannot restart playback")
	api.available = false
	_eq((await player.play_async(ID)).code, "MEDIA_UNAVAILABLE", "late download cannot populate new history")
	player.free()
	logger.finish()
	# 让音频线程释放已停止的播放流。
	await create_timer(0.5).timeout


func _wav(frames: int) -> PackedByteArray:
	var bytes := "524946460000000057415645666d74201000000001000100803e0000007d0000020010006461746100000000".hex_decode()
	bytes.resize(44 + 2 * frames)
	bytes.encode_u32(4, bytes.size() - 8)
	bytes.encode_u32(40, frames * 2)
	for i in range(frames):
		bytes.encode_s16(44 + i * 2, int(sin(i * 0.3) * 8000))
	return bytes
