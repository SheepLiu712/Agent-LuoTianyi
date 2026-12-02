extends SceneTree

const AgreementScene = preload("res://scenes/ui/windows/agreement_dialog.tscn")
const AgreementRenderer = preload("res://src/ui/agreement_renderer.gd")
const AgreementDocument = preload("res://src/domain/agreement_document.gd")
const SettingsScene = preload("res://scenes/ui/windows/settings_window.tscn")
const DynamicsScene = preload("res://scenes/ui/windows/dynamics_window.tscn")
const DynamicDetailScene = preload("res://scenes/ui/dynamics/dynamic_detail.tscn")
const ImageScene = preload("res://scenes/ui/windows/image_window.tscn")
const WindowCoordinator = preload("res://src/application/window_coordinator.gd")
const UiStyle = preload("res://src/application/ui_style.gd")
const ClientPreferences = preload("res://src/application/client_preferences.gd")
const SettingsStore = preload("res://src/storage/godot_settings_store.gd")
const WindowGeometry = preload("res://src/storage/window_geometry.gd")
const RecordingLogger = preload("res://tests/support/recording_logger.gd")

var failures: Array[String] = []


class MockTrayService extends "res://src/platform/system_tray_service.gd":
	var attached := false
	var active := false
	func is_supported() -> bool:
		return true
	func attach(_host: Node, _icon: Texture2D, _tooltip: String) -> bool:
		attached = true
		return true
	func set_active(enabled: bool) -> void:
		active = enabled
	func detach() -> void:
		attached = false
		active = false


class MockWindowSystem extends "res://src/platform/window_system.gd":
	var is_minimized := false
	func minimized(window: Window) -> bool:
		return is_minimized or (is_instance_valid(window) and window.mode == Window.MODE_MINIMIZED)


class MockDynamicsController extends Node:
	signal changed
	signal unread_changed(count: int)
	signal latest_unread_changed(post: Dictionary)
	var refresh_calls := 0
	func get_state() -> Dictionary:
		return {"unread": 0, "busy": false, "code": "OK", "has_more": false, "items": []}
	func get_posts() -> Array:
		return []
	func get_latest_unread() -> Dictionary:
		return {}
	func get_comments(_post_id: String) -> Dictionary:
		return {"items": [], "busy": false, "code": "OK", "has_more": false}
	func refresh_comments(_post_id: String) -> void:
		refresh_calls += 1
	func refresh() -> void:
		pass


class MockDynamicsWindowHost extends Window:
	var calls := 0
	func set_ui_style(_s): pass
	func set_logger(_l): pass
	func reset_layout_visuals(): pass
	func _ready():
		var chrome := Control.new()
		chrome.name = "Chrome"
		chrome.unique_name_in_owner = true
		chrome.set_script(preload("res://src/ui/window_chrome.gd"))
		add_child(chrome)


class MockImages extends Node:
	func close() -> void:
		pass


func check(ok: bool, label: String) -> void:
	if not ok:
		failures.append(label)
		print("FAIL: ", label)


func _initialize() -> void:
	_run.call_deferred()


func _run() -> void:
	await _test_agreement_standalone_and_style()
	await _test_agreement_renderer()
	await _test_tray_minimize_and_restore()
	await _test_independent_subwindows()
	await _test_dynamics_more_dropdown()
	await _test_reset_window_layout_sizes()
	print("Window and UI fixes: ", "PASS" if failures.is_empty() else "FAIL")
	quit(0 if failures.is_empty() else 1)


func _make_style_and_prefs(tag: String) -> Dictionary:
	var cfg_path := "user://test_wu_%s_%d.cfg" % [tag, Time.get_ticks_usec()]
	var store := SettingsStore.new(cfg_path)
	var prefs := ClientPreferences.new()
	prefs.configure(store)
	var style := UiStyle.new()
	style.configure(store)
	style.set_preferences(prefs)
	return {"store": store, "prefs": prefs, "style": style, "path": cfg_path}


func _test_agreement_standalone_and_style() -> void:
	var env := _make_style_and_prefs("agree")
	var style: UiStyle = env.style
	var prefs: ClientPreferences = env.prefs
	var doc := {"version": "v1", "title": "协议标题", "format": "agreement.richtext.v1",
		"blocks": [{"runs": [{"text": "1. 软件框架指 AgentLuo 项目的服务端。\n", "bold": false}]}]}

	var ro := AgreementScene.instantiate()
	ro.setup(func(): return {"ok": true, "data": doc}, false)
	ro.set_ui_style(style)
	root.add_child(ro)
	ro.open()
	await process_frame
	check(ro.force_native, "agreement window uses force_native=true")
	check(not ro.transient and not ro.exclusive, "read-only agreement is standalone (transient=false, exclusive=false)")
	check(ro.get_node("%Panel").offset_left == 0.0 and ro.get_node("%Panel").offset_right == 0.0, "agreement panel fills native window without 24px dialog gutter")
	var light_bg: Color = ro.get_node("%Panel").get_theme_stylebox("panel").bg_color
	var light_text: Color = ro.get_node("%Body").get_theme_color("default_color")
	prefs.save_values({"theme_mode": "dark"})
	await process_frame
	var dark_bg: Color = ro.get_node("%Panel").get_theme_stylebox("panel").bg_color
	var dark_text: Color = ro.get_node("%Body").get_theme_color("default_color")
	check(dark_bg.get_luminance() < light_bg.get_luminance(), "agreement panel adapts to dark mode")
	check(dark_text.get_luminance() > light_text.get_luminance(), "agreement body text adapts to dark mode")
	ro.request_close()
	ro.queue_free()

	var sign_win := AgreementScene.instantiate()
	sign_win.setup(func(): return {"ok": true, "data": doc}, true)
	root.add_child(sign_win)
	sign_win.open()
	await process_frame
	check(sign_win.transient and sign_win.exclusive, "signing agreement stays modal (transient=true, exclusive=true)")
	sign_win.request_close()
	sign_win.queue_free()
	await process_frame
	DirAccess.remove_absolute(env.path)


func _test_agreement_renderer() -> void:
	var view := RichTextLabel.new()
	view.size = Vector2(360, 240)
	root.add_child(view)
	var doc := AgreementDocument.validate({
		"version": "v1",
		"title": "测试协议",
		"format": "agreement.richtext.v1",
		"blocks": [
			{"align": "center", "font_size": 20, "runs": [{"text": "标题居中\r\n", "bold": true}]},
			{"align": "justify", "font_size": 15, "runs": [{"text": "1. 软件框架指 AgentLuo 项目的服务端。\n2. 短行"}]},
		],
	})
	AgreementRenderer.render(view, doc)
	await process_frame
	check(view.autowrap_mode == TextServer.AUTOWRAP_ARBITRARY, "agreement renderer sets AUTOWRAP_ARBITRARY")
	var lines := AgreementRenderer.split_lines([{"text": "a\r\nb\rc", "bold": false}])
	check(lines.size() == 3, "CRLF/CR normalized cleanly when splitting lines")
	var short_doc := AgreementDocument.validate({"version": "v1", "title": "T", "format": "agreement.richtext.v1",
		"blocks": [{"runs": [{"text": "1. 简短条款 AgentLuo"}]}]})
	AgreementRenderer.render(view, short_doc)
	await process_frame
	check(view.get_content_width() < 260, "short mixed ASCII/CJK line is not stretched to full container width")
	view.queue_free()
	await process_frame


func _test_tray_minimize_and_restore() -> void:
	var env := _make_style_and_prefs("tray")
	var prefs: ClientPreferences = env.prefs
	var prev_embed := root.gui_embed_subwindows
	root.gui_embed_subwindows = true
	var main_win := Window.new()
	main_win.force_native = false
	main_win.size = Vector2i(800, 600)
	var host := Control.new()
	var chrome := preload("res://src/ui/window_chrome.gd").new()
	chrome.name = "Chrome"
	host.add_child(chrome)
	chrome.owner = host
	chrome.unique_name_in_owner = true
	var dialog: Window = preload("res://scenes/ui/components/decision_dialog.tscn").instantiate()
	var images := MockImages.new()
	var logger := RecordingLogger.new()
	var tray := MockTrayService.new()
	var ws := MockWindowSystem.new()
	var geom := WindowGeometry.new("user://test_tray_geom_%d.cfg" % Time.get_ticks_usec())
	root.add_child(main_win)
	main_win.add_child(host)
	main_win.add_child(dialog)
	main_win.add_child(images)
	main_win.show()
	await process_frame
	var coord := WindowCoordinator.new(host, dialog, images, geom, func(): return {}, func(): return {}, func(): return false, logger)
	coord.set_personalization(prefs, ws, tray, load("res://assets/ui/app_icon.svg"))
	prefs.save_values({"close_action": "tray"})
	coord.update_tray()
	check(tray.attached and tray.active, "mock tray attached when close_action=tray")
	main_win.mode = Window.MODE_WINDOWED
	check(coord.try_hide_to_tray(), "try_hide_to_tray succeeds when close_action=tray")
	check(main_win.mode == Window.MODE_MINIMIZED and main_win.visible, "try_hide_to_tray minimizes main window without calling hide()")
	prefs.save_values({"close_action": "exit"})
	coord.update_tray()
	check(main_win.mode == Window.MODE_WINDOWED, "switching close_action back to exit restores minimized main window")
	coord.dispose()
	main_win.queue_free()
	root.gui_embed_subwindows = prev_embed
	await process_frame
	DirAccess.remove_absolute(env.path)
	DirAccess.remove_absolute(geom.path)


func _test_independent_subwindows() -> void:
	var settings := SettingsScene.instantiate()
	var ws := MockWindowSystem.new()
	settings.window_system = ws
	root.add_child(settings)
	settings.show()
	await process_frame
	check(not settings.transient, "SettingsWindow has transient=false so main minimize does not minimize it")
	ws.is_minimized = true
	await process_frame
	await process_frame
	check(settings.visible, "SettingsWindow stays visible when main window is minimized")
	settings.queue_free()

	var img := ImageScene.instantiate()
	img.window_system = ws
	var src := Window.new()
	root.add_child(src)
	src.show()
	root.add_child(img)
	img.present(src, func(): return load("res://assets/ui/bg2.jpg"))
	await process_frame
	await process_frame
	check(img.visible, "ImageWindow stays visible when source window is minimized")
	var godot_ws = load("res://src/platform/godot_window_system.gd").new()
	var src2 := Window.new()
	root.add_child(src2)
	godot_ws.reparent_image(img, src2)
	check(not img.transient, "reparent_image keeps ImageWindow transient=false")
	img.queue_free()
	src2.queue_free()
	src.queue_free()
	await process_frame


func _test_dynamics_more_dropdown() -> void:
	var ctrl := MockDynamicsController.new()
	root.add_child(ctrl)
	var detail := DynamicDetailScene.instantiate()
	root.add_child(detail)
	detail.setup(ctrl, {"id": "p1", "author_name": "洛天依", "author_type": "agent", "created_at": "12:00", "content": "测试正文", "allow_comment": true, "comment_count": 0})
	await process_frame
	var more := detail.get_node("%ActionMore")
	check(more.has_method("open_menu") and more.get("action_menu") == true, "ActionMore uses UnifiedDropdown in action_menu mode")
	check(detail.get_node_or_null("%MoreMenu") == null, "legacy raw PopupMenu MoreMenu removed")
	more.open_menu()
	await process_frame
	check(more.is_menu_open(), "ActionMore UnifiedDropdown opens")
	var rows: Array = more.get_node("%Rows").get_children()
	check(rows.size() == 2 and rows[0].text == "刷新评论" and rows[1].text == "复制动态正文", "action_menu rows show clean labels without checkmark indent")
	rows[0].pressed.emit()
	await process_frame
	check(ctrl.refresh_calls == 1 and not more.is_menu_open(), "clicking refresh item calls refresh_comments and closes menu")
	detail.queue_free()
	ctrl.queue_free()
	await process_frame


func _test_reset_window_layout_sizes() -> void:
	var geom := WindowGeometry.new("user://test_reset_geom_%d.cfg" % Time.get_ticks_usec())
	var logger := RecordingLogger.new()
	var host := Control.new()
	var dialog: Window = preload("res://scenes/ui/components/decision_dialog.tscn").instantiate()
	var images := MockImages.new()
	root.add_child(host)
	root.add_child(dialog)
	root.add_child(images)

	var settings_win := SettingsScene.instantiate()
	var dyn_win := DynamicsScene.instantiate()
	var coord := WindowCoordinator.new(
		host, dialog, images, geom,
		func(): return {"window": settings_win, "start": Callable()},
		func(): return {"window": dyn_win, "start": Callable()},
		func(): return false, logger)
	coord.open("dynamics")
	# Simulate pre-shrunk window sizes before reset
	settings_win.min_size = Vector2i(200, 200)
	settings_win.size = Vector2i(320, 240)
	dyn_win.min_size = Vector2i(200, 200)
	dyn_win.size = Vector2i(320, 240)
	# Ensure settings is also tracked by opening/ensuring it
	coord._ensure_window("settings")
	check(coord.manages_window(settings_win) and coord.manages_window(dyn_win), "WindowCoordinator tracks managed windows")

	geom.reset_all()
	coord.reset_window_layouts()
	await process_frame
	await process_frame
	check(settings_win.size == Vector2i(960, 780) and settings_win.min_size == Vector2i(720, 620), "reset restores SettingsWindow to 960x780 (min 720x620)")
	check(dyn_win.size == Vector2i(1000, 780) and dyn_win.min_size == Vector2i(900, 640), "reset restores DynamicsWindow to 1000x780 (min 900x640)")

	coord.dispose()
	coord.close_all()
	dialog.queue_free()
	images.queue_free()
	host.queue_free()
	await process_frame
	DirAccess.remove_absolute(geom.path)
