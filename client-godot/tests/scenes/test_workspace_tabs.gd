extends "res://tests/support/test_harness.gd"

const DesktopHost = preload("res://src/platform/desktop_window_host.gd")
const Coordinator = preload("res://src/application/window_coordinator.gd")
const Preferences = preload("res://src/application/client_preferences.gd")
const Store = preload("res://src/storage/godot_settings_store.gd")
const Dynamics = preload("res://src/session/dynamics_controller.gd")
const WORKSPACE = preload("res://scenes/ui/pages/chat_workspace.tscn")
const SETTINGS = preload("res://scenes/ui/windows/settings_window.tscn")
const DYNAMICS = preload("res://scenes/ui/windows/dynamics_window.tscn")


func _check_window_position() -> void:
	var screen := Rect2i(0, 0, 2560, 1392)
	var frame := Rect2i(3, 26, 1416, 939)
	var position := DesktopHost.frame_position(screen, frame, true)
	_eq(position + frame.size / 2, screen.get_center(), "主窗口含标题栏居中，避开任务栏")
	screen.position = Vector2i(-2560, 80)
	position = DesktopHost.frame_position(screen, frame, true)
	_eq(position + frame.size / 2, screen.get_center(), "副屏使用自己的可用区中心")
	_eq(DesktopHost.frame_position(screen, frame, false), Vector2i(-1416, 80), "辅助窗口越界时移回屏幕")


func _run_all() -> void:
	_check_window_position()
	var directory := _temp_dir("workspace")
	var prefs := Preferences.new()
	var store := Store.new(directory.path_join("layout.cfg"))
	prefs.configure(store)
	var workspace := WORKSPACE.instantiate()
	root.add_child(workspace)
	workspace.set_anchors_preset(Control.PRESET_TOP_LEFT)
	workspace.size = Vector2(Coordinator.EXPANDED_LAYOUT.size)
	workspace.set_personalization(prefs)
	var logger := preload("res://src/logging/client_log.gd").new(directory.path_join("logs"))
	var controller := Dynamics.new(logger)
	workspace.add_child(controller)
	var settings := SETTINGS.instantiate()
	settings.setup(null, null, null, Callable(), null, "", "", store)
	settings.set_personalization_context({"preferences": prefs})
	var dynamics := DYNAMICS.instantiate()
	dynamics.setup(controller, Store.new(directory.path_join("dynamics.cfg")))
	var factories: Dictionary[String, Callable] = {
		"settings": func(): return {"page": settings, "start": Callable()},
		"dynamics": func(): return {"page": dynamics, "start": Callable()},
	}
	var coordinator := Coordinator.create(workspace, null, null, factories, null) as Coordinator
	coordinator.bind_workspace(workspace)
	coordinator.prewarm_settings()
	await _frames(4)
	var avatar := workspace.get_node("%AvatarPanel") as Control
	_eq(avatar.size, Vector2(651, 868), "角色显示区按高度取 3:4")
	_eq(avatar.get_framing_state().zoom, 1.5, "默认模型放大至 1.5 倍")
	var input := workspace.get_node("%ChatView").get_node("%Input") as TextEdit
	input.text = "尚未发送"
	workspace.get_node("%NavSettings").pressed.emit()
	await _frames(2)
	_check(settings.is_visible_in_tree() and settings.get_window() == root, "设置页留在主窗口")
	_check(not avatar.is_visible_in_tree(), "设置页覆盖聊天分栏")
	settings.select_page("window")
	workspace.get_node("%NavDynamics").pressed.emit()
	await _frames(2)
	_check(dynamics.is_visible_in_tree() and dynamics.get_window() == root, "动态页留在主窗口")
	_check(not settings.is_visible_in_tree(), "切到动态后隐藏设置")
	dynamics.get_node("%Publish").pressed.emit()
	var draft := dynamics.find_child("PublishDraft", true, false) as TextEdit
	draft.text = "动态草稿"
	workspace.get_node("%NavSettings").pressed.emit()
	_check(settings.get_node("%WindowSettingsPage").is_visible_in_tree(), "切回设置保留选中子页")
	var escape := InputEventKey.new()
	escape.keycode = KEY_ESCAPE
	escape.pressed = true
	root.push_input(escape)
	await _frames(2)
	_check(input.is_visible_in_tree() and input.text == "尚未发送", "切回聊天保留输入")
	workspace.get_node("%NavDynamics").pressed.emit()
	_check(draft.is_visible_in_tree() and draft.text == "动态草稿", "切回动态保留发布草稿")
	workspace.get_node("%NavChat").pressed.emit()
	workspace.avatar_edit_requested.emit("agent")
	var profile := settings.get_node("%ProfilePage")
	_check(profile.is_visible_in_tree() and profile.get_node("%AgentAvatar").button_pressed, "气泡头像进入设置中对应的编辑页")
	workspace.get_node("%NavChat").pressed.emit()
	workspace.size = Vector2(1440, 880)
	await _frames(4)
	_eq(avatar.size, Vector2(636, 848), "放大窗口后保持 3:4")
	prefs.save_values({Preferences.KEY_WORKSPACE_LAYOUT: Preferences.WORKSPACE_AVATAR_RIGHT})
	await _frames(4)
	_eq(avatar.size, Vector2(636, 848), "角色靠右时仍保持 3:4")
	workspace.size = Vector2(960, 640)
	await _frames(4)
	_check(workspace.get_node("%ChatView").size.x >= 440, "小窗口保留聊天最小宽度")
	coordinator.close_all()
	coordinator.dispose()
	workspace.queue_free()
	await _frames(3)
	logger.finish()
