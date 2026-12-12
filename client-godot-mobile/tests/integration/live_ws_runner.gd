extends SceneTree
## Bounded live integration for the Godot mobile chat.v1 client.
##
## The Python mock in ``scripts/mock_chat_server.py`` serves real HTTP and a
## real WebSocket on loopback. This runner drives the production HttpClient,
## HistoryApi, ChatSocket and ChatTimeline against it:
##
## * login identity is a username while history/state returns a stable UUID;
## * the synthetic history spans two pages and replays without duplicates;
## * the real WebSocketPeer handshake negotiates only ``negative_ack_v1``,
##   delivers ACK + user/agent ``message.committed`` frames, observes a
##   negative ACK, reconnects after a dropped socket and catches up the one
##   message committed while offline;
## * an invalid token ends in ``INVALID_TOKEN`` + CLOSED without reconnecting.
##
## Run through ``tests/integration/test_live_mock.py``; it sets MOCK_CHAT_*.

const ChatSocket = preload("res://src/network/chat_socket.gd")
const HistoryApi = preload("res://src/history/history_api.gd")
const AccountSession = preload("res://src/account/account_session.gd")
const ChatTimeline = preload("res://src/history/chat_timeline.gd")
const HttpClient = preload("res://src/network/http_client.gd")
const Defaults = preload("res://src/network/network_defaults.gd")

const PAGE_LIMIT := 30
const WAIT_TIMEOUT_MS := 20000
const RECONNECT_TIMEOUT_MS := 30000
const TOTAL_TIMEOUT_MS := 150000

var _address := ""
var _username := ""
var _login_token := ""
var _message_token := ""
var _character := ""
var _history_user_id := ""
var _checks := 0
var _failures: Array[String] = []
var _started := false
var _finished := false
var _started_at_ms := 0


func _process(_delta: float) -> bool:
	if not _started:
		_started = true
		_started_at_ms = Time.get_ticks_msec()
		_run()
	elif not _finished and Time.get_ticks_msec() - _started_at_ms > TOTAL_TIMEOUT_MS:
		_fail("实时集成总超时")
		_finish()
	return false


func _run() -> void:
	_read_environment()
	if _address.is_empty() or _username.is_empty() or _login_token.is_empty():
		_fail("缺少 MOCK_CHAT_* 环境变量")
		_finish()
		return
	print("LIVE_WS STEP history")
	var timeline: ChatTimeline = await _run_history()
	if not _failures.is_empty():
		_finish()
		return
	print("LIVE_WS STEP websocket")
	await _run_socket(timeline)
	if not _failures.is_empty():
		_finish()
		return
	print("LIVE_WS STEP auth_failure")
	await _run_auth_failure()
	_finish()


func _read_environment() -> void:
	_address = OS.get_environment("MOCK_CHAT_ADDRESS").strip_edges()
	_username = OS.get_environment("MOCK_CHAT_USERNAME").strip_edges()
	_login_token = OS.get_environment("MOCK_CHAT_LOGIN_TOKEN").strip_edges()
	_message_token = OS.get_environment("MOCK_CHAT_MESSAGE_TOKEN").strip_edges()
	_character = OS.get_environment("MOCK_CHAT_CHARACTER").strip_edges()


func _run_history() -> ChatTimeline:
	var http := HttpClient.new()
	root.add_child(http)
	var history := HistoryApi.new()
	history.setup(http)
	root.add_child(history)
	var session := AccountSession.new()
	var timeline := ChatTimeline.new()

	var state_result: Dictionary = await history.fetch_state(_address, _character, _message_token)
	if not _check(
		bool(state_result.get("ok", false)),
		"history/state 请求成功：%s" % str(state_result.get("detail", ""))
	):
		_cleanup_nodes([http, history])
		return null
	var state: Dictionary = state_result.get("data", {})
	var history_user := str(state.get("user_id", ""))
	_history_user_id = history_user
	_check(history_user != _username, "history/state 返回稳定 UUID，而不是登录用户名")
	_check(
		history_user.length() == 36 and history_user.contains("-"),
		"history user_id 形如 UUID：%s" % history_user
	)

	var repeated: Dictionary = await history.fetch_state(_address, _character, _message_token)
	var repeated_data: Dictionary = repeated.get("data", {})
	_check(
		bool(repeated.get("ok", false)) and str(repeated_data.get("user_id", "")) == history_user,
		"history UUID 在重复请求中保持稳定"
	)

	_check(
		session.apply_login(
			_address,
			_username,
			{
				"user_id": _username,
				"login_token": _login_token,
				"message_token": _message_token,
			}
		),
		"登录会话初始化"
	)
	_check(
		not HistoryApi.identity_matches(state, session.user_id, _character),
		"登录名与历史 UUID 不同，身份校验应先失败"
	)
	_check(session.adopt_history_identity(history_user), "会话采纳历史 UUID")
	_check(
		HistoryApi.identity_matches(state, session.user_id, _character),
		"采纳 UUID 后身份校验通过"
	)
	session.set_character(_character)

	timeline.reset(session.identity_key(), _character, "")
	var applied: Dictionary = timeline.apply_state(state)
	_check(bool(applied.get("ok", false)), "timeline 接受历史状态")
	var latest := timeline.latest_index()
	_check(latest >= PAGE_LIMIT + 1, "合成历史至少两页（latest=%d）" % latest)

	var first_page: Dictionary = await history.fetch_page(
		_address,
		_message_token,
		{
			"character_id": _character,
			"history_epoch": timeline.epoch(),
			"direction": "desc",
			"after_index": 0,
			"through_index": latest,
			"limit": PAGE_LIMIT,
		}
	)
	if not _check(
		bool(first_page.get("ok", false)),
		"首屏历史请求成功：%s" % str(first_page.get("detail", ""))
	):
		_cleanup_nodes([http, history])
		return null
	var first_data: Dictionary = first_page.get("data", {})
	var first_merged: Dictionary = timeline.merge_page(first_data)
	_check(bool(first_merged.get("ok", false)), "首屏历史合入 timeline")
	_check(
		int(first_merged.get("inserted", 0)) == mini(latest, PAGE_LIMIT),
		"首屏插入 %d 条（期望 %d）" % [
			int(first_merged.get("inserted", 0)), mini(latest, PAGE_LIMIT)
		]
	)
	_check(bool(first_data.get("has_more", false)), "首屏 has_more=true")
	var covered: Dictionary = first_data.get("covered_range", {})
	var older_boundary := int(covered.get("after_index", -1))
	_check(older_boundary >= 0, "首屏 covered_range.after_index 可用")

	var older_page: Dictionary = await history.fetch_page(
		_address,
		_message_token,
		{
			"character_id": _character,
			"history_epoch": timeline.epoch(),
			"direction": "desc",
			"after_index": 0,
			"through_index": older_boundary,
			"limit": PAGE_LIMIT,
		}
	)
	if not _check(
		bool(older_page.get("ok", false)),
		"旧页历史请求成功：%s" % str(older_page.get("detail", ""))
	):
		_cleanup_nodes([http, history])
		return null
	var older_data: Dictionary = older_page.get("data", {})
	var older_merged: Dictionary = timeline.merge_page(older_data)
	_check(
		int(older_merged.get("inserted", 0)) == int(older_data.get("items", []).size()),
		"旧页所有历史消息都插入"
	)
	_check(not bool(older_data.get("has_more", false)), "旧页 has_more=false 表示已到最早")
	_check(
		timeline.items().size() == latest,
		"两页覆盖全部 %d 条历史（实际 %d）" % [latest, timeline.items().size()]
	)
	_check(_indexes_contiguous(timeline.items(), latest), "历史索引连续且唯一 1..%d" % latest)

	var replay: Dictionary = timeline.merge_page(older_data)
	_check(
		int(replay.get("inserted", 0)) == 0 and timeline.items().size() == latest,
		"重放旧页不重复插入"
	)

	_cleanup_nodes([http, history])
	return timeline


func _run_socket(timeline: ChatTimeline) -> void:
	if timeline == null:
		_fail("历史时间线缺失，无法验证实时消息合并")
		return
	var http := HttpClient.new()
	root.add_child(http)
	var history := HistoryApi.new()
	history.setup(http)
	root.add_child(history)

	var socket := ChatSocket.new()
	root.add_child(socket)
	var ready_events: Array[Dictionary] = []
	var acks: Array[Dictionary] = []
	var committed: Array[Dictionary] = []
	var auth_failures: Array[Dictionary] = []
	socket.session_ready.connect(
		func(character_id: String, interaction_id: String) -> void:
			ready_events.append(
				{"character_id": character_id, "interaction_id": interaction_id}
			)
	)
	socket.ack_received.connect(
		func(client_msg_id: String, payload: Dictionary) -> void:
			acks.append({"id": client_msg_id, "payload": payload})
	)
	socket.protocol_event.connect(
		func(type: String, payload: Dictionary) -> void:
			if type == "message.committed":
				committed.append(payload)
	)
	socket.auth_failed.connect(
		func(code: String, _detail: String) -> void:
			auth_failures.append({"code": code})
	)

	socket.connect_with(_address, _username, _message_token, _character)
	var opened: bool = await _wait_until(
		func() -> bool: return socket.state == ChatSocket.State.READY, WAIT_TIMEOUT_MS
	)
	if not _check(opened, "真实 WebSocket 握手完成并进入 READY"):
		socket.disconnect_socket()
		_cleanup_nodes([socket, http, history])
		return
	_check(ready_events.size() == 1, "chat.ready 只触发一次会话就绪")
	if ready_events.size() == 1:
		_check(
			str(ready_events[0].get("character_id", "")) == _character,
			"chat.ready 返回预期角色"
		)
		_check(
			not str(ready_events[0].get("interaction_id", "")).is_empty(),
			"chat.ready 返回 interaction_id"
		)
	_check(auth_failures.is_empty(), "真实握手不应出现认证失败")

	var text := "真实 WebSocket：你好，洛天依！"
	var sent: Dictionary = socket.send_text(text)
	_check(bool(sent.get("ok", false)), "send_text 通过真实 WebSocket 发出")
	var sent_id := str(sent.get("client_msg_id", ""))
	var acked: bool = await _wait_until(
		func() -> bool: return not _find_ack(acks, sent_id).is_empty(), WAIT_TIMEOUT_MS
	)
	_check(acked, "服务端 server_ack 到达真实客户端")
	var ack_payload: Dictionary = {}
	if acked:
		ack_payload = _find_ack(acks, sent_id).get("payload", {})
	_check(bool(ack_payload.get("ok", false)), "ACK ok=true")
	_check(
		not str(ack_payload.get("message_uuid", "")).is_empty(),
		"ACK 携带服务端 message_uuid"
	)
	_check(int(ack_payload.get("index", 0)) > 0, "ACK 携带历史索引")

	var committed_ready: bool = await _wait_until(
		func() -> bool: return committed.size() >= 2, WAIT_TIMEOUT_MS
	)
	_check(committed_ready, "收到 user 与 agent 两条 message.committed")
	if committed_ready:
		var user_payload: Dictionary = committed[0]
		var agent_payload: Dictionary = committed[1]
		var user_item: Dictionary = user_payload.get("item", {})
		var agent_item: Dictionary = agent_payload.get("item", {})
		_check(
			str(user_payload.get("user_id", "")) == _history_user_id,
			"实时通知携带历史 UUID"
		)
		_check(
			str(user_item.get("uuid", "")) == str(ack_payload.get("message_uuid", "")),
			"用户 committed 与 ACK 使用同一 uuid"
		)
		_check(str(agent_item.get("source", "")) == "agent", "第二条 committed 来自 agent")
		_check(
			not str(agent_item.get("content", "")).is_empty()
			and str(agent_item.get("content", "")) != text,
			"agent 回复为合成内容"
		)

	var before_live := timeline.items().size()
	timeline.add_local_pending(sent_id, text)
	timeline.apply_ack(sent_id, ack_payload)
	for payload in committed:
		timeline.apply_notice(payload)
	_check(
		timeline.items().size() == before_live + 2,
		"本地回显与 agent 回复合入时间线（%d → %d）" % [
			before_live, timeline.items().size()
		]
	)
	var live_row := _find_row(timeline.items(), str(ack_payload.get("message_uuid", "")))
	_check(not live_row.is_empty(), "ACK 后的用户消息进入时间线")
	if not live_row.is_empty():
		_check(bool(live_row.get("pending", true)) == false, "用户消息不再处于发送中")

	var negative := socket.send_text("__mock_negative_ack__")
	_check(bool(negative.get("ok", false)), "negative ACK 探针消息已发出")
	var negative_id := str(negative.get("client_msg_id", ""))
	var negative_acked: bool = await _wait_until(
		func() -> bool: return not _find_ack(acks, negative_id).is_empty(), WAIT_TIMEOUT_MS
	)
	_check(negative_acked, "negative ACK 到达真实客户端")
	if negative_acked:
		var negative_payload: Dictionary = _find_ack(acks, negative_id).get("payload", {})
		_check(bool(negative_payload.get("ok", true)) == false, "negative ACK ok=false")
		_check(
			str(negative_payload.get("code", "")) == "RATE_LIMITED",
			"negative ACK 携带 RATE_LIMITED"
		)

	var peer: WebSocketPeer = socket._peer
	if not _check(peer != null, "断线前 WebSocketPeer 存在"):
		_cleanup_nodes([socket, http, history])
		return
	peer.close(1000, "live_test_drop")
	var reconnecting: bool = await _wait_until(
		func() -> bool: return socket.state == ChatSocket.State.RECONNECTING, 10000
	)
	_check(reconnecting, "真实断线后进入 RECONNECTING")
	var reconnected: bool = await _wait_until(
		func() -> bool: return socket.state == ChatSocket.State.READY, RECONNECT_TIMEOUT_MS
	)
	if not _check(reconnected, "真实 WebSocket 自动重连并重新 READY"):
		socket.disconnect_socket()
		_cleanup_nodes([socket, http, history])
		return
	_check(
		ready_events.size() == 2,
		"重连后 chat.ready 再次触发（实际 %d 次）" % ready_events.size()
	)

	var state_after: Dictionary = await history.fetch_state(
		_address, _character, _message_token
	)
	if not _check(
		bool(state_after.get("ok", false)),
		"重连后 history/state 请求成功：%s" % str(state_after.get("detail", ""))
	):
		socket.disconnect_socket()
		_cleanup_nodes([socket, http, history])
		return
	var latest_after := int(state_after.get("data", {}).get("latest_index", 0))
	_check(
		latest_after == int(ack_payload.get("index", 0)) + 2,
		"重连期间服务端追加了一条离线消息（latest %d → %d）" % [
			int(ack_payload.get("index", 0)), latest_after
		]
	)

	var catch_up: Dictionary = await history.fetch_page(
		_address,
		_message_token,
		{
			"character_id": _character,
			"history_epoch": timeline.epoch(),
			"direction": "asc",
			"after_index": timeline.latest_index(),
			"through_index": latest_after,
			"limit": Defaults.HISTORY_MAX_PAGE_SIZE,
		}
	)
	if not _check(
		bool(catch_up.get("ok", false)),
		"重连补取历史请求成功：%s" % str(catch_up.get("detail", ""))
	):
		socket.disconnect_socket()
		_cleanup_nodes([socket, http, history])
		return
	var catch_up_data: Dictionary = catch_up.get("data", {})
	var catch_up_merged: Dictionary = timeline.merge_page(catch_up_data)
	_check(
		int(catch_up_merged.get("inserted", 0)) == 1,
		"重连补取只插入离线那条消息"
	)
	_check(
		timeline.items().size() == latest_after,
		"补取后时间线共 %d 条（实际 %d）" % [latest_after, timeline.items().size()]
	)
	_check(timeline.latest_index() == latest_after, "补取后 latest_index 推进到服务端值")
	var offline_row := _find_row_by_index(timeline.items(), latest_after)
	_check(not offline_row.is_empty(), "离线消息进入时间线")
	if not offline_row.is_empty():
		_check(str(offline_row.get("source", "")) == "agent", "离线消息来自 agent")
	var catch_up_replay: Dictionary = timeline.merge_page(catch_up_data)
	_check(
		int(catch_up_replay.get("inserted", 0)) == 0
		and timeline.items().size() == latest_after,
		"重放补取页不重复插入"
	)

	socket.disconnect_socket()
	_cleanup_nodes([socket, http, history])


func _run_auth_failure() -> void:
	var socket := ChatSocket.new()
	root.add_child(socket)
	var auth_failures: Array[Dictionary] = []
	socket.auth_failed.connect(
		func(code: String, _detail: String) -> void:
			auth_failures.append({"code": code})
	)
	socket.connect_with(_address, _username, "invalid-message-token", _character)
	var closed: bool = await _wait_until(
		func() -> bool: return socket.state == ChatSocket.State.CLOSED, WAIT_TIMEOUT_MS
	)
	_check(closed, "错误 token 的连接以 CLOSED 结束")
	# Either the auth_error payload is drained while the socket is open
	# (INVALID_TOKEN) or the permanent 1008 close wins the race (AUTH_REJECTED);
	# both are permanent auth failures, never a reconnect.
	_check(
		auth_failures.size() == 1
		and str(auth_failures[0].get("code", "")) in ["INVALID_TOKEN", "AUTH_REJECTED"],
		"auth_failed 报告永久认证失败（实际 %s）"
		% (str(auth_failures[0].get("code", "")) if auth_failures.size() == 1 else "none")
	)
	_check(socket.reconnect_attempt() == 0, "认证被拒绝后不进入重连")
	socket.disconnect_socket()
	_cleanup_nodes([socket])


func _check(condition: bool, message: String) -> bool:
	_checks += 1
	if not condition:
		_failures.append(message)
	return condition


func _fail(message: String) -> void:
	_check(false, message)


func _wait_until(condition: Callable, timeout_ms: int) -> bool:
	var deadline := Time.get_ticks_msec() + timeout_ms
	while Time.get_ticks_msec() < deadline:
		if bool(condition.call()):
			return true
		await Engine.get_main_loop().process_frame
	return bool(condition.call())


func _find_ack(acks: Array[Dictionary], client_msg_id: String) -> Dictionary:
	for entry in acks:
		if str(entry.get("id", "")) == client_msg_id:
			return entry
	return {}


func _find_row(rows: Array[Dictionary], message_uuid: String) -> Dictionary:
	if message_uuid.is_empty():
		return {}
	for row in rows:
		if str(row.get("uuid", "")) == message_uuid:
			return row
	return {}


func _find_row_by_index(rows: Array[Dictionary], index: int) -> Dictionary:
	for row in rows:
		if int(row.get("index", 0)) == index:
			return row
	return {}


func _indexes_contiguous(rows: Array[Dictionary], latest: int) -> bool:
	if rows.size() != latest:
		return false
	for position in range(rows.size()):
		if int(rows[position].get("index", 0)) != position + 1:
			return false
	return true


func _cleanup_nodes(nodes: Array) -> void:
	for node in nodes:
		if is_instance_valid(node):
			node.queue_free()


func _finish() -> void:
	if _finished:
		return
	_finished = true
	if _failures.is_empty():
		print("LIVE_WS PASS (%d checks)" % _checks)
		quit(0)
		return
	print("LIVE_WS FAIL (%d checks, %d failures)" % [_checks, _failures.size()])
	for failure in _failures:
		printerr("LIVE_WS FAILURE: " + failure)
	quit(1)
