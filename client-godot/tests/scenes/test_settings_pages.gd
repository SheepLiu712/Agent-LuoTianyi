extends "res://tests/support/test_harness.gd"

const ClientPreferences: Script = preload("res://src/application/client_preferences.gd")
const SettingsStore: Script = preload("res://src/storage/godot_settings_store.gd")
const SettingsPage: Script = preload("res://src/ui/settings_page_base.gd")
const SettingsWindow: Script = preload("res://src/ui/settings_window.gd")
const CacheController: Script = preload("res://src/session/cache_settings_controller.gd")
const WINDOW_SCENE: PackedScene = preload("res://scenes/ui/windows/settings_window.tscn")
const LOCAL_EDITS: Dictionary[String, Dictionary] = {
	"appearance_page": {"key": "reduced_motion", "value": true},
	"chat_settings_page": {"key": "send_shortcut", "value": "ctrl_enter"},
	"voice_settings_page": {"key": "voice_speed", "value": 1.25},
	"avatar_settings_page": {"key": "avatar_eye_follow", "value": false},
	"window_settings_page": {"key": "always_on_top", "value": true},
	"advanced_settings_page": {"key": "debug_log_enabled", "value": true},
}

class PreferenceServer:
	extends "res://src/network/json_request.gd"
	var submitted: Array[Dictionary] = []

	func _init() -> void:
		super(35, 10000, null)

	func send_async(
		url: String, _method: int, data: Dictionary = {},
		_headers: PackedStringArray = PackedStringArray(), _expect_json: bool = true
	) -> Dictionary:
		var result := {"revision": "0", "effective": {"agreement": "音乐伙伴"}}
		if url.ends_with("/submit"):
			submitted.append(data.changes)
			result = {
				"revision": "1", "effective": {"agreement": "音乐伙伴", "address": "小林"},
				"decisions": {"address": "accepted", "proposal": "rejected"},
				"source": "tianyi", "message": "小林，恋人不行哦。"
			}
		elif url.ends_with("/clear"):
			result = {
				"revision": "2", "effective": {"address": "小林"},
				"source": "system", "code": "CLEARED", "message": "已解除"
			}
		return {"ok": true, "data": result}


class AvatarServer:
	extends "res://src/network/avatar_api.gd"
	var sides := {"user": null, "agent": null}
	var uploads: Array[String] = []
	var offline := false

	func _init() -> void:
		super(3.0, null)

	func fetch_async(_session: Dictionary, _revision: String = "", _token: String = "") -> Dictionary:
		return sides.merged({"ok": true, "revision": "r1"})

	func put_image_async(_session: Dictionary, side: String, image: String, _token: String = "") -> Dictionary:
		uploads.append(side)
		if offline:
			return {"ok": false, "code": "NETWORK_ERROR"}
		sides[side] = image
		return fetch_async({})

	func clear_image_async(_session: Dictionary, side: String, _token: String = "") -> Dictionary:
		sides[side] = null
		return fetch_async({})


var _cleanup_requests: Array[bool] = []
var _preferences: ClientPreferences
var _store: SettingsStore
var _settings_path: String = ""
var _flush_results: Array[bool] = []


func _run_all() -> void:
	_settings_path = _temp_dir("settings-pages").path_join("settings.cfg")
	_store = SettingsStore.new(_settings_path)
	_preferences = ClientPreferences.new()
	_preferences.configure(_store)
	var directory: DirAccess = DirAccess.open("res://scenes/ui/settings")
	_check(directory != null, "settings scene directory")
	if directory == null:
		return
	var count: int = 0
	for filename: String in directory.get_files():
		if filename.ends_with(".tscn"):
			await _check_page(filename)
			count += 1
	_eq(count, 12, "independent settings child scenes")
	await _check_preference_read()
	await _check_preferences()
	await _check_window()
	print("INFO settings: %d independent child scenes and settings_window entered tree" % count)


func _check_page(filename: String) -> void:
	var packed: PackedScene = load("res://scenes/ui/settings/" + filename) as PackedScene
	_check(packed != null, "load settings " + filename)
	if packed == null:
		return
	var page: Node = packed.instantiate()
	_check(page != null, "instantiate settings " + filename)
	if page == null:
		return
	var id: String = filename.get_basename()
	_configure_page(page, id)
	root.add_child(page)
	await _frames(2)
	_check(page.is_node_ready(), "settings ready: " + id)
	if LOCAL_EDITS.has(id):
		_check_local_save(page as SettingsPage, LOCAL_EDITS.get(id, {}), id)
	elif id == "storage_settings_page":
		var capacity: Node = page.get_node_or_null("%CapacityDropdown")
		_check(capacity != null, "storage capacity dropdown resolves")
		if capacity != null:
			capacity.emit_signal("activated", "256")
			var scope := _settings_path.get_base_dir().get_file()
			var reopened: SettingsStore = SettingsStore.new(_settings_path)
			_eq(reopened.load_settings(), OK, "reopen saved limits")
			_eq(CacheController.capacity_for(reopened, scope), 256, "storage capacity persists")
			_eq(CacheController.capacity_for(reopened, "other"), 512, "another account keeps its own limit")
		await _confirm_cleanup(page, "%ClearCache", [])
		await _confirm_cleanup(page, "%ClearAllCache", [false])
		_eq(_cleanup_requests, [false, true], "only full cleanup requests a history reset")
	elif id in ["preferences_page", "model_page"]:
		_check(not bool(page.call("is_dirty")), id + " offline clean state")
		_check(bool(await page.call("flush_pending_changes_async")), id + " offline flush")
	page.queue_free()
	await _frames(2)


func _cleanup(scope: String, clear_history: bool) -> Error:
	_eq(scope, _settings_path.get_base_dir().get_file(), "cleanup stays in current scope")
	_cleanup_requests.append(clear_history)
	return OK


func _confirm_cleanup(page: Node, button: String, previous: Array) -> void:
	page.get_node(button).emit_signal("pressed")
	var dialog := page.get_node("%ClearDialog") as Window
	_check(dialog.visible, "cleanup requires confirmation")
	_eq(_cleanup_requests, previous, "preview does not clear data")
	dialog.hide()
	dialog.emit_signal("confirmed")
	await _frames(3)


func _configure_page(page: Node, id: String) -> void:
	match id:
		"appearance_page":
			page.call("setup_appearance", _preferences)
		"preferences_page", "model_page":
			page.call("setup", null)
		"profile_page":
			page.call("set_avatar_source", null)
			page.call("set_account_session", null)
		"storage_settings_page":
			var controller: CacheController = CacheController.new(null)
			controller.set_personalization(Callable(), Callable(), Callable(), Callable())
			page.call("set_cache_controller", controller)
			var directory: String = _settings_path.get_base_dir()
			page.call("setup", _cleanup, null, directory, null, directory, _store, directory.get_file())
			page.call("setup_storage_controls", _preferences)
		"data_transfer_page":
			page.call("setup_transfer", null)
			page.call("set_session", {})
		"model_purpose_card":
			var purposes: Array[Dictionary] = []
			page.call("setup", {"id": "offline", "name": "Offline model", "model_kind": "llm"}, {}, purposes)
		_:
			page.call("setup", _preferences)


func _check_local_save(page: SettingsPage, edit: Dictionary, id: String) -> void:
	_check(page != null, id + " settings base contract")
	if page == null:
		return
	var key: String = str(edit.get("key", ""))
	var value: Variant = edit.get("value", null)
	var initial: Variant = _preferences.get_value(key)
	_check(page.has_signal("dirty_changed") and page.has_signal("save_failed"), id + " save signals")
	page.call("_set_draft", key, value, false)
	_check(page.is_dirty(), id + " edited draft becomes dirty")
	_eq(_preferences.get_value(key), initial, id + " draft does not save before flush")
	var result: Dictionary = page.flush_pending_changes()
	_check(bool(result.get("ok", false)), id + " flush succeeds")
	_eq(_preferences.get_value(key), value, id + " flush commits value")
	_check(not page.is_dirty(), id + " flush clears dirty")
	var persisted: SettingsStore = SettingsStore.new(_settings_path)
	_eq(persisted.load_settings(), OK, id + " settings reopen")
	_eq(persisted.get_value(ClientPreferences.find_section(key), key, null), value, id + " disk value")
	page.call("_set_draft", key, initial, false)
	page.discard_changes()
	_check(not page.is_dirty(), id + " discard clears draft")
	_eq(_preferences.get_value(key), value, id + " discard preserves saved value")
	page.call("_set_draft", key, initial, false)
	_check(bool(page.save_changes().get("ok", false)), id + " save_changes succeeds")
	_eq(_preferences.get_value(key), initial, id + " save_changes commits value")


func _check_window() -> void:
	var window: SettingsWindow = WINDOW_SCENE.instantiate() as SettingsWindow
	_check(window != null, "settings window instance")
	if window == null:
		return
	window.setup(null, null, null, Callable(), null, "", "", _store)
	window.set_personalization_context({"preferences": _preferences})
	window.flush_finished.connect(func(ok: bool) -> void: _flush_results.append(ok))
	root.add_child(window)
	await _frames(3)
	_check(window.is_node_ready(), "settings window ready")
	await _check_avatar_editor(window)
	var chat: SettingsPage = window.get_node_or_null("%ChatSettingsPage") as SettingsPage
	_check(chat != null, "window chat page resolves")
	if chat != null:
		chat.call("_set_draft", "send_shortcut", "ctrl_enter", false)
		_check(window.is_dirty(), "window aggregates page dirty state")
	_check(await window.flush_pending_changes_async(), "window unified flush succeeds")
	_eq(_preferences.get_value("send_shortcut"), "ctrl_enter", "window flush saved dirty child")
	_eq(_flush_results, [true], "window flush_finished signal")
	_check(not window.is_dirty() and not window.is_saving(), "window flush settled")
	window.queue_free()
	await _frames(3)


func _check_avatar_editor(window: SettingsWindow) -> void:
	var directory := _temp_dir("avatar-editor")
	var logger := preload("res://src/logging/client_log.gd").new(directory.path_join("logs"))
	var store := preload("res://src/storage/avatar_store.gd").new(directory, logger)
	var server := AvatarServer.new()
	var sync := preload("res://src/session/avatar_sync.gd").new(store, logger, server)
	root.add_child(sync)
	sync.start({"server": "https://example.test", "username": "test", "user_id": "account", "message_token": "test"})
	window.set_avatar_source(sync)
	await _frames(2)
	var page := window.get_node("%ProfilePage")
	var bubble := preload("res://scenes/ui/chat/message_bubble.tscn").instantiate()
	root.add_child(bubble)
	bubble.connect("avatar_edit_requested", window.edit_avatar)
	var click := InputEventMouseButton.new()
	click.button_index = MOUSE_BUTTON_LEFT
	click.pressed = true
	var image := Image.create(32, 32, false, Image.FORMAT_RGB8)
	image.fill(Color.BLUE)
	server.sides.agent = "data:image/png;base64," + Marshalls.raw_to_base64(image.save_png_to_buffer())
	window.open()
	window.select_page("window")
	bubble.call("configure", {"role": "assistant", "type": "text", "text": "reply"})
	bubble.get_node("%Avatar").emit_signal("gui_input", click)
	_check(not page.is_visible_in_tree(), "点击天依头像不会打开编辑页")
	bubble.call("configure", {"role": "user", "type": "text", "text": "hello"})
	bubble.get_node("%Avatar").emit_signal("gui_input", click)
	_check(page.is_visible_in_tree(), "点击本人头像进入个人资料")
	_check(sync.has_custom("agent"), "仍可读取天依的远端头像")
	server.offline = true
	_check(sync.apply_image(image, "user").ok, "save local avatar while offline")
	await _frames(2)
	_check(store.has_pending("user"), "failed upload preserves user edit")
	sync.set_foreground(false)
	server.offline = false
	sync.set_foreground(true)
	await _frames(2)
	_check(not store.has_pending("user") and server.sides.user != null, "foreground retries pending user edit")
	page.get_node("%ResetButton").emit_signal("pressed")
	await _frames(2)
	_check(server.sides.user == null and server.sides.agent != null, "重置本人头像保留天依头像")
	_eq(server.uploads, ["user", "user"], "仅上传本人修改和重置")
	window.set_avatar_source(null)
	bubble.free()
	sync.stop()
	sync.free()
	logger.finish()


func _check_preference_read() -> void:
	var listener := TCPServer.new()
	_eq(listener.listen(0, "127.0.0.1"), OK, "preferences loopback listener")
	var request := preload("res://src/network/json_request.gd").new(3.0, 10000, null)
	var controller := preload("res://src/session/preferences_controller.gd").new(request, null)
	var window := WINDOW_SCENE.instantiate() as SettingsWindow
	window.setup(controller, null, null, Callable(), null, "", "", _store)
	window.set_personalization_context({"preferences": _preferences})
	root.add_child(window)
	var url := "http://127.0.0.1:%d" % listener.get_local_port()
	controller.start_async({"server": url, "username": "test", "message_token": "fixture"})
	var peer: StreamPeerTCP
	var received := ""
	var deadline := Time.get_ticks_msec() + 4000
	while Time.get_ticks_msec() < deadline and controller.get_state().phase == controller.Phase.LOADING:
		await process_frame
		if peer == null and listener.is_connection_available():
			peer = listener.take_connection()
		if peer == null:
			continue
		peer.poll()
		if peer.get_status() != StreamPeerTCP.STATUS_CONNECTED or peer.get_available_bytes() <= 0:
			continue
		received += peer.get_utf8_string(peer.get_available_bytes())
		if received.ends_with("}"):
			var body := '{"revision":"1","effective":{"address":"小林"}}'.to_utf8_buffer()
			var header := "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: %d\r\n\r\n"
			peer.put_data((header % body.size()).to_utf8_buffer() + body)
	_check(received.begins_with("POST /preference/v2/get "), "settings sends preference request")
	var page := window.get_node("%PreferencesPage")
	var address: LineEdit = page.get_node("Column/address/Box/Row/Input")
	_eq(address.text, "小林", "settings shows saved address")
	_check(address.editable, "loaded preferences are editable")
	listener.stop()
	window.queue_free()
	await _frames(2)


func _check_preferences() -> void:
	var server := PreferenceServer.new()
	var controller := preload("res://src/session/preferences_controller.gd").new(server, null)
	var page := preload("res://scenes/ui/settings/preferences_page.tscn").instantiate()
	root.add_child(controller)
	root.add_child(page)
	page.setup(controller)
	await controller.start_async({"server": "https://example.test", "username": "test", "message_token": "test"})
	var proposal: LineEdit = page.get_node("Column/proposal/Box/Row/Input")
	page.get_node("Column/address/Box/Row/Input").text_changed.emit("小林")
	proposal.text_changed.emit("做我的恋人")
	_eq(server.submitted.size(), 0, "draft waits for explicit submission")
	page.get_node("Column/Submit").pressed.emit()
	await _frames(1)
	_check(page.get_node("Column/Bubble").visible, "accepted and refused items have one reply")
	_eq(proposal.text, "做我的恋人", "rejected proposal remains editable")
	page.get_node("Column/proposal/Box/Row/Clear").pressed.emit()
	await _frames(1)
	_check(not page.get_node("Column/Bubble").visible, "release is a software notice")
	_eq(proposal.text, "做我的恋人", "release preserves independent draft")
	page.get_node("Column/wish/Box/Row/Input").text_changed.emit("像朋友一样聊")
	page.get_node("Column/Submit").pressed.emit()
	await _frames(1)
	_eq(server.submitted.back(), {"wish": "像朋友一样聊"}, "unrelated save excludes rejected proposal")
	page.queue_free()
	controller.queue_free()
	await _frames(2)
