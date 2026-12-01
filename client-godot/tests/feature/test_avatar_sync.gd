extends SceneTree
## 头像同步的端到端夹具：本地 TCP HTTP 服务，不访问公网。
const AvatarApi = preload("res://src/network/avatar_api.gd")
const AvatarProfile = preload("res://src/session/avatar_profile.gd")
const AvatarStore = preload("res://src/storage/avatar_store.gd")
const BubbleScene = preload("res://scenes/ui/chat/message_bubble.tscn")
const VirtualListScene = preload("res://scenes/ui/chat/virtual_message_list.tscn")
const DynamicDetail = preload("res://src/ui/dynamic_detail.gd")
const RED := Color(1, 0, 0, 1)
const GREEN := Color(0, 1, 0, 1)
const BLUE := Color(0, 0, 1, 1)
var failures: Array[String] = []
var _root := ""

class RecordingLogger extends RefCounted:
	var entries: Array[Dictionary] = []
	func record_as(category: String, event: String, fields: Dictionary = {}) -> Error:
		entries.append({"category": category, "event": event, "fields": fields.duplicate(true)})
		return OK

class HttpFixture:
	extends Node
	var server := TCPServer.new()
	var port := 0
	var requests: Array[Dictionary] = []
	var state: Dictionary = {"revision": "1", "user": null, "agent": null, "sync_token": "sync-token"}
	var rejected_tokens: Array[String] = []
	var offline := false
	var redirect := false
	## 按服务端 put_avatar 对无效图片的处理（ValueError → 422，detail 为字符串）应答 PUT。
	var reject_put := false
	var hold_count := 0
	var _clients: Array[Dictionary] = []
	var _held: Array[Dictionary] = []

	func start() -> bool:
		if server.listen(0, "127.0.0.1") != OK:
			return false
		port = server.get_local_port()
		set_process(true)
		return port > 0

	func url() -> String:
		return "http://127.0.0.1:%d" % port

	func stop() -> void:
		for client in _clients:
			var peer: StreamPeerTCP = client.peer
			if peer != null:
				peer.disconnect_from_host()
		_clients.clear()
		_held.clear()
		server.stop()
		queue_free()

	func release() -> void:
		var held := _held.duplicate()
		_held.clear()
		for client in held:
			_answer(client, client.request)

	func count(method: String) -> int:
		var total := 0
		for request in requests:
			if str(request.method) == method:
				total += 1
		return total

	func last(method: String) -> Dictionary:
		for index in range(requests.size() - 1, -1, -1):
			if str(requests[index].method) == method:
				return requests[index]
		return {}

	func last_side(method: String, side: String) -> Dictionary:
		var prefix := "/avatars/%s?" % side
		for index in range(requests.size() - 1, -1, -1):
			if str(requests[index].method) == method and str(requests[index].path).begins_with(prefix):
				return requests[index]
		return {}

	func _process(_delta: float) -> void:
		while server.is_connection_available():
			var peer := server.take_connection()
			_clients.append({"peer": peer, "buffer": PackedByteArray(), "request": null, "done": false})
		var kept: Array[Dictionary] = []
		for client in _clients:
			_pump(client)
			if not bool(client.done):
				kept.append(client)
		_clients = kept

	func _pump(client: Dictionary) -> void:
		var peer: StreamPeerTCP = client.peer
		if peer == null or peer.get_status() != StreamPeerTCP.STATUS_CONNECTED:
			client.done = true
			return
		var available := peer.get_available_bytes()
		if available > 0:
			var chunk: Array = peer.get_partial_data(available)
			if int(chunk[0]) != OK:
				client.done = true
				return
			var buffer: PackedByteArray = client.buffer
			buffer.append_array(chunk[1])
			client.buffer = buffer
		var bytes: PackedByteArray = client.buffer
		var header_end := _find_header_end(bytes)
		if header_end < 0:
			return
		if client.request != null:
			return
		var head := bytes.slice(0, header_end).get_string_from_utf8()
		var lines := head.split("\r\n")
		if lines.is_empty():
			client.done = true
			return
		var method_parts := lines[0].split(" ")
		if method_parts.size() < 2:
			client.done = true
			return
		var headers: Dictionary = {}
		for index in range(1, lines.size()):
			var pair := lines[index].split(":", true, 1)
			if pair.size() == 2:
				headers[pair[0].strip_edges().to_lower()] = pair[1].strip_edges()
		var length := int(headers.get("content-length", "0"))
		var body_start := header_end + 4
		if bytes.size() < body_start + length:
			return
		var body := bytes.slice(body_start, body_start + length).get_string_from_utf8()
		var parsed: Variant = null
		if not body.is_empty():
			parsed = JSON.parse_string(body)
		var request: Dictionary = {"method": str(method_parts[0]), "path": str(method_parts[1]),
			"headers": headers, "body": body, "json": parsed}
		requests.append(request)
		client.request = request
		if hold_count > 0:
			hold_count -= 1
			_held.append(client)
			return
		_answer(client, request)

	func _answer(client: Dictionary, request: Dictionary) -> void:
		if offline:
			client.done = true
			var peer: StreamPeerTCP = client.peer
			if peer != null:
				peer.disconnect_from_host()
			return
		var auth := str((request.headers as Dictionary).get("authorization", ""))
		var token := auth.trim_prefix("Bearer ")
		if token.is_empty() or token in rejected_tokens:
			_write(client, 401, {})
			return
		var target := str(request.path)
		if redirect and target.find("redirect") >= 0:
			_write(client, 302, {}, {"Location": "/elsewhere"})
			return
		var route := _route(target)
		if route == "/avatars" and str(request.method) == "GET":
			var if_none_match := str((request.headers as Dictionary).get("if-none-match", ""))
			if if_none_match.trim_prefix("\"").trim_suffix("\"") == str(state.revision):
				_write(client, 304, null, {"X-Avatar-Token": str(state.sync_token)})
			else:
				_write(client, 200, _snapshot())
			return
		if route.begins_with("/avatars/") and str(request.method) == "PUT":
			_answer_put(client, route.trim_prefix("/avatars/"), request)
			return
		_write(client, 404, {})

	func _answer_put(client: Dictionary, side: String, request: Dictionary) -> void:
		if side not in ["user", "agent"]:
			_write(client, 404, {})
			return
		var data: Dictionary = request.json if request.json is Dictionary else {}
		if not data.has("image"):
			_write(client, 400, {})
			return
		if reject_put:
			_write(client, 422, {"detail": "头像图片无效"})
			return
		state[side] = data.get("image")
		state.revision = str(int(str(state.revision)) + 1)
		_write(client, 200, _snapshot())

	func _write(client: Dictionary, status: int, data: Variant, extra: Dictionary = {}) -> void:
		var reason: String = {200: "OK", 302: "Found", 304: "Not Modified", 400: "Bad Request",
			401: "Unauthorized", 404: "Not Found", 422: "Unprocessable Entity"}.get(status, "Error")
		var body := PackedByteArray()
		if data != null:
			body = JSON.stringify(data).to_utf8_buffer()
		var head := "HTTP/1.1 %d %s\r\nContent-Length: %d\r\nConnection: close\r\nCache-Control: no-store\r\n" % [
			status, reason, body.size()]
		if data != null:
			head += "Content-Type: application/json\r\n"
		for key in extra:
			head += "%s: %s\r\n" % [str(key), str(extra[key])]
		head += "\r\n"
		var peer: StreamPeerTCP = client.peer
		if peer != null:
			peer.put_data(head.to_utf8_buffer())
			if not body.is_empty():
				peer.put_data(body)
			peer.disconnect_from_host()
		client.done = true

	func _snapshot() -> Dictionary:
		return {"revision": str(state.revision), "user": state.user, "agent": state.agent,
			"sync_token": str(state.sync_token)}

	static func _find_header_end(bytes: PackedByteArray) -> int:
		for index in range(0, bytes.size() - 3):
			if bytes[index] == 13 and bytes[index + 1] == 10 and bytes[index + 2] == 13 and bytes[index + 3] == 10:
				return index
		return -1

	static func _route(target: String) -> String:
		var query := target.find("?")
		return target.left(query) if query >= 0 else target

func check(ok: bool, label: String) -> void:
	if not ok:
		failures.append(label)
		print("FAIL: ", label)

func _initialize() -> void:
	run.call_deferred()

func run() -> void:
	_root = "user://avatar-sync-%s" % Time.get_ticks_usec()
	_check_helpers()
	await _check_avatar_injection()
	var fixture = HttpFixture.new()
	root.add_child(fixture)
	check(fixture.start(), "local avatar HTTP fixture listens")
	if fixture.port == 0:
		await _finish()
		return
	await _check_fetch_and_not_modified(fixture)
	await _check_put_and_reset(fixture)
	await _check_auth_and_redirect(fixture)
	await _check_retry_budget(fixture)
	await _check_rejected_upload(fixture)
	await _check_generation(fixture)
	var other = HttpFixture.new()
	var third = HttpFixture.new()
	root.add_child(other)
	root.add_child(third)
	check(other.start(), "second fixture listens")
	check(third.start(), "third fixture listens")
	if other.port != 0 and third.port != 0:
		await _check_switch_isolation(other, third)
		await _check_null_migration(other, third)
	fixture.stop()
	other.stop()
	third.stop()
	await process_frame
	_finish()

func _check_helpers() -> void:
	var bytes := _png(64, 64, RED)
	var wire := AvatarApi.encode_image(bytes)
	check(wire.begins_with("data:image/png;base64,"), "encoded avatar uses data URI")
	check(AvatarApi.decode_image(wire) == bytes, "encoded avatar decodes back to the same bytes")
	check(AvatarApi.decode_image(wire.substr(wire.find(",") + 1)) == bytes, "raw base64 payload is accepted")


func _check_avatar_injection() -> void:
	var user_texture := _texture(GREEN)
	var agent_texture := _texture(BLUE)
	var own_bubble = BubbleScene.instantiate()
	var agent_bubble = BubbleScene.instantiate()
	root.add_child(own_bubble)
	root.add_child(agent_bubble)
	await process_frame
	own_bubble.configure({"role": "user", "text": "hello"})
	agent_bubble.configure({"role": "assistant", "text": "hi"})
	var list_avatar := _texture(RED)
	var list_agent := _texture(GREEN)
	own_bubble.set_user_avatar(user_texture)
	agent_bubble.set_agent_avatar(agent_texture)
	check((own_bubble.get_node("%Avatar") as TextureRect).texture == user_texture,
		"own message bubble uses the user avatar")
	check((agent_bubble.get_node("%Avatar") as TextureRect).texture == agent_texture,
		"assistant message bubble uses the agent avatar")

	var timeline = VirtualListScene.instantiate()
	root.add_child(timeline)
	await process_frame
	timeline.set("_nodes", {"own": own_bubble, "agent": agent_bubble})
	timeline.set_user_avatar(list_avatar)
	timeline.set_agent_avatar(list_agent)
	check((own_bubble.get_node("%Avatar") as TextureRect).texture == list_avatar,
		"virtual message list injects the user avatar into rendered bubbles")
	check((agent_bubble.get_node("%Avatar") as TextureRect).texture == list_agent,
		"virtual message list injects the agent avatar into rendered bubbles")

	var user_post := {"author_type": "user", "author_name": "alice"}
	var agent_post := {"author_type": "agent", "author_name": "tianyi"}
	var other_post := {"author_type": "user", "author_name": "bob"}
	check(DynamicDetail.avatar_texture(user_post, user_texture, "alice") == user_texture,
		"dynamic detail uses the signed-in user's avatar")
	check(DynamicDetail.avatar_texture(agent_post, user_texture, "alice", agent_texture) == agent_texture,
		"dynamic detail uses the agent avatar for agent posts")
	check(DynamicDetail.avatar_texture(other_post, user_texture, "alice") != user_texture,
		"dynamic detail keeps the placeholder for another user")

	timeline.queue_free()
	own_bubble.queue_free()
	agent_bubble.queue_free()
	await process_frame

func _check_fetch_and_not_modified(fixture: HttpFixture) -> void:
	fixture.requests.clear()
	fixture.state = {"revision": "1", "user": _data_uri(RED), "agent": _data_uri(BLUE), "sync_token": "sync-token"}
	fixture.rejected_tokens.clear()
	var profile: Variant = _profile(fixture)
	var sides: Array[String] = []
	profile.avatar_changed.connect(func(side: String, _texture: Texture2D): sides.append(side))
	profile.start({"server": fixture.url(), "username": "alice", "message_token": "message-token"})
	check(await _wait(func(): return fixture.count("GET") >= 1), "start fetches the remote snapshot")
	var request := fixture.last("GET")
	check(str(request.path).begins_with("/avatars?username=alice"), "GET targets the account avatar endpoint")
	check(str((request.headers as Dictionary).get("authorization", "")) == "Bearer message-token",
		"first fetch uses the message token")
	check(await _wait(func(): return profile.user_texture != null and profile.agent_texture != null),
		"both avatar sides are loaded")
	check(_center(profile.user_texture) == _center(_texture(RED)), "user snapshot is shown")
	check(_center(profile.agent_texture) == _center(_texture(BLUE)), "agent snapshot is shown")
	check(sides.has("user") and sides.has("agent"), "avatar_changed reports both sides")
	var store: AvatarStore = profile.get("_store")
	check(store.get_revision() == "1", "revision is persisted")
	check(store.get_sync_token() == "sync-token", "sync token is persisted")
	var before_user: Texture2D = profile.user_texture
	fixture.state.sync_token = "renewed"
	profile.refresh()
	check(await _wait(func(): return fixture.count("GET") >= 2), "explicit refresh asks again")
	var second := fixture.last("GET")
	check(str((second.headers as Dictionary).get("if-none-match", "")) == "\"1\"",
		"refresh sends If-None-Match with the stored revision")
	check(str((second.headers as Dictionary).get("authorization", "")) == "Bearer sync-token",
		"later fetches use the sync token")
	check(await _wait(func(): return store.get_sync_token() == "renewed"),
		"304 response renews the sync token from X-Avatar-Token")
	check(profile.user_texture == before_user, "304 does not overwrite the local texture")
	await _stop_profile(profile)

func _check_put_and_reset(fixture: HttpFixture) -> void:
	fixture.requests.clear()
	fixture.state = {"revision": "10", "user": null, "agent": _data_uri(BLUE), "sync_token": "sync-token"}
	var profile: Variant = _profile(fixture)
	profile.start({"server": fixture.url(), "username": "alice", "message_token": "message-token"})
	await _wait(func(): return fixture.count("GET") >= 1)
	var image := _image(256, GREEN)
	var applied: Dictionary = profile.apply_image("user", image)
	check(bool(applied.ok), "user avatar applies locally before upload")
	check(profile.user_texture != null and _center(profile.user_texture) == _center(_texture(GREEN)),
		"local texture changes immediately")
	check(await _wait(func(): return fixture.count("PUT") >= 1), "saving user avatar uploads it")
	var put := fixture.last("PUT")
	check(str(put.path).begins_with("/avatars/user?username=alice"), "PUT targets the user side")
	var payload: Dictionary = put.json if put.json is Dictionary else {}
	check(payload.get("image") is String, "PUT body carries base64 image text")
	var uploaded: String = str(payload.get("image", ""))
	check(_uri_center(uploaded) == _center(_texture(GREEN)), "uploaded image is the locally cropped PNG")
	check(str(fixture.state.user) == uploaded, "server snapshot reflects the uploaded user avatar")
	var store: AvatarStore = profile.get("_store")
	check(await _wait(func(): return not store.has_pending("user")), "successful PUT clears the pending side")
	check(await _wait(func(): return store.get_revision() == str(fixture.state.revision)),
		"PUT response revision is persisted")
	var reset: Dictionary = profile.reset("user")
	check(bool(reset.ok), "reset applies locally before upload")
	check(profile.user_texture == null, "reset removes the local user texture")
	check(await _wait(func(): return fixture.count("PUT") >= 2), "reset uploads null")
	var null_put := fixture.last("PUT")
	var null_payload: Dictionary = null_put.json if null_put.json is Dictionary else {}
	check(null_payload.has("image") and null_payload.image == null, "reset PUT uses an explicit null image")
	check(await _wait(func(): return fixture.state.user == null), "server clears the user avatar")
	await _stop_profile(profile)

func _check_auth_and_redirect(fixture: HttpFixture) -> void:
	fixture.requests.clear()
	var api = AvatarApi.new(2.0)
	root.add_child(api)
	var session := {"server": fixture.url(), "username": "alice", "message_token": "message-token"}
	fixture.rejected_tokens = ["sync-token", "message-token"]
	var rejected: Dictionary = await api.fetch(session, "", "sync-token")
	check(str(rejected.code) == "AUTH_REJECTED", "401 is classified as AUTH_REJECTED")
	check(bool(rejected.get("clear_sync_token", false)), "rejected sync token is marked for clearing")
	check(fixture.count("GET") >= 2, "401 with sync token falls back to the message token once")
	fixture.rejected_tokens.clear()
	fixture.redirect = true
	var redirected: Dictionary = await api.fetch(
		{"server": fixture.url(), "username": "redirect", "message_token": "message-token"})
	check(str(redirected.code) == "INVALID_RESPONSE", "redirects are rejected instead of followed")
	fixture.redirect = false
	fixture.state.user = "not-base64!"
	var invalid: Dictionary = await api.fetch(session)
	check(str(invalid.code) == "INVALID_RESPONSE", "malformed base64 is an invalid response")
	fixture.state.user = null
	api.queue_free()
	await process_frame

func _check_retry_budget(fixture: HttpFixture) -> void:
	fixture.requests.clear()
	fixture.state = {"revision": "20", "user": null, "agent": null, "sync_token": "sync-token"}
	fixture.rejected_tokens.clear()
	fixture.offline = false
	fixture.hold_count = 0
	var profile: Variant = _profile(fixture)
	check(profile.retry_delays_ms == [10000, 30000, 120000], "default retry budget is 10/30/120 seconds")
	profile.retry_delays_ms = [30, 30, 30]
	fixture.offline = true
	profile.start({"server": fixture.url(), "username": "alice", "message_token": "message-token"})
	await _wait(func(): return fixture.count("GET") >= 1)
	check(profile.retry_timer.time_left <= 0.0, "pure pull failure does not start retry timer")
	profile.apply_image("user", _image(256, RED))
	var store: AvatarStore = profile.get("_store")
	check(store.has_pending("user"), "offline save stays in pending")
	check(not (store.pending_image("user") as String).is_empty(), "pending stores base64 image text")
	check(store.pending_updated_at("user") > 0, "pending stores an update timestamp")
	var before := fixture.count("PUT")
	check(await _wait(func(): return fixture.count("PUT") >= before + 4, 4000),
		"pending upload retries three times")
	check(profile.retry_timer.time_left <= 0.0, "retry budget is finite")
	check(store.has_pending("user"), "failed retries keep pending")
	fixture.offline = false
	profile.refresh()
	check(await _wait(func(): return not store.has_pending("user")), "explicit refresh flushes pending")
	check(str(fixture.state.user) != "null" and fixture.state.user != null, "pending upload reaches the server")
	await _stop_profile(profile)

## 服务端 422 拒收头像：待上传记录清除、不再重试，并通知头像面板；
## 服务端没有保存被拒的图片，本地头像（内存和磁盘）都要回到服务端仍在用的版本。
func _check_rejected_upload(fixture: HttpFixture) -> void:
	fixture.requests.clear()
	fixture.state = {"revision": "25", "user": _data_uri(BLUE), "agent": null, "sync_token": "sync-token"}
	fixture.rejected_tokens.clear()
	fixture.offline = false
	fixture.hold_count = 0
	fixture.reject_put = true
	var logger := RecordingLogger.new()
	var profile = AvatarProfile.new(AvatarStore.new(_root.path_join("rejected")), logger, AvatarApi.new(2.0))
	root.add_child(profile)
	profile.retry_delays_ms = [30, 30, 30]
	var rejected: Array[String] = []
	profile.upload_rejected.connect(func(side: String): rejected.append(side))
	profile.start({"server": fixture.url(), "username": "alice", "message_token": "message-token"})
	await _wait(func(): return fixture.count("GET") >= 1)
	var store: AvatarStore = profile.get("_store")
	check(await _wait(func(): return store.get_revision() == "25"), "rejection case starts from the server avatar")
	profile.apply_image("user", _image(256, RED))
	check(_center(profile.user_texture) == _center(_texture(RED)), "rejected image is shown locally before upload")
	check(await _wait(func(): return rejected == ["user"]), "422 upload notifies the avatar panel once")
	check(not store.has_pending("user"), "422 upload clears the pending side")
	check(await _wait(func(): return _center(profile.user_texture) == _center(_texture(BLUE))),
		"422 upload restores the server avatar in memory")
	check(_center(store.load_texture("user")) == _center(_texture(BLUE)), "422 upload restores the server avatar on disk")
	await create_timer(0.2).timeout
	check(fixture.count("PUT") == 1, "422 upload is not retried")
	check(profile.retry_timer.time_left <= 0.0, "422 upload starts no retry timer")
	var warned := logger.entries.filter(func(entry): return entry.fields.get("code") == "INVALID_IMAGE")
	check(warned.size() == 1 and warned[0].fields.get("level") == "WARN", "422 upload writes a WARN log")
	fixture.reject_put = false
	await _stop_profile(profile)

func _check_generation(fixture: HttpFixture) -> void:
	fixture.requests.clear()
	fixture.state = {"revision": "30", "user": _data_uri(RED), "agent": _data_uri(BLUE), "sync_token": "sync-token"}
	fixture.rejected_tokens.clear()
	fixture.offline = false
	fixture.hold_count = 1
	var profile: Variant = _profile(fixture)
	var colors: Array[String] = []
	profile.avatar_changed.connect(func(side: String, texture: Texture2D):
		if side == "user" and texture != null:
			colors.append(_center(texture)))
	profile.start({"server": fixture.url(), "username": "alice", "message_token": "message-token"})
	check(await _wait(func(): return fixture.count("GET") >= 1), "initial fetch is held by the fixture")
	profile.apply_image("user", _image(256, GREEN))
	fixture.state.user = _data_uri(BLUE)
	fixture.state.revision = "31"
	fixture.release()
	check(await _wait(func(): return fixture.count("PUT") >= 1), "new save is uploaded after the stale response")
	var store: AvatarStore = profile.get("_store")
	check(await _wait(func(): return not store.has_pending("user")), "upload completes")
	check(_center(profile.user_texture) == _center(_texture(GREEN)), "stale snapshot never overwrites the newer save")
	check(_uri_center(str(fixture.state.user)) == _center(_texture(GREEN)), "server receives the newer save")
	check(not colors.has(_center(_texture(BLUE))), "stale blue snapshot is not emitted")
	await _stop_profile(profile)

func _check_switch_isolation(first: HttpFixture, second: HttpFixture) -> void:
	first.requests.clear()
	second.requests.clear()
	first.state = {"revision": "40", "user": null, "agent": _data_uri(BLUE), "sync_token": "token-a"}
	second.state = {"revision": "50", "user": null, "agent": _data_uri(BLUE), "sync_token": "token-b"}
	first.rejected_tokens.clear()
	second.rejected_tokens.clear()
	first.offline = false
	second.offline = false
	var profile: Variant = _profile(first)
	profile.start({"server": first.url(), "username": "carol", "message_token": "message-token"})
	check(await _wait(func(): return first.count("GET") >= 1), "first server fetches before the save")
	var first_store: AvatarStore = profile.get("_store")
	check(await _wait(func(): return first_store.get_sync_token() == "token-a"),
		"first server adopts its sync token before the switch")
	first.offline = true
	profile.apply_image("user", _image(256, RED))
	check(first_store.has_pending("user"), "first server keeps an offline pending item")
	profile.stop()

	second.offline = false
	profile.start({"server": second.url(), "username": "carol", "message_token": "message-token"})
	var second_store: AvatarStore = profile.get("_store")
	check(second_store.has_pending("user"), "second server starts with the migrated user pending")
	# 快照先到也不能覆盖仍在待上传的一侧。
	profile._apply_snapshot({"user": _data_uri(BLUE), "agent": _data_uri(BLUE), "revision": "999"})
	check(profile.user_texture == null, "snapshot does not overwrite the pending user side")
	check(await _wait(func(): return second.count("PUT") >= 1), "second server uploads the migrated pending user")
	var second_put := second.last_side("PUT", "user")
	check(_uri_center(str((second_put.get("json", {}) as Dictionary).get("image", ""))) == _center(_texture(RED)),
		"second server receives the first server's user image")
	check(await _wait(func(): return second_store.pending_sides().is_empty()), "second server pending clears after upload")
	check(await _wait(func(): return second_store.get_sync_token() == "token-b"),
		"second server adopts its own sync token")
	check(_center(profile.agent_texture) == _center(_texture(BLUE)), "second server agent avatar is shown")
	check(_uri_center(str(second.state.user)) == _center(_texture(RED)), "second server stores the migrated user image")
	profile.stop()

	first.offline = false
	var before := first.count("PUT")
	profile.start({"server": first.url(), "username": "carol", "message_token": "message-token"})
	check(first_store.has_pending("user"), "returning to the first server repends the known user")
	check(await _wait(func(): return first.count("PUT") >= before + 1),
		"returning to the first server flushes its pending")
	check(await _wait(func(): return first_store.pending_sides().is_empty()), "first server pending clears after upload")
	var first_put := first.last_side("PUT", "user")
	check(str((first_put.get("headers", {}) as Dictionary).get("authorization", "")) == "Bearer token-a",
		"the first server keeps its own sync token")
	check(_uri_center(str(first.state.user)) == _center(_texture(RED)), "first server receives its own pending image")
	await _stop_profile(profile)


func _check_null_migration(first: HttpFixture, second: HttpFixture) -> void:
	first.requests.clear()
	second.requests.clear()
	first.state = {"revision": "60", "user": _data_uri(RED), "agent": _data_uri(BLUE), "sync_token": "token-a"}
	second.state = {"revision": "70", "user": _data_uri(RED), "agent": _data_uri(BLUE), "sync_token": "token-b"}
	first.rejected_tokens.clear()
	second.rejected_tokens.clear()
	first.offline = false
	second.offline = false
	var profile: Variant = _profile(first)
	profile.start({"server": first.url(), "username": "bob", "message_token": "message-token"})
	check(await _wait(func(): return first.count("GET") >= 1), "null fixture fetches the first snapshot")
	profile.reset("user")
	var first_store: AvatarStore = profile.get("_store")
	check(await _wait(func(): return not first_store.has_pending("user")), "reset null reaches the first server")
	check(first.state.user == null, "first server stores the explicit null")
	profile.stop()

	profile.start({"server": second.url(), "username": "bob", "message_token": "message-token"})
	var second_store: AvatarStore = profile.get("_store")
	check(second_store.has_pending("user") and second_store.pending_image("user") == null,
		"a synced null side migrates as an explicit null pending")
	check(await _wait(func(): return second.count("PUT") >= 1), "second server receives the migrated null")
	var null_put := second.last_side("PUT", "user")
	check((null_put.get("json", {}) as Dictionary).has("image")
			and (null_put.get("json", {}) as Dictionary).image == null,
		"migrated null is PUT as an explicit null image")
	check(await _wait(func(): return second.state.user == null), "second server clears the user avatar from the migrated null")
	check(await _wait(func(): return second_store.pending_sides().is_empty()), "null migration flushes every known side")
	await _stop_profile(profile)

func _profile(fixture: HttpFixture) -> Variant:
	var store = AvatarStore.new(_root)
	var profile = AvatarProfile.new(store, null, AvatarApi.new(2.0))
	root.add_child(profile)
	return profile

func _stop_profile(profile: Variant) -> void:
	profile.stop()
	await process_frame
	profile.queue_free()
	await process_frame

func _wait(predicate: Callable, timeout_ms: int = 3000) -> bool:
	var started := Time.get_ticks_msec()
	while Time.get_ticks_msec() - started < timeout_ms:
		if bool(predicate.call()):
			return true
		await process_frame
	return bool(predicate.call())

func _image(size: int, color: Color) -> Image:
	var image := Image.create(size, size, false, Image.FORMAT_RGBA8)
	image.fill(color)
	return image

func _png(width: int, height: int, color: Color) -> PackedByteArray:
	return _image(maxi(width, height), color).save_png_to_buffer()

func _texture(color: Color) -> Texture2D:
	return ImageTexture.create_from_image(_image(256, color))

func _data_uri(color: Color) -> String:
	return AvatarApi.encode_image(_png(256, 256, color))

func _center(texture: Texture2D) -> String:
	if texture == null:
		return ""
	var image := texture.get_image()
	if image == null:
		return ""
	return image.get_pixel(int(image.get_width() / 2), int(image.get_height() / 2)).to_html(false)

func _uri_center(uri: String) -> String:
	var image := Image.new()
	if image.load_png_from_buffer(AvatarApi.decode_image(uri)) != OK:
		return ""
	return image.get_pixel(int(image.get_width() / 2), int(image.get_height() / 2)).to_html(false)

func _finish() -> void:
	_remove(_root)
	await process_frame
	print("Avatar sync: ", "PASS" if failures.is_empty() else "FAIL")
	quit(0 if failures.is_empty() else 1)

func _remove(path: String) -> void:
	var directory := ProjectSettings.globalize_path(path)
	if not DirAccess.dir_exists_absolute(directory):
		return
	for folder in DirAccess.get_directories_at(directory):
		_remove_absolute(directory.path_join(folder))
	for file in DirAccess.get_files_at(directory):
		DirAccess.remove_absolute(directory.path_join(file))
	DirAccess.remove_absolute(directory)

func _remove_absolute(directory: String) -> void:
	for folder in DirAccess.get_directories_at(directory):
		_remove_absolute(directory.path_join(folder))
	for file in DirAccess.get_files_at(directory):
		DirAccess.remove_absolute(directory.path_join(file))
	DirAccess.remove_absolute(directory)
