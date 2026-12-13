extends Node
## Android chat MVP controller. Binds the designer-owned scenes at runtime,
## owns the in-memory session and timeline, and never persists credentials.
##
## Node contract (all `unique_name_in_owner`, resolved with find_child):
##   MobileRoot/LoginView: ServerField, UsernameField, PasswordField,
##     LoginButton, LoginStatusLabel, LoginErrorLabel
##   MobileRoot/ChatView: ConnectionStatusLabel, ExitButton, HistoryBar,
##     LoadOlderButton, MessageScroll, MessageList, EmptyState,
##     ComposerStatusBar, ComposerStatusLabel, MessageInput, SendButton
## Scenes are never edited here; missing nodes only disable the related widget.

const AccountApi = preload("res://src/account/account_api.gd")
const AccountSession = preload("res://src/account/account_session.gd")
const ChatSocket = preload("res://src/network/chat_socket.gd")
const ChatTimeline = preload("res://src/history/chat_timeline.gd")
const Defaults = preload("res://src/network/network_defaults.gd")
const HistoryApi = preload("res://src/history/history_api.gd")
const HttpClient = preload("res://src/network/http_client.gd")
const ServerAddress = preload("res://src/config/server_address.gd")
const SettingsStore = preload("res://src/config/settings_store.gd")

const BUBBLE_SCENE := preload("res://scenes/components/message_bubble.tscn")
const DEFAULT_LOGIN_STATUS := "填写服务器地址、用户名和密码后登录"

var _http: Node
var _account_api: Node
var _history_api: Node
var _socket: ChatSocket
var _session := AccountSession.new()
var _timeline := ChatTimeline.new()

var _login_view: Control
var _chat_view: Control
var _safe_area: Control
var _server_field: LineEdit
var _username_field: LineEdit
var _password_field: LineEdit
var _login_button: Button
var _login_status: Label
var _login_error: Label
var _connection_status: Label
var _exit_button: Button
var _history_bar: Control
var _load_older_button: Button
var _message_scroll: ScrollContainer
var _last_scroll_value := 0.0
var _suppress_scroll_events := false
var _message_list: VBoxContainer
var _empty_state: Control
var _composer_status_bar: Control
var _composer_status: Label
var _message_input: TextEdit
var _send_button: Button

var _identity := ""
var _history_epoch := ""
var _has_more_older := false
var _initial_history_loaded := false
var _syncing_history := false
var _login_busy := false
var _flow_generation := 0


func _ready() -> void:
	_http = HttpClient.new()
	_account_api = AccountApi.new()
	_history_api = HistoryApi.new()
	_socket = ChatSocket.new()
	add_child(_http)
	add_child(_account_api)
	add_child(_history_api)
	add_child(_socket)
	_account_api.setup(_http)
	_history_api.setup(_http)
	_socket.session_ready.connect(_on_socket_ready)
	_socket.state_changed.connect(_on_socket_state_changed)
	_socket.auth_failed.connect(_on_socket_auth_failed)
	_socket.ack_received.connect(_on_ack_received)
	_socket.send_failed.connect(_on_send_failed)
	_socket.protocol_event.connect(_on_protocol_event)
	_bind_when_scene_ready()


func _bind_when_scene_ready() -> void:
	for _attempt in range(10):
		var root := get_tree().current_scene
		if root != null and root.find_child("LoginView", true, false) != null:
			_bind_scene(root)
			return
		await get_tree().process_frame
	push_warning("MobileApp: current scene does not contain LoginView")


func _bind_scene(root: Node) -> void:
	_login_view = root.find_child("LoginView", true, false) as Control
	_chat_view = root.find_child("ChatView", true, false) as Control
	_safe_area = root.find_child("SafeArea", true, false) as Control
	var viewport := root.get_viewport()
	if viewport != null:
		viewport.size_changed.connect(_on_viewport_size_changed)
	_update_safe_area()
	if _login_view != null:
		_bind_login_view()
	if _chat_view != null:
		_bind_chat_view()
		_chat_view.visible = false
	var saved_server := SettingsStore.load_server_url()
	if _server_field != null and not saved_server.is_empty():
		_server_field.text = saved_server
	_show_login()


func _notification(what: int) -> void:
	if what == NOTIFICATION_WM_GO_BACK_REQUEST:
		_handle_back_request()
	elif what == NOTIFICATION_WM_SIZE_CHANGED:
		_on_viewport_size_changed()
	elif what == NOTIFICATION_APPLICATION_FOCUS_IN:
		_update_safe_area()


func _handle_back_request() -> void:
	# Android delivers back to the activity; if a text field owns focus, the
	# first back closes the IME instead of quitting or ending the session.
	if _dismiss_focused_keyboard():
		return
	if _chat_view != null and _chat_view.visible:
		_force_logout("已退出当前会话")
		return
	if _login_busy:
		_flow_generation += 1
		if _http != null:
			_http.cancel()
	get_tree().quit()


func _dismiss_focused_keyboard() -> bool:
	if not OS.has_feature("android"):
		return false
	var focused := get_viewport().gui_get_focus_owner()
	if focused is LineEdit or focused is TextEdit:
		focused.release_focus()
		DisplayServer.virtual_keyboard_hide()
		return true
	return false


func _on_viewport_size_changed() -> void:
	_update_safe_area()
	if _message_input != null and _message_input.has_focus():
		call_deferred("_scroll_to_bottom")


## The designer owns the scene; this only applies Android display cutout and
## system-bar insets to the existing SafeArea MarginContainer. Desktop runs use
## zero margins because the window is a regular resizable surface.
func _update_safe_area() -> void:
	if _safe_area == null:
		return
	if OS.get_name() != "Android":
		_set_safe_margins(0, 0, 0, 0)
		return
	var screen := DisplayServer.screen_get_size()
	var safe := DisplayServer.get_display_safe_area()
	if screen.x <= 0 or screen.y <= 0 or safe.size.x <= 0 or safe.size.y <= 0:
		return
	var viewport := _safe_area.get_viewport_rect().size
	if viewport.x <= 0.0 or viewport.y <= 0.0:
		return
	var scale := Vector2(viewport.x / float(screen.x), viewport.y / float(screen.y))
	var left := maxi(int(round(float(safe.position.x) * scale.x)), 0)
	var top := maxi(int(round(float(safe.position.y) * scale.y)), 0)
	var right := maxi(int(round(float(screen.x - safe.end.x) * scale.x)), 0)
	var bottom := maxi(int(round(float(screen.y - safe.end.y) * scale.y)), 0)
	var ime_bottom := _ime_bottom_inset(
		DisplayServer.virtual_keyboard_get_height(),
		screen.y,
		DisplayServer.window_get_size().y,
		viewport.y
	)
	bottom = maxi(bottom, ime_bottom)
	left = mini(left, int(viewport.x * 0.5))
	top = mini(top, int(viewport.y * 0.5))
	right = mini(right, int(viewport.x * 0.5))
	bottom = mini(bottom, int(viewport.y * 0.5))
	_set_safe_margins(left, top, right, bottom)


## With adjustResize the window already shrinks below the IME; only add a bottom
## inset when the keyboard is visible but the window still spans the full height.
static func _ime_bottom_inset(
	keyboard_height: int, screen_height: int, window_height: int, viewport_height: float
) -> int:
	if keyboard_height <= 0 or screen_height <= 0 or window_height < screen_height - 1:
		return 0
	return int(round(float(keyboard_height) * viewport_height / float(screen_height)))


func _set_safe_margins(left: int, top: int, right: int, bottom: int) -> void:
	_safe_area.add_theme_constant_override("margin_left", left)
	_safe_area.add_theme_constant_override("margin_top", top)
	_safe_area.add_theme_constant_override("margin_right", right)
	_safe_area.add_theme_constant_override("margin_bottom", bottom)


func _bind_login_view() -> void:
	_server_field = _login_view.find_child("ServerField", true, false) as LineEdit
	_username_field = _login_view.find_child("UsernameField", true, false) as LineEdit
	_password_field = _login_view.find_child("PasswordField", true, false) as LineEdit
	_login_button = _login_view.find_child("LoginButton", true, false) as Button
	_login_status = _login_view.find_child("LoginStatusLabel", true, false) as Label
	_login_error = _login_view.find_child("LoginErrorLabel", true, false) as Label
	if _server_field == null or _username_field == null or _password_field == null:
		push_warning("MobileApp: login fields missing from LoginView")
		return
	_server_field.placeholder_text = "https://"
	_server_field.focus_exited.connect(_persist_server_address)
	_server_field.text_submitted.connect(func(_text: String) -> void: _persist_server_address())
	if _login_button != null:
		_login_button.pressed.connect(_on_login_pressed)
	if _password_field != null:
		_password_field.text_submitted.connect(func(_text: String) -> void: _on_login_pressed())
	if _username_field != null:
		_username_field.text_submitted.connect(func(_text: String) -> void: _on_login_pressed())
	_set_login_error("")


func _bind_chat_view() -> void:
	_connection_status = _chat_view.find_child("ConnectionStatusLabel", true, false) as Label
	_exit_button = _chat_view.find_child("ExitButton", true, false) as Button
	_history_bar = _chat_view.find_child("HistoryBar", true, false) as Control
	_load_older_button = _chat_view.find_child("LoadOlderButton", true, false) as Button
	_message_scroll = _chat_view.find_child("MessageScroll", true, false) as ScrollContainer
	_message_list = _chat_view.find_child("MessageList", true, false) as VBoxContainer
	_empty_state = _chat_view.find_child("EmptyState", true, false) as Control
	_composer_status_bar = _chat_view.find_child("ComposerStatusBar", true, false) as Control
	_composer_status = _chat_view.find_child("ComposerStatusLabel", true, false) as Label
	_message_input = _chat_view.find_child("MessageInput", true, false) as TextEdit
	_send_button = _chat_view.find_child("SendButton", true, false) as Button
	if _exit_button != null:
		_exit_button.pressed.connect(_on_logout_pressed)
	if _send_button != null:
		_send_button.pressed.connect(_on_send_pressed)
	if _message_input != null:
		_message_input.focus_entered.connect(_on_message_input_focused)
		_message_input.focus_exited.connect(_on_message_input_focus_exited)
	if _load_older_button != null:
		_load_older_button.pressed.connect(_on_load_older_pressed)
	if _message_scroll != null:
		var scroll_bar := _message_scroll.get_v_scroll_bar()
		if not scroll_bar.value_changed.is_connected(_on_scroll_value_changed):
			scroll_bar.value_changed.connect(_on_scroll_value_changed)
	if _history_bar != null:
		_history_bar.visible = false
	_show_composer_error("")
	_update_connection_status(ChatSocket.State.IDLE)


# --- Login -----------------------------------------------------------------


func _on_login_pressed() -> void:
	if (
		_login_busy
		or _server_field == null
		or _username_field == null
		or _password_field == null
		or _login_button == null
	):
		return
	var form := _read_login_form()
	var error := str(form.get("error", ""))
	if not error.is_empty():
		_set_login_error(error)
		return
	var address := str(form.get("address", ""))
	var username := str(form.get("username", ""))
	var password := str(form.get("password", ""))
	# Save the validated address before authentication so a bad credential or a
	# later network error does not discard the user's configured endpoint.
	SettingsStore.save_server_url(address)
	_set_login_error("")
	_set_login_busy(true)
	_flow_generation += 1
	var generation := _flow_generation
	var result: Dictionary = await _account_api.login(address, username, password)
	_password_field.text = ""
	if generation != _flow_generation:
		return
	_set_login_busy(false)
	if not bool(result.get("ok", false)):
		_set_login_error(_message_for(result))
		return
	if not _session.apply_login(address, username, result.get("data", {})):
		_set_login_error("登录响应缺少必要字段")
		return
	_login_status.text = "登录成功，正在进入…"
	_start_chat()


## Persists only a normalized, allowed address; invalid drafts stay in the field
## so the user can keep editing without an error on every focus change.
func _persist_server_address() -> void:
	if _server_field == null:
		return
	var address := ServerAddress.normalize(_server_field.text)
	if address.is_empty():
		SettingsStore.clear_server_url()
		return
	if not ServerAddress.allows_insecure(address):
		return
	var result := SettingsStore.save_server_url(address)
	if bool(result.get("ok", false)) and _server_field.text != address:
		_server_field.text = address


func _read_login_form() -> Dictionary:
	var address := ServerAddress.normalize(_server_field.text)
	if address.is_empty():
		return {"error": "服务器地址格式无效"}
	if not ServerAddress.allows_insecure(address):
		return {"error": "服务器必须使用 HTTPS（本机调试地址除外）"}
	var username := _username_field.text.strip_edges()
	if username.is_empty():
		return {"error": "请输入用户名"}
	var password := _password_field.text
	if password.is_empty():
		return {"error": "请输入密码"}
	return {"error": "", "address": address, "username": username, "password": password}


func _set_login_busy(busy: bool) -> void:
	_login_busy = busy
	if _login_button != null:
		_login_button.disabled = busy
	if _server_field != null:
		_server_field.editable = not busy
	if _username_field != null:
		_username_field.editable = not busy
	if _password_field != null:
		_password_field.editable = not busy
	if _login_status != null:
		_login_status.text = "正在登录…" if busy else DEFAULT_LOGIN_STATUS


func _set_login_error(message: String) -> void:
	if _login_error != null:
		_login_error.text = message
		_login_error.visible = not message.is_empty()
	if not message.is_empty() and _login_status != null:
		_login_status.text = "登录失败"


func _show_login() -> void:
	if _login_view != null:
		_login_view.visible = true
	if _chat_view != null:
		_chat_view.visible = false
	_set_login_busy(false)
	_set_login_error("")
	if _password_field != null:
		_password_field.text = ""


# --- Chat lifecycle --------------------------------------------------------


func _start_chat() -> void:
	if _password_field != null:
		_password_field.release_focus()
	if _login_view != null:
		_login_view.visible = false
	if _chat_view != null:
		_chat_view.visible = true
	_identity = _session.identity_key()
	_timeline.reset(_identity, "", "")
	_history_epoch = ""
	_has_more_older = false
	_initial_history_loaded = false
	_syncing_history = false
	_last_scroll_value = 0.0
	_render_timeline("bottom")
	_show_composer_error("")
	_update_connection_status(ChatSocket.State.CONNECTING)
	_socket.connect_with(_session.server_url, _session.user_id, _session.message_token)


func _on_logout_pressed() -> void:
	_force_logout("")


func _force_logout(reason: String) -> void:
	_flow_generation += 1
	_syncing_history = false
	if _http != null:
		_http.cancel()
	if _message_input != null:
		_message_input.release_focus()
	if _socket != null:
		_socket.disconnect_socket()
	_session.clear()
	_identity = ""
	_history_epoch = ""
	_has_more_older = false
	_initial_history_loaded = false
	_last_scroll_value = 0.0
	_timeline.reset("", "", "")
	_clear_bubbles()
	_update_history_button()
	if _chat_view != null:
		_chat_view.visible = false
	if _login_view != null:
		_login_view.visible = true
	if _username_field != null:
		_username_field.text = ""
	if _password_field != null:
		_password_field.text = ""
	_set_login_busy(false)
	_set_login_error(reason)
	_update_connection_status(ChatSocket.State.IDLE)


func _on_socket_ready(character_id: String, _interaction_id: String) -> void:
	if not _session.is_authenticated():
		return
	var previous_character := _session.character_id
	_session.set_character(character_id)
	if previous_character.is_empty() or previous_character != character_id:
		_timeline.reset(_session.identity_key(), character_id, "")
		_history_epoch = ""
		_initial_history_loaded = false
		_has_more_older = false
		_last_scroll_value = 0.0
		_clear_bubbles()
	_identity = _session.identity_key()
	_show_composer_error("")
	_sync_history()


func _on_socket_state_changed(state: int) -> void:
	_update_connection_status(state)


func _on_socket_auth_failed(code: String, detail: String) -> void:
	var message := detail if not detail.is_empty() else "登录状态已失效，请重新登录"
	_force_logout("%s（%s）" % [message, code] if not code.is_empty() else message)


func _update_connection_status(state: int) -> void:
	var text := "未连接"
	match state:
		ChatSocket.State.CONNECTING:
			text = "连接中…"
		ChatSocket.State.AUTHENTICATING:
			text = "正在验证…"
		ChatSocket.State.INITIALIZING:
			text = "正在进入…"
		ChatSocket.State.READY:
			text = "已连接"
		ChatSocket.State.RECONNECTING:
			text = "连接已断开，正在重连…"
		ChatSocket.State.CLOSED:
			text = "已断开"
	if _connection_status != null:
		_connection_status.text = text
	var ready := state == ChatSocket.State.READY
	if _send_button != null:
		_send_button.disabled = not ready


# --- Sending and receiving -------------------------------------------------


func _on_send_pressed() -> void:
	if _message_input == null or _send_button == null:
		return
	var text := _message_input.text.strip_edges()
	if text.is_empty():
		return
	var result := _socket.send_text(text)
	if not bool(result.get("ok", false)):
		_show_composer_error(_message_for(result))
		return
	_show_composer_error("")
	_timeline.add_local_pending(str(result.get("client_msg_id", "")), str(result.get("text", text)))
	_message_input.text = ""
	_message_input.release_focus()
	_render_timeline("bottom")


func _on_message_input_focused() -> void:
	call_deferred("_on_input_focus_changed")


func _on_message_input_focus_exited() -> void:
	call_deferred("_on_input_focus_changed")


func _on_input_focus_changed() -> void:
	_update_safe_area()
	_scroll_to_bottom()
	# The IME animation and Android 7/8 first-open height can lag one frame.
	get_tree().create_timer(0.3).timeout.connect(_update_safe_area)


func _scroll_to_bottom() -> void:
	if _message_scroll == null:
		return
	var scroll_bar := _message_scroll.get_v_scroll_bar()
	scroll_bar.value = scroll_bar.max_value


func _on_ack_received(client_msg_id: String, payload: Dictionary) -> void:
	var outcome := _timeline.apply_ack(client_msg_id, payload)
	if ChatTimeline.ack_ok(payload):
		_show_composer_error("")
		if int(outcome.get("updated", 0)) > 0:
			_render_timeline("keep")
	else:
		_show_composer_error(str(payload.get("message", "发送失败")))
		_render_timeline("keep")


func _on_send_failed(client_msg_id: String, code: String, detail: String) -> void:
	var reason := detail if not detail.is_empty() else code
	if code == "ACK_TIMEOUT":
		_timeline.mark_send_uncertain(client_msg_id, detail)
		_show_composer_error("消息状态未知：" + reason)
	else:
		_timeline.mark_send_failed(client_msg_id, reason)
		_show_composer_error("消息发送失败：" + reason)
	_render_timeline("keep")


func _on_protocol_event(type: String, payload: Dictionary) -> void:
	if not HistoryApi.identity_matches(payload, _session.user_id, _session.character_id):
		return
	match type:
		"message.committed":
			var outcome := _timeline.apply_notice(payload)
			if not bool(outcome.get("ok", false)) and outcome.get("code", "") == "HISTORY_EPOCH_MISMATCH":
				_sync_history()
				return
			if int(outcome.get("inserted", 0)) > 0:
				_render_timeline("bottom" if _is_near_bottom() else "keep")
			elif int(outcome.get("updated", 0)) + int(outcome.get("reconciled", 0)) > 0:
				_render_timeline("keep")
		"history.changed":
			var changed := _timeline.apply_notice(payload)
			if str(changed.get("code", "")) == "HISTORY_EPOCH_MISMATCH":
				_sync_history()
			else:
				_sync_history()
		"message.processing_failed":
			var client_request_id := str(payload.get("client_request_id", ""))
			var detail := str(payload.get("code", "处理失败"))
			if not client_request_id.is_empty():
				_timeline.mark_send_failed(client_request_id, detail)
				_render_timeline("keep")
			_show_composer_error("消息处理失败：" + detail)
		"error":
			_show_composer_error(str(payload.get("message", payload.get("code", "服务器返回错误"))))
		_:
			pass


# --- History ---------------------------------------------------------------


func _sync_history() -> void:
	if _syncing_history or not _session.is_authenticated() or _session.character_id.is_empty():
		return
	if not _socket.is_ready():
		return
	_syncing_history = true
	var generation := _session.generation
	var character := _session.character_id
	var state: Dictionary = await _history_api.fetch_state(
		_session.server_url, character, _session.message_token
	)
	if (
		generation != _session.generation
		or character != _session.character_id
		or not _session.is_authenticated()
	):
		_syncing_history = false
		return
	if not bool(state.get("ok", false)):
		_syncing_history = false
		_handle_history_failure(state)
		return
	var state_data: Dictionary = state.get("data", {})
	if not _adopt_history_identity(state_data, character):
		_syncing_history = false
		var returned_user := str(state_data.get("user_id", ""))
		if _session.identity_resolved and returned_user != _session.user_id:
			_force_logout("账号状态已变化，请重新登录")
		else:
			_handle_history_failure(
				{"code": "INVALID_RESPONSE", "detail": "历史状态缺少稳定账号标识"}
			)
		return
	await _apply_history_state(state, character, generation)


## Login's user_id is the account name; history uses the account UUID. Resolve
## the stable UUID first so identity checks cannot log the user out on first sync.
func _adopt_history_identity(state_data: Dictionary, character: String) -> bool:
	var stable_user := str(state_data.get("user_id", ""))
	if stable_user.is_empty():
		return false
	var previous_user := _session.user_id
	if not _session.adopt_history_identity(stable_user):
		return false
	if stable_user == previous_user:
		return true
	_identity = _session.identity_key()
	_timeline.reset(_identity, character, "")
	_history_epoch = ""
	_initial_history_loaded = false
	_has_more_older = false
	_last_scroll_value = 0.0
	return true


func _apply_history_state(state: Dictionary, character: String, generation: int) -> void:
	if (
		generation != _session.generation
		or character != _session.character_id
		or not _session.is_authenticated()
	):
		_syncing_history = false
		return
	var data: Dictionary = state.get("data", {})
	if not HistoryApi.identity_matches(data, _session.user_id, character):
		_syncing_history = false
		_force_logout("账号状态已变化，请重新登录")
		return
	var applied := _timeline.apply_state(data)
	if not bool(applied.get("ok", false)):
		_syncing_history = false
		_handle_history_failure(
			{"code": str(applied.get("code", "INVALID_STATE")), "detail": "历史状态不一致"}
		)
		return
	var epoch := str(data.get("history_epoch", ""))
	var latest := int(data.get("latest_index", 0))
	var loaded := true
	var first_screen := false
	if bool(applied.get("cleared", false)) or _history_epoch != epoch or not _initial_history_loaded:
		_history_epoch = epoch
		if latest > 0:
			first_screen = true
			loaded = await _load_first_screen(latest, generation, character)
		else:
			_has_more_older = false
	else:
		loaded = await _catch_up(latest, generation, character)
	_syncing_history = false
	if loaded:
		_initial_history_loaded = true
	_update_history_button()
	if loaded:
		_render_timeline("bottom" if first_screen else "keep")


func _load_first_screen(latest: int, generation: int, character: String) -> bool:
	var page: Dictionary = await _history_api.fetch_page(_session.server_url, _session.message_token, {
		"character_id": _session.character_id,
		"history_epoch": _history_epoch,
		"after_index": 0,
		"through_index": latest,
		"direction": "desc",
		"limit": Defaults.HISTORY_FIRST_SCREEN_SIZE,
	})
	if generation != _session.generation or character != _session.character_id:
		return false
	if not bool(page.get("ok", false)):
		_handle_history_failure(page)
		return false
	var merged := _timeline.merge_page(page.get("data", {}))
	if not bool(merged.get("ok", false)):
		_handle_history_failure(merged)
		return false
	_has_more_older = bool(page.get("data", {}).get("has_more", false))
	return true


func _catch_up(latest: int, generation: int, character: String) -> bool:
	var after := _timeline.latest_index()
	var guard := 0
	while after < latest and guard < 20:
		guard += 1
		var page: Dictionary = await _history_api.fetch_page(
			_session.server_url, _session.message_token, {
				"character_id": _session.character_id,
				"history_epoch": _history_epoch,
				"after_index": after,
				"through_index": latest,
				"direction": "asc",
				"limit": mini(latest - after, Defaults.HISTORY_MAX_PAGE_SIZE),
			}
		)
		if generation != _session.generation or character != _session.character_id:
			return false
		if not bool(page.get("ok", false)):
			_handle_history_failure(page)
			return false
		var data: Dictionary = page.get("data", {})
		var merged := _timeline.merge_page(data)
		if not bool(merged.get("ok", false)):
			_handle_history_failure(merged)
			return false
		var boundary := int(data.get("covered_range", {}).get("through_index", after))
		if not bool(data.get("has_more", false)) or boundary <= after:
			break
		after = boundary
	return true


func _on_load_older_pressed() -> void:
	if _load_older_button == null or _load_older_button.disabled:
		return
	_load_older_requested()


## Scrolling up to the top loads one older page, but only after an actual upward
## user scroll. The first render jumps to the bottom, and prepend keeps the old
## position, so neither path can chain-load the whole history on its own.
func _on_scroll_value_changed(value: float) -> void:
	var previous := _last_scroll_value
	_last_scroll_value = value
	if _suppress_scroll_events:
		return
	if not _is_upward_top_scroll(previous, value):
		return
	if not _initial_history_loaded or not _has_more_older or _syncing_history:
		return
	_load_older_requested()


static func _is_upward_top_scroll(previous: float, value: float) -> bool:
	return value < previous - 0.5 and value <= 24.0


func _load_older_requested() -> void:
	if _syncing_history or _history_epoch.is_empty() or _load_older_button == null:
		return
	var oldest := _timeline.oldest_index()
	if oldest <= 1:
		_has_more_older = false
		_update_history_button()
		return
	_syncing_history = true
	_load_older_button.disabled = true
	var generation := _session.generation
	var identity := _identity
	var epoch := _history_epoch
	var character := _session.character_id
	var page: Dictionary = await _history_api.fetch_page(_session.server_url, _session.message_token, {
		"character_id": _session.character_id,
		"history_epoch": _history_epoch,
		"after_index": 0,
		"through_index": oldest - 1,
		"direction": "desc",
		"limit": Defaults.HISTORY_PAGE_SIZE,
	})
	if (
		generation != _session.generation
		or identity != _identity
		or epoch != _history_epoch
		or character != _session.character_id
	):
		_syncing_history = false
		return
	_syncing_history = false
	if not bool(page.get("ok", false)):
		_handle_history_failure(page)
		_update_history_button()
		return
	var merged := _timeline.merge_page(page.get("data", {}))
	if not bool(merged.get("ok", false)):
		_handle_history_failure(merged)
	else:
		_has_more_older = bool(page.get("data", {}).get("has_more", false))
		_render_timeline("prepend")
	_update_history_button()


func _handle_history_failure(result: Dictionary) -> void:
	var code := str(result.get("code", "HISTORY_ERROR"))
	if code == "AUTH_REJECTED":
		_force_logout("登录状态已失效，请重新登录")
		return
	if code == "HISTORY_EPOCH_MISMATCH":
		_history_epoch = ""
		_initial_history_loaded = false
		_timeline.reset(_session.identity_key(), _session.character_id, "")
		_syncing_history = false
		call_deferred("_sync_history")
		return
	_show_composer_error("历史同步失败：" + str(result.get("detail", code)))


func _update_history_button() -> void:
	if _load_older_button != null:
		_load_older_button.disabled = false
	if _history_bar != null:
		_history_bar.visible = _has_more_older


# --- Rendering -------------------------------------------------------------


func _render_timeline(mode: String) -> void:
	if _message_list == null:
		return
	var scroll_bar := _message_scroll.get_v_scroll_bar() if _message_scroll != null else null
	var old_max := scroll_bar.max_value if scroll_bar != null else 0.0
	var old_value := scroll_bar.value if scroll_bar != null else 0.0
	_suppress_scroll_events = true
	_clear_bubbles()
	var rows := _timeline.items()
	for row in rows:
		_add_bubble(row)
	if _empty_state != null:
		_empty_state.visible = rows.is_empty()
	_suppress_scroll_events = false
	call_deferred("_apply_scroll_mode", mode, old_max, old_value)


func _clear_bubbles() -> void:
	if _message_list == null:
		return
	for child in _message_list.get_children():
		_message_list.remove_child(child)
		child.queue_free()


func _add_bubble(row: Dictionary) -> void:
	var bubble := BUBBLE_SCENE.instantiate()
	_message_list.add_child(bubble)
	var is_own := str(row.get("source", "")) == "user"
	var bubble_panel := bubble.find_child("Bubble", true, false) as PanelContainer
	if bubble_panel != null:
		bubble_panel.theme_type_variation = &"MessageBubbleOwn" if is_own else &"MessageBubbleOther"
	var lead := bubble.find_child("LeadSpacer", true, false) as Control
	var trail := bubble.find_child("TrailSpacer", true, false) as Control
	if lead != null:
		lead.size_flags_stretch_ratio = 1.0 if is_own else 0.0
	if trail != null:
		trail.size_flags_stretch_ratio = 0.0 if is_own else 1.0
	var text_label := bubble.find_child("MessageText", true, false) as RichTextLabel
	if text_label != null:
		text_label.text = str(row.get("content", ""))
	var meta := bubble.find_child("MetaLabel", true, false) as Label
	if meta != null:
		var meta_text := _meta_text(row)
		meta.text = meta_text
		meta.visible = not meta_text.is_empty()
		meta.horizontal_alignment = HORIZONTAL_ALIGNMENT_RIGHT if is_own else HORIZONTAL_ALIGNMENT_LEFT


func _meta_text(row: Dictionary) -> String:
	var pending := bool(row.get("pending", false))
	var failed := bool(row.get("failed", false))
	if pending:
		return "发送中…"
	if failed:
		var detail := str(row.get("meta", ""))
		return "发送失败" if detail.is_empty() else "发送失败：" + detail
	if bool(row.get("uncertain", false)):
		var uncertain_detail := str(row.get("meta", ""))
		return "状态未知" if uncertain_detail.is_empty() else "状态未知：" + uncertain_detail
	var timestamp := int(row.get("timestamp", 0))
	if timestamp <= 0:
		return ""
	var unix := int(timestamp / 1000)
	var bias := int(Time.get_time_zone_from_system().get("bias", 0)) * 60
	var clock := Time.get_time_dict_from_unix_time(unix + bias)
	return "%02d:%02d" % [int(clock.get("hour", 0)), int(clock.get("minute", 0))]


func _apply_scroll_mode(mode: String, old_max: float, old_value: float) -> void:
	if _message_scroll == null:
		return
	var scroll_bar := _message_scroll.get_v_scroll_bar()
	_suppress_scroll_events = true
	match mode:
		"bottom":
			scroll_bar.value = scroll_bar.max_value
		"prepend":
			scroll_bar.value = old_value + maxf(scroll_bar.max_value - old_max, 0.0)
		_:
			scroll_bar.value = minf(old_value, scroll_bar.max_value)
	_suppress_scroll_events = false


func _is_near_bottom() -> bool:
	if _message_scroll == null:
		return true
	var scroll_bar := _message_scroll.get_v_scroll_bar()
	return scroll_bar.value >= scroll_bar.max_value - scroll_bar.page - 80.0


func _show_composer_error(message: String) -> void:
	if _composer_status_bar != null:
		_composer_status_bar.visible = not message.is_empty()
	if _composer_status != null:
		_composer_status.text = message


func _message_for(result: Dictionary) -> String:
	var detail := str(result.get("detail", ""))
	if not detail.is_empty():
		return detail
	var message := ""
	match str(result.get("code", "")):
		"AUTH_REJECTED":
			message = "用户名或密码错误"
		"TIMEOUT":
			message = "请求超时，请检查网络"
		"NETWORK_ERROR":
			message = "网络连接失败"
		"INSECURE_SERVER":
			message = "服务器必须使用 HTTPS"
		"INVALID_ADDRESS":
			message = "服务器地址无效"
		"RATE_LIMITED":
			message = "请求过于频繁，请稍后再试"
		"ENCRYPTION_ERROR":
			message = "密码加密失败"
		"ENCRYPTION_UNAVAILABLE":
			message = "当前平台不支持密码加密（仅 Android 客户端可登录）"
	if message.is_empty():
		message = "操作失败（%s）" % str(result.get("code", "UNKNOWN"))
	return message
