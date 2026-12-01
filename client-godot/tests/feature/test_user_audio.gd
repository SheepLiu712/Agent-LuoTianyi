extends SceneTree
const Api = preload("res://src/network/media_api.gd")
const Player = preload("res://src/media/user_audio_player.gd")
const Cache = preload("res://src/storage/audio_cache.gd")
const Bubble = preload("res://src/ui/message_bubble.gd")
const Samples = preload("res://tests/support/audio_samples.gd")

var failures: Array[String] = []
var temp_root := ""
var wav_bytes: PackedByteArray
var m4a_bytes: PackedByteArray
var fixture: Fixture


class FakeTts:
	extends Node
	signal state_changed(state: Dictionary)
	var playing := false
	func is_tts_playing() -> bool:
		return playing
	func begin() -> void:
		playing = true
		state_changed.emit({"playing": true})
	func finish() -> void:
		playing = false
		state_changed.emit({"playing": false})


class Fixture:
	extends Node
	var server := TCPServer.new()
	var requests: Array[Dictionary] = []
	var wav_bytes: PackedByteArray
	var m4a_bytes: PackedByteArray
	var status_epoch := ""
	var peers: Array = []
	var buffers: Dictionary = {}

	func start() -> String:
		if server.listen(0, "127.0.0.1") != OK:
			return ""
		return "http://127.0.0.1:" + str(server.get_local_port())

	func _process(_delta: float) -> void:
		while server.is_connection_available():
			var peer: StreamPeerTCP = server.take_connection()
			if peer != null:
				peers.append(peer)
				buffers[peer] = PackedByteArray()
		for peer in peers.duplicate():
			if not is_instance_valid(peer) or peer.get_status() != StreamPeerTCP.STATUS_CONNECTED:
				peers.erase(peer)
				buffers.erase(peer)
				continue
			var available: int = peer.get_available_bytes()
			if available > 0:
				var read_result: Array = peer.get_data(available)
				if int(read_result[0]) == OK:
					var buffer: PackedByteArray = buffers.get(peer, PackedByteArray())
					buffer.append_array(read_result[1])
					buffers[peer] = buffer
			_handle_peer(peer)

	func _handle_peer(peer: StreamPeerTCP) -> void:
		var buffer: PackedByteArray = buffers.get(peer, PackedByteArray())
		var header_end := _find_header_end(buffer)
		if header_end < 0:
			return
		var lines := buffer.slice(0, header_end).get_string_from_utf8().split("\r\n")
		if lines.is_empty():
			return
		var first := lines[0].split(" ")
		if first.size() < 3:
			return
		var headers := {}
		for index in range(1, lines.size()):
			var colon := lines[index].find(":")
			if colon > 0:
				headers[lines[index].left(colon).to_lower()] = lines[index].substr(colon + 1).strip_edges()
		var total := header_end + 4 + int(headers.get("content-length", "0"))
		if buffer.size() < total:
			return
		var body := buffer.slice(header_end + 4, total)
		buffers[peer] = PackedByteArray()
		var target: String = first[1]
		var path := target
		var question := target.find("?")
		if question >= 0:
			path = target.left(question)
		var request := {
			"method": first[0], "target": target, "path": path,
			"headers": headers, "body": body,
		}
		requests.append(request)
		if path.begins_with("/media/messages/slow/"):
			return
		var response := _respond(request)
		var status := int(response.get("status", 200))
		var response_body: PackedByteArray = response.get("body", PackedByteArray())
		var content_type := str(response.get("content_type", "application/json"))
		var reason: String = {200: "OK", 302: "Found", 401: "Unauthorized", 404: "Not Found", 409: "Conflict"}.get(status, "OK")
		var head := "HTTP/1.1 %d %s\r\nContent-Length: %d\r\nContent-Type: %s\r\nConnection: close\r\n\r\n" % [
			status, reason, response_body.size(), content_type,
		]
		peer.put_data(head.to_utf8_buffer())
		peer.put_data(response_body)
		peer.disconnect_from_host()
		peers.erase(peer)
		buffers.erase(peer)

	func _respond(request: Dictionary) -> Dictionary:
		var path := str(request.path)
		if path == "/media/status":
			var body: Variant = JSON.parse_string(request.body.get_string_from_utf8())
			var items: Array = []
			if body is Dictionary:
				for raw in body.get("items", []):
					var uuid := str(raw.get("message_uuid", ""))
					items.append({
						"message_uuid": uuid,
						"purpose": str(raw.get("purpose", "")),
						"available": uuid != "unavailable",
						"duration_ms": 3000 if uuid.begins_with("aac") else 1200,
						"mime_type": "audio/mp4" if uuid.begins_with("aac") else "audio/wav",
						"byte_length": wav_bytes.size(),
					})
			return {"status": 200, "body": JSON.stringify({
				"history_epoch": status_epoch if not status_epoch.is_empty() else (
					str(body.get("history_epoch", "")) if body is Dictionary else ""),
				"items": items,
			}).to_utf8_buffer()}
		if path.begins_with("/media/messages/"):
			var rest := path.trim_prefix("/media/messages/").split("/")
			var uuid := rest[0] if rest.size() > 0 else ""
			if uuid == "missing":
				return {"status": 404, "body": JSON.stringify({"detail": "gone"}).to_utf8_buffer()}
			if uuid == "stale":
				return {"status": 409, "body": JSON.stringify({"detail": "HISTORY_EPOCH_MISMATCH"}).to_utf8_buffer()}
			if uuid == "unauthorized":
				return {"status": 401, "body": JSON.stringify({"detail": "bad token"}).to_utf8_buffer()}
			if uuid == "redirect":
				return {"status": 302, "body": PackedByteArray()}
			if uuid.begins_with("aac") and not m4a_bytes.is_empty():
				return {"status": 200, "body": m4a_bytes, "content_type": "audio/mp4"}
			return {"status": 200, "body": wav_bytes, "content_type": "audio/wav"}
		return {"status": 404, "body": JSON.stringify({"detail": "not found"}).to_utf8_buffer()}

	func _find_header_end(buffer: PackedByteArray) -> int:
		var marker := PackedByteArray([13, 10, 13, 10])
		if buffer.size() < marker.size():
			return -1
		for index in range(buffer.size() - marker.size() + 1):
			if buffer.slice(index, index + marker.size()) == marker:
				return index
		return -1

	func count_path(prefix: String) -> int:
		var total := 0
		for request in requests:
			if str(request.path).begins_with(prefix):
				total += 1
		return total


func check(value: bool, label: String) -> void:
	if not value:
		failures.append(label)
		print("FAIL: ", label)


func until(predicate: Callable, timeout_ms: int = 3000) -> bool:
	var deadline := Time.get_ticks_msec() + timeout_ms
	while not predicate.call() and Time.get_ticks_msec() < deadline:
		await process_frame
	return predicate.call()


func _initialize() -> void:
	run.call_deferred()


func run() -> void:
	temp_root = OS.get_temp_dir().path_join("agentluo-user-audio-" + str(Time.get_ticks_usec()))
	DirAccess.make_dir_recursive_absolute(temp_root)
	wav_bytes = Samples.tone(0.3)
	var fixture_path := OS.get_environment("GODOT_TEST_AAC")
	if fixture_path.is_empty():
		fixture_path = ProjectSettings.globalize_path("res://").path_join(
			"../server/tests/fixtures/audio/aac-lc.m4a").simplify_path()
	if FileAccess.file_exists(fixture_path):
		m4a_bytes = FileAccess.get_file_as_bytes(fixture_path)
	fixture = Fixture.new()
	fixture.wav_bytes = wav_bytes
	fixture.m4a_bytes = m4a_bytes
	root.add_child(fixture)
	var server := fixture.start()
	check(not server.is_empty(), "local media fixture starts")
	var session := {
		"server": server, "message_token": "media-token",
		"history_epoch": "epoch-1", "character_id": "luotianyi",
	}
	var api = Api.new(5.0)
	root.add_child(api)
	await test_status(api, session)
	await test_download(api, session)
	test_decoder()
	await test_player(session)
	api.queue_free()
	fixture.queue_free()
	_remove_tree(temp_root)
	print("User audio: ", "PASS" if failures.is_empty() else "FAIL")
	quit(0 if failures.is_empty() else 1)


func test_status(api, session: Dictionary) -> void:
	var response: Dictionary = await api.status(session, [
		{"message_uuid": "wav-1", "purpose": "user_audio"},
		{"message_uuid": "unavailable", "purpose": "user_audio"},
	])
	check(response.ok, "status request succeeds: " + str(response.code))
	var items: Array = response.get("data", {}).get("items", [])
	check(items.size() == 2, "status keeps both items")
	if items.size() == 2:
		check(items[0].available and items[0].duration_ms == 1200, "available item keeps duration")
		check(str(items[0].mime_type) == "audio/wav", "available item keeps mime")
		check(not items[1].available, "unavailable item is classified")
	var request: Dictionary = fixture.requests.back()
	check(request.method == "POST" and request.path == "/media/status", "status method and path")
	check(request.headers.get("authorization") == "Bearer media-token", "status sends Bearer token")
	var body: Variant = JSON.parse_string(request.body.get_string_from_utf8())
	check(body is Dictionary and body.get("character_id") == "luotianyi"
		and body.get("history_epoch") == "epoch-1", "status body carries character and epoch")
	var sent_items: Array = body.get("items", []) if body is Dictionary else []
	check(sent_items.size() == 2 and not sent_items[0].has("available"),
		"status items only carry uuid and purpose")
	fixture.status_epoch = "epoch-1"
	var mismatch: Dictionary = await api.status(session.merged({"history_epoch": "client-epoch-2"}, true), [
		{"message_uuid": "wav-1", "purpose": "user_audio"},
	])
	fixture.status_epoch = ""
	check(not mismatch.ok and mismatch.code == "HISTORY_EPOCH_MISMATCH", "status epoch mismatch is classified")
	var unauthorized: Dictionary = await api.status(session.merged({"message_token": ""}, true), [])
	check(not unauthorized.ok and unauthorized.code == "NOT_LOGGED_IN",
		"missing token is refused before request: " + str(unauthorized.get("code", "")))


func test_download(api, session: Dictionary) -> void:
	var response: Dictionary = await api.download(session, "wav-1", "user_audio")
	check(response.ok and response.data.bytes == wav_bytes, "download returns the original bytes")
	check(response.data.mime_type.begins_with("audio/wav"), "download keeps response mime")
	var request: Dictionary = fixture.requests.back()
	check(request.method == "GET", "download uses GET")
	check(request.target == "/media/messages/wav-1/user_audio?character_id=luotianyi&history_epoch=epoch-1",
		"download path and query are exact")
	check(request.headers.get("authorization") == "Bearer media-token", "download sends Bearer token")
	response = await api.download(session, "missing", "user_audio")
	check(not response.ok and response.code == "NOT_FOUND", "404 is classified as not found")
	response = await api.download(session, "stale", "user_audio")
	check(not response.ok and response.code == "HISTORY_EPOCH_MISMATCH", "409 is classified as epoch mismatch")
	response = await api.download(session, "unauthorized", "user_audio")
	check(not response.ok and response.code == "AUTH_REJECTED", "401 is classified as auth rejection")
	response = await api.download(session, "", "user_audio")
	check(not response.ok and response.code == "INVALID_INPUT", "empty uuid is refused")
	var before := fixture.requests.size()
	response = await api.download(session, "redirect", "user_audio")
	check(not response.ok and response.code == "REDIRECT_BLOCKED",
		"redirects are refused: " + str(response.get("code", "")) + "/" + str(response.get("status", 0)))
	check(fixture.requests.size() == before + 1, "redirect is not followed")


func test_decoder() -> void:
	check(Bubble.format_duration_ms(3200) == "0:03", "bubble formats 3.2s as 0:03")
	check(Bubble.format_duration_ms(65000) == "1:05", "bubble formats 65s as 1:05")
	check(Bubble.format_duration_ms(0) == "", "bubble hides zero duration")
	if not ClassDB.class_exists("M4aDecoder"):
		print("SKIP: M4aDecoder native extension unavailable")
		return
	check(not m4a_bytes.is_empty(), "AAC fixture bytes are available")
	if m4a_bytes.is_empty():
		return
	var decoder: Object = ClassDB.instantiate("M4aDecoder")
	check(decoder.open(m4a_bytes), "real AAC-LC file opens")
	var status: Dictionary = decoder.get_status()
	check(bool(status.ok), "AAC decoder reports ok")
	check(int(status.sample_rate) > 0, "AAC decoder reports sample rate")
	check(int(status.channels) in [1, 2], "AAC decoder reports mono/stereo")
	check(int(status.frames) > 0, "AAC decoder reports frames")
	var frames: PackedVector2Array = decoder.read_frames(int(status.frames))
	check(frames.size() == int(status.frames), "AAC decoder returns the promised frames")
	decoder.close()


func test_player(session: Dictionary) -> void:
	var cache = Cache.new(temp_root.path_join("audio"))
	check(cache.set_scope(session.server, "alice") == OK, "cache scope opens")
	var tts := FakeTts.new()
	root.add_child(tts)
	var player = Player.new(cache, tts)
	root.add_child(player)
	player.start(session)
	var playing: Dictionary = await player.play("wav-1")
	check(str(playing.get("status", "")) == "playing", "player starts user audio")
	check(int(playing.get("duration_ms", 0)) >= 200, "player keeps decoded duration")
	var entry: Dictionary = cache.lookup("wav-1")
	check(not entry.is_empty() and str(entry.get("purpose", "")) == "user_audio", "download lands in user_audio cache")
	check(str(entry.get("history_epoch", "")) == "epoch-1", "cache records current epoch")
	check(str(entry.get("mime_type", "")).begins_with("audio/wav"), "cache records mime")
	check(bool(entry.get("pinned", false)), "playing entry is pinned")
	player.stop()
	check(not bool(cache.lookup("wav-1").get("pinned", false)), "stop unpins the entry")
	check(not player.has_state("wav-1") or str(player.get_state("wav-1").status) == "idle",
		"stop returns to idle")
	var downloads := fixture.count_path("/media/messages/wav-1/")
	var cached_state: Dictionary = await player.play("wav-1")
	check(str(cached_state.status) == "playing", "cached user audio plays again")
	check(fixture.count_path("/media/messages/wav-1/") == downloads, "cache hit avoids a second download")
	player.stop()
	var unavailable: Dictionary = await player.play("unavailable")
	check(str(unavailable.get("code", "")) == "MEDIA_UNAVAILABLE",
		"unavailable media is reported: " + str(unavailable.get("code", "")))
	check(fixture.count_path("/media/messages/unavailable/") == 0, "unavailable media is not downloaded")
	var missing: Dictionary = await player.play("missing")
	check(str(missing.get("code", "")) == "NOT_FOUND", "player surfaces 404")
	var stale: Dictionary = await player.play("stale")
	check(str(stale.get("code", "")) == "HISTORY_EPOCH_MISMATCH", "player surfaces 409")
	# 切歌：慢下载在途时启动另一条，旧结果必须作废。
	player.play("slow-1")
	await create_timer(0.15).timeout
	var switched: Dictionary = await player.play("wav-1")
	check(str(switched.status) == "playing", "second click starts the new track")
	await create_timer(0.05).timeout
	check(str(player.get_state("slow-1").get("status", "")) != "playing", "in-flight old track is discarded")
	player.stop()
	# TTS 优先。
	tts.begin()
	var blocked: Dictionary = await player.play("wav-1")
	check(str(blocked.get("code", "")) == "TTS_PLAYING", "TTS playing blocks user audio")
	tts.finish()
	var started: Dictionary = await player.play("wav-1")
	check(str(started.status) == "playing", "user audio starts after TTS ends")
	tts.begin()
	await process_frame
	check(str(player.get_state("wav-1").get("status", "")) == "idle", "TTS start interrupts user audio")
	tts.finish()
	# 代次失效：epoch 变化后旧缓存不再命中并记录新 epoch。
	var second := session.merged({"history_epoch": "epoch-2"}, true)
	player.start(second)
	var before := fixture.count_path("/media/messages/wav-1/")
	var refreshed: Dictionary = await player.play("wav-1")
	check(str(refreshed.status) == "playing", "epoch change still plays")
	check(fixture.count_path("/media/messages/wav-1/") == before + 1, "epoch change forces a re-download")
	check(str(cache.lookup("wav-1").get("history_epoch", "")) == "epoch-2", "cache is rewritten for the new epoch")
	player.stop()
	if not m4a_bytes.is_empty():
		if ClassDB.class_exists("M4aDecoder"):
			var aac: Dictionary = await player.play("aac-1")
			check(str(aac.status) == "playing", "M4A user audio plays through the native decoder")
			check(int(aac.duration_ms) > 0, "M4A duration is reported")
			check(cache.lookup("aac-1").get("mime_type", "").begins_with("audio/mp4"), "M4A mime is cached")
			player.stop()
		else:
			var unsupported: Dictionary = await player.play("aac-1")
			check(str(unsupported.get("code", "")) == "AAC_DECODER_UNAVAILABLE",
				"M4A without the native decoder fails explicitly")
	player.queue_free()
	tts.queue_free()


func _remove_tree(path: String) -> void:
	for folder in DirAccess.get_directories_at(path):
		_remove_tree(path.path_join(folder))
	for file in DirAccess.get_files_at(path):
		DirAccess.remove_absolute(path.path_join(file))
	DirAccess.remove_absolute(path)
