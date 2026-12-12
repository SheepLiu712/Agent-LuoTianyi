extends "res://tests/support/test_harness.gd"

const DesktopHost = preload("res://src/platform/desktop_window_host.gd")
const Coordinator = preload("res://src/application/window_coordinator.gd")
const Preferences = preload("res://src/application/client_preferences.gd")
const Store = preload("res://src/storage/godot_settings_store.gd")
const Dynamics = preload("res://src/session/dynamics_controller.gd")
const WORKSPACE = preload("res://scenes/ui/pages/chat_workspace.tscn")
const SETTINGS = preload("res://scenes/ui/windows/settings_window.tscn")
const DYNAMICS = preload("res://scenes/ui/windows/dynamics_window.tscn")


class Feed extends "res://src/network/dynamics_api.gd":
	var requests := 0
	var pending := 0
	var read_at := ""
	var posts: Array[Dictionary] = []

	func unread_async(_session: Dictionary) -> Dictionary:
		await get_tree().process_frame
		return {"ok": true, "data": {"unread_count": pending, "last_read_dynamic_at": read_at}}

	func fetch_page_async(_session: Dictionary, _cursor: String, _comments := false, _id := "") -> Dictionary:
		requests += 1
		await get_tree().process_frame
		return {"ok": true, "code": "OK", "items": posts, "has_more": false, "cursor": ""}

	func mark_read_async(_session: Dictionary) -> Dictionary:
		pending = 0
		read_at = str(posts[0].created_at)
		return {"ok": true, "code": "OK"}

	func add_post(id: String, seconds_ago: int) -> void:
		var stamp := Time.get_datetime_string_from_unix_time(int(Time.get_unix_time_from_system()) - seconds_ago, true)
		posts.push_front({"id": id, "created_at": stamp, "author_type": "agent", "content": id,
			"last_activity_at": stamp, "read_activity_at": ""})
		pending += 1


func _check_window_position() -> void:
	var screen := Rect2i(0, 0, 2560, 1392)
	var frame := Rect2i(3, 26, 1416, 939)
	var position := DesktopHost.frame_position(screen, frame, true)
	_eq(position + frame.size / 2, screen.get_center(), "主窗口含标题栏居中，避开任务栏")
	screen.position = Vector2i(-2560, 80)
	position = DesktopHost.frame_position(screen, frame, true)
	_eq(position + frame.size / 2, screen.get_center(), "副屏使用自己的可用区中心")
	_eq(DesktopHost.frame_position(screen, frame, false), Vector2i(-1416, 80), "辅助窗口越界时移回屏幕")


func _check_pointer_follow(avatar: Control, prefs: Preferences) -> void:
	var driver := avatar.get_node("%Driver")
	var stage := (avatar.get_node("%Stage") as Control).get_global_rect()
	var motion := InputEventMouseMotion.new()
	motion.position = stage.position + stage.size * Vector2(0.6, 0.25)
	avatar._input(motion)
	for frame in 30:
		driver._process(1.0 / 60.0)
	var eye: float = driver._get_parameter_value("ParamEyeBallX")
	var head: float = driver._get_parameter_value("ParamAngleX")
	var body: float = driver._get_parameter_value("ParamBodyAngleX")
	_check(absf(eye - 0.2) < 0.01 and absf(head - 6.0) < 0.1 and absf(body - 2.0) < 0.1,
		"默认小幅右移时眼睛、头部和身体同步跟随且不累积角度")
	_check(driver._get_parameter_value("ParamAngleY") > 14.0, "鼠标上移时抬头")
	motion.position = stage.end + Vector2.ONE
	avatar._input(motion)
	for frame in 30:
		driver._process(1.0 / 60.0)
	_check(absf(driver._get_parameter_value("ParamAngleX")) < 0.1, "移出角色区后平滑回正")
	prefs.save_values({"avatar_eye_follow": false, "avatar_mouse_bounce": true})
	motion.position = stage.position + stage.size * 0.1
	avatar._input(motion)
	for frame in 30:
		driver._process(1.0 / 60.0)
	_check(absf(driver._get_parameter_value("ParamEyeBallX")) < 0.01, "关闭跟随后Q弹模式不会重新启用跟随")
	prefs.save_values({"avatar_eye_follow": true, "avatar_mouse_bounce": false})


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
	var feed := Feed.new(logger)
	feed.add_post("old", 120)
	var controller := Dynamics.new(logger, null, 3.0, feed)
	workspace.add_child(controller)
	await controller.start_async({"server": "https://example.test", "username": "test", "user_id": "test"})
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
	_check_pointer_follow(avatar, prefs)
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
	_eq(feed.requests, 1, "首次打开动态只拉取一次列表")
	_check(dynamics.get_node("%List").has_node("Post_old"), "显示首次同步的动态")
	feed.add_post("new", 30)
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
	workspace.get_node("%NavDynamics").pressed.emit()
	await _frames(5)
	_eq(feed.requests, 2, "旧帖仍未读时也能补取新帖，快速切换不会重复拉取")
	_check(dynamics.get_node("%List").has_node("Post_new"), "补取的新动态出现在列表")
	await controller.mark_post_read_async("old")
	await controller.mark_post_read_async("new")
	workspace.get_node("%NavChat").pressed.emit()
	workspace.get_node("%NavDynamics").pressed.emit()
	await _frames(4)
	_eq(feed.requests, 2, "没有未同步动态时不重拉已缓存列表")
	workspace.get_node("%NavChat").pressed.emit()
	feed.add_post("latest", 5)
	await controller.refresh_unread_async()
	workspace.get_node("%NavDynamics").pressed.emit()
	await _frames(4)
	_eq(feed.requests, 3, "轮询已发现新动态时，打开页面只补取一次")
	_check(dynamics.get_node("%List").has_node("Post_latest"), "已提示的未同步动态出现在列表")
	workspace.get_node("%NavChat").pressed.emit()
	var icon := workspace.get_node("%NavAvatar") as TextureRect
	_eq(icon.texture, preload("res://assets/ui/user_icon.png"), "未设置头像时显示用户占位图")
	var chat := preload("res://src/session/chat_session.gd").new(preload("res://tests/support/fake_transport.gd").new(), logger)
	workspace.add_child(chat)
	workspace.setup(chat, controller, store, {}, null, logger)
	var mine := ImageTexture.create_from_image(Image.create(16, 16, false, Image.FORMAT_RGB8))
	chat.user_avatar_changed.emit(mine)
	chat.agent_avatar_changed.emit(preload("res://assets/ui/tianyi_icon.png"))
	_eq(icon.texture, mine, "天依头像变化不会覆盖左下角本人头像")
	chat.user_avatar_changed.emit(null)
	_eq(icon.texture, preload("res://assets/ui/user_icon.png"), "重置头像后恢复用户占位图")
	workspace.get_node("%NavAvatarButton").pressed.emit()
	var profile := settings.get_node("%ProfilePage")
	_check(profile.is_visible_in_tree(), "点击左下角本人头像直达设置中的个人资料")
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
