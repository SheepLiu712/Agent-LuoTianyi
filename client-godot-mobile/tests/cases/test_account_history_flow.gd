extends "res://tests/support/test_case.gd"
## End-to-end client flow against a loopback HTTP fixture: public key, login,
## history state and one history page. Passwords and tokens are injected or
## captured in memory only.

const Fixtures = preload("res://tests/support/test_fixtures.gd")
const HttpClient = preload("res://src/network/http_client.gd")
const AccountApi = preload("res://src/account/account_api.gd")
const AccountSession = preload("res://src/account/account_session.gd")
const HistoryApi = preload("res://src/history/history_api.gd")
const ChatSocket = preload("res://src/network/chat_socket.gd")
const ChatTimeline = preload("res://src/history/chat_timeline.gd")
const MobileApp = preload("res://src/ui/mobile_app.gd")
const MockHttpServer = preload("res://tests/support/mock_http_server.gd")

const FAKE_CIPHERTEXT := "CQgH"
const HISTORY_USER_ID := "uuid-alice"


class CancelDriver:
	extends RefCounted

	var result := {}
	var completed := false

	func execute(client: Node, address: String) -> void:
		result = await client.request_json(address, "/slow", HTTPClient.METHOD_GET)
		completed = true


class SyncDriver:
	extends RefCounted

	var completed := false

	func execute(app: Node) -> void:
		await app._sync_history()
		completed = true


class FakeEncryptor:
	extends RefCounted

	var calls := 0
	var last_pem := ""

	func encrypt_password(pem: String, _password: String) -> Dictionary:
		calls += 1
		last_pem = pem
		return {
			"ok": true,
			"code": "",
			"detail": "",
			"data": PackedByteArray([9, 8, 7]),
		}


var _requests: Array[Dictionary] = []


func case_name() -> String:
	return "account_history_flow"


func run() -> void:
	var fixture: Variant = Fixtures.load_json("auth.json")
	if not (fixture is Dictionary):
		check(false, "auth.json fixture missing")
		return
	var pem := str(fixture.get("public_key_pem", ""))

	var root: Node = Engine.get_main_loop().root
	var server := MockHttpServer.new()
	root.add_child(server)
	check(server.start(), "mock server listens")
	if server.port == 0:
		return
	var address := "http://127.0.0.1:%d" % server.port
	server.handler = _handle_request

	var http := HttpClient.new()
	var account_api := AccountApi.new()
	var history_api := HistoryApi.new()
	root.add_child(http)
	root.add_child(account_api)
	root.add_child(history_api)
	history_api.setup(http)
	var encryptor := FakeEncryptor.new()
	account_api.setup(http, encryptor)

	var login: Dictionary = await account_api.login(address, "alice", "secret-password")
	var state: Dictionary = await history_api.fetch_state(address, "character-a", "message-token")
	var page: Dictionary = await history_api.fetch_page(
		address, "message-token", {
			"character_id": "character-a",
			"history_epoch": "epoch-1",
			"after_index": 0,
			"through_index": 3,
			"direction": "desc",
			"limit": 30,
		}
	)
	var deadline := Time.get_ticks_msec() + 8000
	while server.requests.size() < 4 and Time.get_ticks_msec() < deadline:
		await Engine.get_main_loop().process_frame
	var served := server.requests.size() >= 4

	check(served, "mock server answered four requests")
	check(bool(login.get("ok", false)), "login succeeds")
	check(
		str((login.get("data", {}) as Dictionary).get("message_token", ""))
		== "message-token",
		"login returns the message token"
	)
	check(bool(state.get("ok", false)), "history state succeeds")
	check(bool(page.get("ok", false)), "history page succeeds")
	check(encryptor.calls == 1, "password encrypted exactly once")
	check(encryptor.last_pem == pem, "encryptor receives the server key")

	var state_data: Dictionary = state.get("data", {})
	check(
		not HistoryApi.identity_matches(state_data, "alice", "character-a"),
		"the login name alone is not the history identity"
	)
	var session := AccountSession.new()
	check(
		session.apply_login(address, "alice", login.get("data", {})),
		"session accepts the login response"
	)
	equal(session.user_id, "alice", "login user_id is the account name")
	check(
		session.adopt_history_identity(str(state_data.get("user_id", ""))),
		"session adopts the history UUID"
	)
	equal(session.user_id, HISTORY_USER_ID, "stable identity replaces the login name")
	check(
		not session.adopt_history_identity("other-uuid"),
		"a later different history identity is rejected"
	)
	equal(session.user_id, HISTORY_USER_ID, "rejected identity does not overwrite the session")
	session.set_character("character-a")
	check(
		HistoryApi.identity_matches(state_data, session.user_id, "character-a"),
		"state matches after adopting the stable identity"
	)
	var mobile := MobileApp.new()
	var mobile_session := AccountSession.new()
	check(
		mobile_session.apply_login(address, "alice", login.get("data", {})),
		"mobile session accepts the login response"
	)
	mobile_session.set_character("character-a")
	mobile._session = mobile_session
	mobile._timeline = ChatTimeline.new()
	mobile._timeline.reset(mobile_session.identity_key(), "character-a", "epoch-1")
	check(
		mobile._adopt_history_identity(state_data, "character-a"),
		"mobile app adopts the state identity before timeline binding"
	)
	equal(mobile._session.user_id, HISTORY_USER_ID, "mobile session uses the stable UUID")
	equal(
		mobile._identity,
		mobile_session.identity_key(),
		"timeline identity uses the resolved account UUID"
	)
	check(
		not mobile._adopt_history_identity({"user_id": "other-uuid"}, "character-a"),
		"mobile controller rejects a later identity mismatch"
	)
	var stale := MobileApp.new()
	stale._session = mobile_session
	stale._timeline = ChatTimeline.new()
	stale._syncing_history = true
	stale._apply_history_state(state_data, "character-a", mobile_session.generation - 1)
	check(stale._timeline.items().is_empty(), "a stale generation cannot write history")
	stale.free()
	mobile.free()
	var timeline := ChatTimeline.new()
	timeline.reset(session.identity_key(), "character-a", "epoch-1")
	check(bool(timeline.apply_state(state_data).get("ok", false)), "timeline accepts state")
	var merged: Dictionary = timeline.merge_page(page.get("data", {}))
	check(bool(merged.get("ok", false)), "timeline accepts the page")
	check(timeline.latest_index() == 2, "timeline tracks the newest item")
	check(timeline.items().size() == 2, "timeline stores both items")

	var paths: Array[String] = []
	for request in _requests:
		paths.append(str(request.get("path", "")))
	check(
		paths == [
			"/auth/public_key",
			"/auth/login",
			"/history/state?character_id=character-a",
			"/history?protocol_version=2&character_id=character-a"
			+ "&history_epoch=epoch-1&after_index=0&limit=30"
			+ "&direction=desc&through_index=3",
		],
		"client calls the documented endpoints in order"
	)
	for index in range(2, _requests.size()):
		var headers: Dictionary = _requests[index].get("headers", {})
		equal(
			str(headers.get("authorization", "")),
			"Bearer message-token",
			"history requests use the message token"
		)

	var app := MobileApp.new()
	var app_session := AccountSession.new()
	check(
		app_session.apply_login(address, "alice", login.get("data", {})),
		"runtime flow logs in with a username"
	)
	app_session.set_character("character-a")
	var app_timeline := ChatTimeline.new()
	app_timeline.reset(app_session.identity_key(), "character-a", "epoch-1")
	var app_socket := ChatSocket.new()
	app_socket._set_state(ChatSocket.State.READY)
	app._session = app_session
	app._history_api = history_api
	app._socket = app_socket
	app._timeline = app_timeline
	var sync_driver := SyncDriver.new()
	sync_driver.execute(app)
	var sync_deadline := Time.get_ticks_msec() + 5000
	while not sync_driver.completed and Time.get_ticks_msec() < sync_deadline:
		await Engine.get_main_loop().process_frame
	check(sync_driver.completed, "runtime sync completes over loopback HTTP")
	equal(app._session.user_id, HISTORY_USER_ID, "runtime session stores the UUID")
	equal(app._identity, app_session.identity_key(), "runtime timeline binds the UUID")
	check(app._timeline.items().size() == 2, "runtime sync renders the history page")
	app_socket.free()
	app.free()

	var catchup_timeline := ChatTimeline.new()
	catchup_timeline.reset(app_session.identity_key(), "character-a", "epoch-1")
	var first_item: Dictionary = page.get("data", {}).get("items", [])[0]
	check(
		bool(
			catchup_timeline.merge_page(
				{
					"history_epoch": "epoch-1",
					"items": [first_item],
					"covered_range": {"after_index": 0, "through_index": 1},
					"has_more": false,
				}
			).get("ok", false)
		),
		"preload one item for a real catch-up"
	)
	var catchup_app := MobileApp.new()
	var catchup_session := AccountSession.new()
	catchup_session.apply_login(address, "alice", login.get("data", {}))
	catchup_session.set_character("character-a")
	var catchup_socket := ChatSocket.new()
	catchup_socket._set_state(ChatSocket.State.READY)
	catchup_app._session = catchup_session
	catchup_app._history_api = history_api
	catchup_app._socket = catchup_socket
	catchup_app._timeline = catchup_timeline
	var catchup_driver := SyncDriver.new()
	catchup_driver.execute(catchup_app)
	var catchup_deadline := Time.get_ticks_msec() + 5000
	while not catchup_driver.completed and Time.get_ticks_msec() < catchup_deadline:
		await Engine.get_main_loop().process_frame
	check(catchup_driver.completed, "runtime catch-up completes over loopback HTTP")
	equal(catchup_app._timeline.items().size(), 2, "catch-up merges only missing items")
	var stable_count := 0
	for item in catchup_app._timeline.items():
		if str(item.get("uuid", "")) == "stable-1":
			stable_count += 1
	equal(stable_count, 1, "duplicate stable identity is not rendered twice")
	catchup_socket.free()
	catchup_app.free()

	account_api.queue_free()
	history_api.queue_free()
	http.queue_free()
	server.stop()
	server.queue_free()
	await Engine.get_main_loop().process_frame

	var cancel_server := MockHttpServer.new()
	root.add_child(cancel_server)
	check(cancel_server.start(), "cancel mock server listens")
	if cancel_server.port == 0:
		return
	cancel_server.response_delay_ms = 200
	cancel_server.handler = _handle_request
	var cancel_address := "http://127.0.0.1:%d" % cancel_server.port
	var cancel_client := HttpClient.new()
	root.add_child(cancel_client)
	var driver := CancelDriver.new()
	driver.execute(cancel_client, cancel_address)
	var cancel_deadline := Time.get_ticks_msec() + 2000
	while cancel_server.requests.is_empty() and Time.get_ticks_msec() < cancel_deadline:
		await Engine.get_main_loop().process_frame
	check(not cancel_server.requests.is_empty(), "slow request reaches the server")
	var cancel_at := Time.get_ticks_msec()
	cancel_client.cancel()
	check(not cancel_client.is_busy(), "cancel releases the busy slot")
	cancel_deadline = Time.get_ticks_msec() + 2000
	while not driver.completed and Time.get_ticks_msec() < cancel_deadline:
		await Engine.get_main_loop().process_frame
	check(driver.completed, "cancelled caller is woken without waiting for the response")
	check(
		Time.get_ticks_msec() - cancel_at < 500,
		"cancel wakes the awaiting caller promptly"
	)
	equal(str(driver.result.get("code", "")), "CANCELLED", "cancel returns CANCELLED")

	var overlapping := CancelDriver.new()
	overlapping.execute(cancel_client, cancel_address)
	var overlap_deadline := Time.get_ticks_msec() + 2000
	while not overlapping.completed and Time.get_ticks_msec() < overlap_deadline:
		await Engine.get_main_loop().process_frame
	check(overlapping.completed, "new request completes after cancel")
	check(
		bool(overlapping.result.get("ok", false)),
		"stale completion cannot clear the new request"
	)
	var next: Dictionary = await cancel_client.request_json(
		cancel_address, "/auth/public_key", HTTPClient.METHOD_GET
	)
	check(bool(next.get("ok", false)), "a new request starts after cancel")
	cancel_client.queue_free()
	cancel_server.stop()
	cancel_server.queue_free()
	await Engine.get_main_loop().process_frame


func _handle_request(request: Dictionary) -> Dictionary:
	_requests.append(request)
	var path := str(request.get("path", ""))
	if path == "/slow":
		return {"status": 200, "body": JSON.stringify({"slow": true})}
	if path == "/auth/public_key":
		var fixture: Dictionary = Fixtures.load_json("auth.json")
		return {
			"status": 200,
			"body": JSON.stringify({"public_key": str(fixture.get("public_key_pem", ""))}),
		}
	if path == "/auth/login":
		var body: Variant = JSON.parse_string(str(request.get("body", "")))
		if not (body is Dictionary):
			return {"status": 400, "body": JSON.stringify({"detail": "bad json"})}
		check(str(body.get("username", "")) == "alice", "login sends the username")
		equal(
			str(body.get("password", "")),
			FAKE_CIPHERTEXT,
			"login sends the base64 ciphertext"
		)
		return {
			"status": 200,
			"body": JSON.stringify(
				{
					"user_id": "alice",
					"login_token": "login-token",
					"message_token": "message-token",
				}
			),
		}
	if path.begins_with("/history"):
		return _history_response(path)
	return {"status": 404, "body": JSON.stringify({"detail": "not found"})}


func _history_response(path: String) -> Dictionary:
	if path.begins_with("/history/state"):
		return {
			"status": 200,
			"body": JSON.stringify(
				{
					"user_id": HISTORY_USER_ID,
					"character_id": "character-a",
					"history_epoch": "epoch-1",
					"latest_index": 2,
					"has_more": false,
				}
			),
		}
	if path.begins_with("/history?"):
		return {
			"status": 200,
			"body": JSON.stringify(
				{
					"history_epoch": "epoch-1",
					"snapshot_latest_index": 2,
					"items": [
						{
							"user_id": HISTORY_USER_ID,
							"character_id": "character-a",
							"history_epoch": "epoch-1",
							"index": 1,
							"uuid": "stable-1",
							"type": "text",
							"source": "agent",
							"content": "第一页",
							"timestamp": "2026-12-13T00:00:00Z",
						},
						{
							"user_id": HISTORY_USER_ID,
							"character_id": "character-a",
							"history_epoch": "epoch-1",
							"index": 2,
							"uuid": "stable-2",
							"type": "text",
							"source": "user",
							"content": "第二页",
							"timestamp": "2026-12-13T00:00:01Z",
						},
					],
					"covered_range": {"after_index": 0, "through_index": 2},
					"has_more": false,
					"next_boundary": 0,
				}
			),
		}
	return {"status": 404, "body": JSON.stringify({"detail": "not found"})}
