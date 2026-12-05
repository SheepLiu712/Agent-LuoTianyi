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
			_eq(_preferences.get_value("cache_limit_mib"), 256, "storage capacity UI saves preference")
	elif id in ["preferences_page", "model_page"]:
		_check(not bool(page.call("is_dirty")), id + " offline clean state")
		_check(bool(await page.call("flush_pending_changes_async")), id + " offline flush")
	page.queue_free()
	await _frames(2)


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
			controller.set_personalization(_preferences, Callable(), Callable(), Callable(), Callable())
			page.call("set_cache_controller", controller)
			var directory: String = _settings_path.get_base_dir()
			page.call("setup", Callable(), null, directory, null, directory, _store)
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
