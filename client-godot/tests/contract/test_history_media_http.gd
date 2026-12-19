extends "res://tests/support/test_harness.gd"

const HistoryApi = preload("res://src/network/history_api.gd")
const MediaApi = preload("res://src/network/media_api.gd")


func _run_all() -> void:
	var base: String = OS.get_environment("GODOT_TEST_SERVER")
	if not base.begins_with("http://127.0.0.1:"):
		_fail("missing loopback fixture address")
		return
	var session: Dictionary = {"server": base, "username": "tester",
		"message_token": "fixture-message-token", "character_id": "luotianyi", "history_epoch": "fixture-epoch-1"}
	await _reset(base)
	var history: HistoryApi = HistoryApi.new(3.0, null)
	var media: MediaApi = MediaApi.new(null, 3.0)
	root.add_child(history)
	root.add_child(media)
	var result: Dictionary = await history.fetch_state_async(session)
	_eq(result.get("ok", false), true, "history state accepted")
	_eq(result.get("status", 0), 200, "history state HTTP status")
	var data: Dictionary = result.get("data", {})
	_eq(data.get("user_id", ""), "fixture-user", "history user")
	_eq(data.get("character_id", ""), "luotianyi", "history character query")
	_eq(data.get("history_epoch", ""), "fixture-epoch-1", "history epoch")
	_eq(data.get("latest_index", 0), 3, "history latest index")
	await _pages(history, session)
	await _media(media, session)
	var mismatch: Dictionary = session.duplicate()
	mismatch["history_epoch"] = "obsolete-epoch"
	for response: Dictionary in [await history.fetch_page_async(mismatch, 0, 3),
		await media.download_async(mismatch, "fixture-media", "image")]:
		_eq(response.get("ok", true), false, "epoch mismatch denied")
		_eq(response.get("status", 0), 409, "epoch mismatch HTTP status")
		_eq(response.get("code", ""), "HISTORY_EPOCH_MISMATCH", "epoch conflict decoded")
	history.queue_free()
	media.queue_free()
	await _frames(2)


func _pages(history: HistoryApi, session: Dictionary) -> void:
	var result: Dictionary = await history.fetch_page_async(session, 0, 3, 2, "desc")
	_eq(result.get("ok", false), true, "history protocol v2 accepted")
	var data: Dictionary = result.get("data", {})
	var items: Array[Variant] = data.get("items", [])
	_eq(items.size(), 2, "history limit query")
	if items.size() == 2:
		_eq(items[0].get("index", 0), 2, "descending page low index")
		_eq(items[1].get("index", 0), 3, "descending page high index")
	var covered: Dictionary = data.get("covered_range", {})
	_eq(covered.get("after_index", -1), 1, "descending coverage start")
	_eq(covered.get("through_index", -1), 3, "descending coverage end")
	_eq(data.get("snapshot_latest_index", 0), 3, "history snapshot")
	_eq(data.get("has_more", false), true, "history pagination")
	_eq(data.get("next_boundary", 0), 1, "history descending boundary")
	result = await history.fetch_page_async(session, 1, 3, 1, "asc")
	data = result.get("data", {})
	items = data.get("items", [])
	_eq(items.size(), 1, "ascending count")
	if items.size() == 1:
		_eq(items[0].get("index", 0), 2, "after/through/direction respected")
	covered = data.get("covered_range", {})
	_eq(covered.get("after_index", -1), 1, "ascending coverage start")
	_eq(covered.get("through_index", -1), 2, "ascending coverage end")
	_eq(data.get("next_boundary", 0), 2, "ascending boundary")


func _media(media: MediaApi, session: Dictionary) -> void:
	var identities: Array[Dictionary] = [
		{"message_uuid": "fixture-media", "purpose": "user_audio"},
		{"message_uuid": "missing-media", "purpose": "image"},
	]
	var result: Dictionary = await media.fetch_status_async(session, identities)
	_eq(result.get("ok", false), true, "media status accepted")
	var data: Dictionary = result.get("data", {})
	_eq(data.get("history_epoch", ""), session.get("history_epoch", ""), "media status epoch")
	var items: Array[Variant] = data.get("items", [])
	_eq(items.size(), 2, "media status identities")
	if items.size() == 2:
		_eq(items[0].get("available", false), true, "audio available")
		_eq(items[0].get("duration_ms", 0), 125, "audio duration")
		_eq(items[0].get("byte_length", 0), 4044, "audio status byte length")
		_eq(items[1].get("available", true), false, "missing image unavailable")
	for purpose: String in ["user_audio", "assistant_tts", "image"]:
		result = await media.download_async(session, "fixture-media", purpose)
		_eq(result.get("ok", false), true, "media download " + purpose)
		data = result.get("data", {})
		var bytes: PackedByteArray = data.get("bytes", PackedByteArray())
		_eq(data.get("byte_length", 0), bytes.size(), "download byte length")
		if purpose == "image":
			_eq(data.get("mime_type", ""), "image/png", "image content type")
			_eq(bytes.slice(0, 8).hex_encode(), "89504e470d0a1a0a", "PNG bytes")
		else:
			_eq(data.get("mime_type", ""), "audio/wav", "audio content type")
			_eq(bytes.size(), 4044, "audio complete download")
			_eq(bytes.slice(0, 4).get_string_from_ascii(), "RIFF", "WAV bytes")
	result = await media.download_async(session, "missing-media", "image")
	_eq(result.get("ok", true), false, "missing download fails")
	_eq(result.get("status", 0), 404, "missing download HTTP status")
	_eq(result.get("code", ""), "NOT_FOUND", "missing download code")


func _reset(base: String) -> void:
	var http: HTTPRequest = HTTPRequest.new()
	http.timeout = 3.0
	root.add_child(http)
	var error: Error = http.request(base + "/__fixture__/reset", PackedStringArray(), HTTPClient.METHOD_POST)
	_eq(error, OK, "fixture reset starts")
	if error == OK:
		var response: Array[Variant] = await http.request_completed
		_eq(response[0], HTTPRequest.RESULT_SUCCESS, "fixture reset completes")
		_eq(response[1], 200, "fixture reset status")
	http.queue_free()
