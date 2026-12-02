extends SceneTree

const ClientPreferences = preload("res://src/application/client_preferences.gd")
const UiStyle = preload("res://src/application/ui_style.gd")
const SettingsStore = preload("res://src/storage/godot_settings_store.gd")
const LocalAssetStore = preload("res://src/storage/local_asset_store.gd")
const ChatTime = preload("res://src/ui/chat_time.gd")

var failures: Array[String] = []
var _root := ""


func _initialize() -> void:
	run.call_deferred()


func check(ok: bool, label: String) -> void:
	if not ok:
		failures.append(label)
		print("FAIL: ", label)


func run() -> void:
	_root = "user://personalization-ui-%s" % Time.get_ticks_usec()
	DirAccess.make_dir_recursive_absolute(_root)
	var store := SettingsStore.new(_root.path_join("settings.cfg"))
	store.load_settings()
	var prefs := ClientPreferences.new()
	prefs.configure(store)
	var style := UiStyle.new()
	style.configure(store)
	var assets := LocalAssetStore.new(_root)
	await _test_settings_window(prefs, style, assets)
	_test_chat_time_modes()
	await _test_composer_shortcut()
	await _test_workspace_layouts(prefs)
	_remove_folder(_root)
	print("Personalization UI: ", "PASS" if failures.is_empty() else "FAIL: " + str(failures))
	quit(0 if failures.is_empty() else 1)


func _test_settings_window(prefs: RefCounted, style: RefCounted, assets: RefCounted) -> void:
	var window = load("res://scenes/ui/windows/settings_window.tscn").instantiate()
	window.set_ui_style(style)
	window.setup(null, null, null, func(_d): return OK)
	window.set_personalization_context({
		"preferences": prefs,
		"local_assets": assets,
		"reset_window_layout": func(): return OK,
		"get_avatar_framing": func(): return {"zoom": 1.0, "offset": Vector2.ZERO},
		"reset_avatar_framing": func(): pass,
		"open_logs": func(): pass,
	})
	root.add_child(window)
	window.open()
	await process_frame
	await process_frame
	_check_ten_pages_and_tabs(window)
	_check_sidebar_search_and_compact(window)
	await _check_draft_save_and_reset(window, prefs)
	window.queue_free()
	await process_frame


func _check_ten_pages_and_tabs(window: Window) -> void:
	var keys := ["profile", "preferences", "models", "style", "chat", "voice", "avatar", "window", "audio", "advanced"]
	check(window._nav_tabs.size() == 10, "settings window renders 10 navigation tabs")
	check(window._group_headers.size() == 3, "settings sidebar renders 3 group headers")
	for key in keys:
		window.select_page(key)
		for candidate in window._pane_nodes:
			check(window._pane_nodes[candidate].visible == (candidate == key), "only active settings pane stays visible: %s (expected %s)" % [candidate, key])
		check(window._nav_tabs[key].button_pressed, "selecting page checks target tab: " + key)
		if key == "audio":
			check(window.get_node("%AudioPage").visible and window.get_node("%TransferPage").visible,
				"storage pane presents both cache management and data transfer sections")


func _check_sidebar_search_and_compact(window: Window) -> void:
	var search: LineEdit = window.get_node("%SidebarSearch")
	search.text = "托盘"
	search.text_changed.emit("托盘")
	check(window._nav_tabs["window"].visible and not window._nav_tabs["chat"].visible, "search '托盘' filters to window tab")
	search.text = "倍速"
	search.text_changed.emit("倍速")
	check(window._nav_tabs["voice"].visible and not window._nav_tabs["style"].visible, "search '倍速' filters to voice tab")
	search.text = "不存在的设置项xyz"
	search.text_changed.emit("不存在的设置项xyz")
	check(window._empty_label.visible, "unmatched search shows empty state")
	search.text = ""
	search.text_changed.emit("")
	check(not window._empty_label.visible and window._nav_tabs["style"].visible, "clearing search restores all tabs")
	window.set_sidebar_compact(true)
	check(window.get_node("%Sidebar").custom_minimum_size.x <= 66.0, "compact sidebar shrinks rail")
	check(not window._search_wrap.visible, "compact sidebar hides search input")
	window.set_sidebar_compact(false)
	check(window.get_node("%Sidebar").custom_minimum_size.x >= 200.0, "expanded sidebar restores width")


func _check_draft_save_and_reset(window: Window, prefs: RefCounted) -> void:
	window.select_page("chat")
	window._chat_page._set_draft("send_shortcut", "ctrl_enter")
	window.select_page("voice")
	window._voice_page._set_draft("voice_speed", 1.25)
	window.select_page("window")
	window._window_page._set_draft("workspace_layout", "avatar_right")
	window.select_page("advanced")
	window._advanced_page._set_draft("network_timeout_profile", "weak")
	check(window.is_dirty(), "editing personalization pages marks window dirty")
	check(window.get_node("%UnsavedBarWrap").visible, "dirty window reveals unsaved summary bar")
	var saved: Dictionary = await window.save_changes()
	check(bool(saved.get("ok", false)) and not window.is_dirty(), "saving commits all personalization pages")
	check(str(prefs.get_value("send_shortcut")) == "ctrl_enter", "chat preference persisted")
	check(is_equal_approx(float(prefs.get_value("voice_speed")), 1.25), "voice preference persisted")
	check(str(prefs.get_value("workspace_layout")) == "avatar_right", "window preference persisted")
	check(str(prefs.get_value("network_timeout_profile")) == "weak", "advanced preference persisted")
	window._on_reset_all_requested()
	check(str(prefs.get_value("send_shortcut")) == "enter", "reset all restores chat default")
	check(str(prefs.get_value("workspace_layout")) == "avatar_left", "reset all restores layout default")


func _test_chat_time_modes() -> void:
	var now := 1778423400.0
	check(ChatTime.relative_label(now - 30.0, now) == "刚刚", "relative label formats under 1 min")
	check(ChatTime.relative_label(now - 600.0, now) == "10 分钟前", "relative label formats minutes ago")
	var msgs: Array[Dictionary] = [
		{"id": "1", "timestamp": "2026-05-10T14:00:00Z"},
		{"id": "2", "timestamp": "2026-05-10T14:06:00Z"},
	]
	var gap5 := ChatTime.markers(msgs, 300.0, "absolute")
	var gap10 := ChatTime.markers(msgs, 600.0, "absolute")
	check(gap5.has("2"), "5 min gap splits 6 min delta")
	check(not gap10.has("2"), "10 min gap merges 6 min delta")


func _test_composer_shortcut() -> void:
	var input := preload("res://src/ui/composer_input.gd").new()
	root.add_child(input)
	var sends: Array[int] = []
	input.send_requested.connect(func(): sends.append(1))
	input.set_send_shortcut("ctrl_enter")
	var plain := InputEventKey.new()
	plain.pressed = true
	plain.keycode = KEY_ENTER
	input._gui_input(plain)
	check(sends.is_empty(), "ctrl_enter mode does not send on bare Enter")
	var ctrl := InputEventKey.new()
	ctrl.pressed = true
	ctrl.keycode = KEY_ENTER
	ctrl.ctrl_pressed = true
	input._gui_input(ctrl)
	check(sends.size() == 1, "ctrl_enter mode sends on Ctrl+Enter")
	input.queue_free()
	await process_frame


func _test_workspace_layouts(prefs: RefCounted) -> void:
	var ws = load("res://scenes/ui/pages/chat_workspace.tscn").instantiate()
	root.add_child(ws)
	await process_frame
	ws.set_personalization(prefs, null)
	prefs.save_values({"workspace_layout": "focus_chat"})
	check(not ws.get_node("%AvatarPanel").visible, "focus_chat hides avatar panel")
	prefs.save_values({"workspace_layout": "avatar_right"})
	check(ws.get_node("%AvatarPanel").visible, "avatar_right shows avatar panel")
	check(ws.get_node("%AvatarPanel").get_index() > ws.get_node("%ChatView").get_index(), "avatar_right moves avatar after chat")
	prefs.save_values({"workspace_layout": "avatar_left"})
	check(ws.get_node("%AvatarPanel").get_index() < ws.get_node("%ChatView").get_index(), "avatar_left puts avatar before chat")
	ws.queue_free()
	await process_frame


func _remove_folder(path: String) -> void:
	if not DirAccess.dir_exists_absolute(path):
		return
	for folder in DirAccess.get_directories_at(path):
		_remove_folder(path.path_join(folder))
	for file in DirAccess.get_files_at(path):
		DirAccess.remove_absolute(path.path_join(file))
	DirAccess.remove_absolute(path)
