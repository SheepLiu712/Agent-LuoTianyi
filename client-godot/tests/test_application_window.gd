extends SceneTree
const APP_SCENE := "res://scenes/main.tscn"
const Session = preload("res://src/session/account_session.gd")
const Store = preload("res://src/storage/credential_store.gd")
const Api = preload("res://src/network/account_api.gd")
const DEFAULT_SERVER := "https://www-api.u3493359.nyat.app:11664"
var failures: Array[String] = []

func check(value: bool, description: String) -> void:
	if not value:
		failures.append(description)
		print("FAIL: ", description)

func field(view: Node, hint: String) -> LineEdit:
	for node in view.find_children("*", "LineEdit", true, false):
		if node.placeholder_text == hint:
			return node
	return null

func button(view: Node, caption: String) -> void:
	if caption == "退出登录":
		view.get_workspace().get_node("%NavSettings").pressed.emit()
		var settings = view.find_child("SettingsWindow",true,false)
		var logout = settings.find_child("LogoutButton",true,false) if settings != null else null
		check(logout != null,"logout exists in settings")
		if logout != null:
			logout.pressed.emit()
			var dialog = view.find_child("ExitDialog", true, false)
			if dialog != null and dialog.visible:
				dialog.get_ok_button().pressed.emit()
		return
	for node in view.find_children("*", "Button", true, false):
		if node.text == caption and node.is_visible_in_tree():
			node.pressed.emit()
			return
	check(false, "visible button: " + caption)

func until(predicate: Callable) -> bool:
	var deadline := Time.get_ticks_msec() + 3000
	while not predicate.call() and Time.get_ticks_msec() < deadline:
		await process_frame
	return predicate.call()

func _initialize() -> void:
	_run.call_deferred()

func _run() -> void:
	check(ResourceLoader.exists(APP_SCENE),"application scene exists")
	if not ResourceLoader.exists(APP_SCENE):
		print("Application window: ","FAIL")
		quit(1)
		return
	var folder := "user://application-test-%s" % Time.get_ticks_usec()
	DirAccess.make_dir_recursive_absolute(folder)
	var settings_path := folder + "/account.cfg"
	var security = ClassDB.instantiate("WindowsSecurity")
	var logger = preload("res://tests/support/recording_logger.gd").new()
	var store = Store.new(security, folder + "/tokens", logger)
	var session = Session.new(Api.new(security, 15.0, logger), load("res://src/storage/godot_storage_service.gd").new(settings_path, store), logger)
	check(session.get_login_defaults().server == DEFAULT_SERVER, "fresh account uses legacy release server")
	var layout := ConfigFile.new()
	layout.set_value("audio", "volume", -1.0)
	layout.save(folder + "/layout.cfg")
	var app = load(APP_SCENE).instantiate()
	app.setup(session, folder + "/layout.cfg")
	root.add_child(app)
	app.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	await process_frame
	await process_frame
	_check_login_window_is_fixed_and_compact()
	check(app.find_children("*", "TextEdit", true, false).is_empty(), "signed-out window has no chat composer")
	check(app.find_children("*", "Node2D", true, false).is_empty(), "first login does not create or render avatar")
	_check_default_server_is_available_only_in_its_editor(app)
	var endpoint := OS.get_environment("GODOT_TEST_SERVER")
	await session.set_server(endpoint)
	field(app, "用户名").text = "reject"
	field(app, "密码").text = "synthetic-password"
	button(app, "登录")
	check(await until(func(): return field(app, "密码").editable), "failed login settles")
	_check_failed_login_stays_compact(session)
	field(app, "用户名").text = "test"
	field(app, "密码").text = "synthetic-password"
	button(app, "登录")
	check(await until(func(): return not session.get_session().is_empty()), "real account login succeeds")
	await process_frame
	_check_successful_login_expands_window()
	var composers: Array = app.get_workspace().find_children("*", "TextEdit", true, false)
	_check_expanded_window_shows_chat(composers)
	check(app.find_children("Driver", "", true, false).size() == 1, "expanded window renders avatar panel from scene")
	check(not field(app, "服务器地址").is_visible_in_tree(), "expanded window hides account form")
	var volumes: Array = app.get_workspace().find_children("*", "HSlider", true, false)
	_check_invalid_saved_volume_uses_automatic_playback_default(volumes)
	if volumes.size() == 1:
		volumes[0].value = .35
		layout.load(folder + "/layout.cfg")
		check(is_equal_approx(float(layout.get_value("audio","volume",0)),.35), "volume change persists in application settings")
	root.size = Vector2i(1280, 820)
	await process_frame
	await process_frame
	var windowed := root.mode == Window.MODE_WINDOWED
	button(app, "退出登录")
	await until(func(): return session.get_session().is_empty())
	await process_frame
	check(root.size == Vector2i(480, 690) and field(app, "用户名").is_visible_in_tree(), "logout returns compact account window")
	check(app.find_children("*", "Node2D", true, false).is_empty(), "logout releases avatar drawing resources")
	field(app, "密码").text = "synthetic-password"
	button(app, "登录")
	await until(func(): return not session.get_session().is_empty())
	if windowed:
		check(await until(func(): return root.size == Vector2i(1280, 820)), "relogin restores expanded size from this run: " + str(root.size))
	else:
		print("SKIP: native window size restoration requires windowed display")
	button(app, "退出登录")
	await until(func(): return session.get_session().is_empty())
	app.queue_free()
	await process_frame
	var restored = Session.new(Api.new(security, 15.0, logger), load("res://src/storage/godot_storage_service.gd").new(settings_path, store), logger)
	check(restored.get_login_defaults().server == endpoint, "saved custom server takes precedence")
	var restored_app = load(APP_SCENE).instantiate()
	restored_app.setup(restored, folder + "/layout.cfg")
	root.add_child(restored_app)
	await process_frame
	field(restored_app, "密码").text = "synthetic-password"
	button(restored_app, "登录")
	check(await until(func(): return not restored.get_session().is_empty()), "restarted application login succeeds")
	volumes = restored_app.get_workspace().find_children("*", "HSlider", true, false)
	check(volumes.size() == 1 and is_equal_approx(volumes[0].value,.35), "restarted application restores saved volume")
	button(restored_app, "退出登录")
	await until(func(): return restored.get_session().is_empty())
	restored_app.queue_free()
	await process_frame
	var file := FileAccess.open(settings_path, FileAccess.WRITE)
	file.store_string(JSON.stringify({"server":"", "username":"test", "remember":true}))
	file.close()
	var empty_config = Session.new(Api.new(security, 15.0, logger), load("res://src/storage/godot_storage_service.gd").new(settings_path, store), logger)
	check(empty_config.get_login_defaults().server == DEFAULT_SERVER and not empty_config.get_login_defaults().remember, "empty saved server falls back without auto login")
	empty_config.free()
	DirAccess.remove_absolute(settings_path)
	DirAccess.remove_absolute(folder + "/layout.cfg")
	for filename in DirAccess.get_files_at(folder + "/logs"):
		DirAccess.remove_absolute(folder + "/logs/" + filename)
	DirAccess.remove_absolute(folder + "/logs")
	DirAccess.remove_absolute(folder)
	print("Application window: ", "PASS" if failures.is_empty() else "FAIL")
	quit(0 if failures.is_empty() else 1)
func _check_login_window_is_fixed_and_compact() -> void:
	check(root.size == Vector2i(480, 690) and root.min_size == Vector2i(480, 690), "login window is fixed and compact")

func _check_default_server_is_available_only_in_its_editor(app: Variant) -> void:
	check(field(app, "服务器地址").text == DEFAULT_SERVER and not field(app, "服务器地址").is_visible_in_tree(), "default server is available only in its editor")

func _check_failed_login_stays_compact(session: Variant) -> void:
	check(session.get_session().is_empty() and root.size == Vector2i(480, 690), "failed login stays compact")

func _check_successful_login_expands_window() -> void:
	check(root.size == Vector2i(1280, 800) and root.min_size == Vector2i(960, 640), "successful login expands window")

func _check_expanded_window_shows_chat(composers: Variant) -> void:
	check(composers.size() == 1 and composers[0].is_visible_in_tree(), "expanded window shows chat")

func _check_invalid_saved_volume_uses_automatic_playback_default(volumes: Variant) -> void:
	check(volumes.size() == 1 and volumes[0].value == 1.0, "invalid saved volume uses automatic playback default")
