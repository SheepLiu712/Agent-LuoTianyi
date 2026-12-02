extends SceneTree
const Api = preload("res://src/network/media_api.gd")
const Player = preload("res://src/media/user_audio_player.gd")
const Cache = preload("res://src/storage/audio_cache.gd")
const Bubble = preload("res://src/ui/message_bubble.gd")
const Samples = preload("res://tests/support/audio_samples.gd")
const Chat = preload("res://src/session/chat_session.gd")
const HistorySync = preload("res://src/session/history_sync.gd")
const RecordingLogger = preload("res://tests/support/recording_logger.gd")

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


class FakeTransport extends Node:
	signal state_changed(state: Dictionary)
	signal delivery_changed(wire_id: String, status: String, code: String)
	signal receipt_received(receipt: Dictionary)
	signal event_received(event: Dictionary)
	signal system_error(code: String)
	func send_event(_type: String, _payload: Dictionary, _durable: bool = true, _parallel: bool = false,
			_client_msg_id: String = "") -> String: return ""
	func get_state() -> Dictionary: return {"phase": "idle", "code": ""}
	func start(_session: Dictionary) -> Error: return OK
	func stop() -> void: pass


## 回复语音的替身：只提供语音缓存，回复语音始终不在播放。
class CacheMedia extends Node:
	signal playback_finished(id: String, code: String)
	signal message_audio_changed(id: String, state: Dictionary)
	signal mouth_changed(value: float)
	signal state_changed(state: Dictionary)
	var cache: RefCounted
	func get_audio_cache() -> RefCounted: return cache
	func set_scope(_server: String, _username: String) -> Error: return OK
	func get_state() -> Dictionary: return {"playing": false}
	func reset() -> void: pass


class QuietImages extends Node:
	signal changed(id: String, state: Dictionary)
	func start(_session: Dictionary) -> void: pass
	func stop() -> void: pass


## 历史接口的替身，应答按服务端格式：/history/state 是 chat_history.state 加上 user_id、character_id
## （history_routes.py state），分页是 chat_history.page 的结果。都先经过 JSON.parse_string。
class SyncedHistorySource extends Node:
	const STATE := '{"history_epoch": "epoch-sync", "latest_index": 0, "user_id": "alice", "character_id": "luotianyi"}'
	const PAGE := '{"history_epoch": "epoch-sync", "snapshot_latest_index": 0, "items": [], "covered_range": {"after_index": 0, "through_index": 0}, "has_more": false, "next_boundary": null}'
	func cancel() -> void: pass
	func fetch_state(_session: Dictionary) -> Dictionary:
		return {"ok": true, "code": "OK", "status": 200, "data": JSON.parse_string(STATE)}
	func fetch(_session: Dictionary, _after_index: int, _through_index: int, _count: int, _direction: String) -> Dictionary:
		return {"ok": true, "code": "OK", "status": 200, "data": JSON.parse_string(PAGE)}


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
	var api = Api.new(RecordingLogger.new(), 5.0)
	root.add_child(api)
	await test_status(api, session)
	await test_download(api, session)
	test_decoder()
	await test_player(session)
	await test_chat_after_sync(server)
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
	await _check_purposes(api, session)
	var unauthorized: Dictionary = await api.status(session.merged({"message_token": ""}, true), [])
	check(not unauthorized.ok and unauthorized.code == "NOT_LOGGED_IN",
		"missing token is refused before request: " + str(unauthorized.get("code", "")))


## 服务端媒体用途只有 image、user_audio、assistant_tts（history_routes.MediaIdentity）。
func _check_purposes(api, session: Dictionary) -> void:
	var before := fixture.requests.size()
	var reply_audio: Dictionary = await api.status(session, [{"message_uuid": "wav-1", "purpose": "reply_audio"}])
	check(not reply_audio.ok and reply_audio.code == "INVALID_INPUT" and fixture.requests.size() == before,
		"reply_audio is not a server media purpose and is refused before request")
	check(Api.PURPOSES.size() == 3 and "reply_audio" not in Api.PURPOSES,
		"media purposes match history_routes.MediaIdentity")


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
	var logger := RecordingLogger.new()
	var cache = Cache.new(temp_root.path_join("audio"), logger)
	check(cache.set_scope(session.server, "alice") == OK, "cache scope opens")
	var tts := FakeTts.new()
	root.add_child(tts)
	var player = Player.new(cache, logger, tts)
	root.add_child(player)
	# 账号 session 不含历史版本；版本由历史同步经 set_history_epoch 提供。
	player.start({"server": session.server, "message_token": session.message_token})
	var requests_before := fixture.requests.size()
	var not_ready: Dictionary = await player.play("wav-1")
	check(str(not_ready.get("code", "")) == "HISTORY_NOT_READY" and fixture.requests.size() == requests_before,
		"uncached audio waits for the history epoch instead of sending a request")
	check(Bubble._user_audio_message("HISTORY_NOT_READY", false) == "聊天记录还在同步，请稍后再试。",
		"history-not-ready has its own bubble hint")
	var published: Array = []
	var record := func(id: String, state: Dictionary): published.append([id, state])
	player.changed.connect(record)
	player.set_history_epoch(session.history_epoch, session.character_id)
	player.changed.disconnect(record)
	check(published.any(func(item): return item[0] == "wav-1" and item[1].get("status") == "idle" and item[1].get("code") == ""),
		"epoch arrival publishes a cleared state so the bubble drops the old hint")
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
	# 历史版本变化：只作废内存里的 /media/status 结果，磁盘上的语音文件保留并继续命中（负责人决定）。
	player.set_history_epoch("epoch-2", session.character_id)
	check(not player.has_state("wav-1"), "epoch change forgets in-memory media status")
	var before := fixture.count_path("/media/messages/wav-1/")
	var refreshed: Dictionary = await player.play("wav-1")
	check(str(refreshed.status) == "playing", "epoch change still plays")
	check(fixture.count_path("/media/messages/wav-1/") == before, "epoch change keeps the disk cache")
	player.stop()
	var statuses := fixture.count_path("/media/status")
	var fresh: Dictionary = await player.play("wav-2")
	check(str(fresh.status) == "playing", "uncached audio plays after the epoch change")
	var status_body: Variant = JSON.parse_string(_last_request("/media/status").body.get_string_from_utf8())
	check(fixture.count_path("/media/status") == statuses + 1 and status_body is Dictionary
		and status_body.get("history_epoch") == "epoch-2", "status after the epoch change uses the new epoch")
	check(str(_last_request("/media/messages/wav-2/").target).contains("history_epoch=epoch-2"),
		"download after the epoch change uses the new epoch")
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


## 账号 session 里没有历史版本：同步完成后，聊天会话里的语音播放器要从历史同步拿到版本和角色，
## 播放一条本地没有缓存的语音时，两个媒体请求都必须带上它们。
func test_chat_after_sync(server: String) -> void:
	var logger := RecordingLogger.new()
	var cache = Cache.new(temp_root.path_join("audio-chat"), logger)
	check(cache.set_scope(server, "alice") == OK, "chat cache scope opens")
	var media := CacheMedia.new()
	media.cache = cache
	var chat = Chat.new(FakeTransport.new(), logger, media, HistorySync.new(SyncedHistorySource.new(), null, logger), null, QuietImages.new())
	root.add_child(chat)
	chat.start({"server": server, "username": "alice", "message_token": "media-token"})
	check(await until(func(): return chat.get_history_state().phase == "complete"), "history sync completes")
	var statuses := fixture.count_path("/media/status")
	var played: Dictionary = await chat.play_user_audio("synced-1")
	check(str(played.get("status", "")) == "playing", "uncached audio plays after sync: " + str(played.get("code", "")))
	var status_body: Variant = JSON.parse_string(_last_request("/media/status").body.get_string_from_utf8())
	check(fixture.count_path("/media/status") == statuses + 1 and status_body is Dictionary
		and status_body.get("history_epoch") == "epoch-sync" and status_body.get("character_id") == "luotianyi",
		"status request carries the synced history_epoch and character_id")
	check(str(_last_request("/media/messages/synced-1/").target)
		== "/media/messages/synced-1/user_audio?character_id=luotianyi&history_epoch=epoch-sync",
		"download carries the synced history_epoch and character_id")
	chat.stop()
	chat.queue_free()
	await process_frame


func _last_request(prefix: String) -> Dictionary:
	for index in range(fixture.requests.size() - 1, -1, -1):
		if str(fixture.requests[index].path).begins_with(prefix):
			return fixture.requests[index]
	return {"path": "", "target": "", "body": PackedByteArray()}


func _remove_tree(path: String) -> void:
	for folder in DirAccess.get_directories_at(path):
		_remove_tree(path.path_join(folder))
	for file in DirAccess.get_files_at(path):
		DirAccess.remove_absolute(path.path_join(file))
	DirAccess.remove_absolute(path)
