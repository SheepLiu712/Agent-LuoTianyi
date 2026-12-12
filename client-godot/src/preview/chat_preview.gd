extends Control
## 离线聊天预览：只模拟消息状态，不连接服务端。

const UnifiedDropdown = preload("res://src/ui/unified_dropdown.gd")
const AvatarPanel = preload("res://src/avatar/avatar_panel.gd")
const ComposerInput = preload("res://src/ui/composer_input.gd")
const MessageBubble = preload("res://src/ui/message_bubble.gd")
const ErrorDialog = preload("res://src/ui/error_dialog.gd")
const FilePicker = preload("res://src/platform/file_picker.gd")
const WindowSystem = preload("res://src/platform/window_system.gd")
const RuntimeEnvironment = preload("res://src/platform/runtime_environment.gd")
const SettingsStore = preload("res://src/storage/settings_store.gd")
const SplitLayout = preload("res://src/ui/workspace_split_layout.gd")
const WindowGeometryStore = preload("res://src/storage/window_geometry_store.gd")
const ImagePresentation = preload("res://src/media/image_presentation.gd")
const Session = preload("res://src/preview/demo_session.gd")
const MessageBubbleScene = preload("res://scenes/ui/chat/message_bubble.tscn")
const ImagePresenter = preload("res://src/ui/image_presenter.gd")
const EXPRESSIONS: Array[String] = ["微笑脸", "温柔脸", "喜欢脸", "卖萌", "生气脸", "难过脸", "唱歌"]
const SCENARIO_LABELS := {
	Session.SCENARIO_CONVERSATION: "日常聊天",
	Session.SCENARIO_EMPTY: "空白会话",
	Session.SCENARIO_DISCONNECTED: "网络断开",
	Session.SCENARIO_ERROR: "加载失败",
	Session.SCENARIO_THINKING: "正在思考",
}
const SCENARIO_STATUSES := {
	Session.SCENARIO_CONVERSATION: "所有发送状态均为模拟。可以继续输入。",
	Session.SCENARIO_EMPTY: "还没有消息。写下第一句话吧。",
	Session.SCENARIO_DISCONNECTED: "网络已断开 · 模拟状态，草稿会保留",
	Session.SCENARIO_ERROR: "历史加载失败 · 模拟状态，草稿会保留",
	Session.SCENARIO_THINKING: "天依正在想一想… · 模拟状态",
}
const EMPTY_TEXTS := {
	Session.SCENARIO_DISCONNECTED: "连接暂时中断",
	Session.SCENARIO_ERROR: "暂时无法加载消息",
}
const INPUT_LINE_HEIGHT := 24
const INPUT_VERTICAL_PADDING := 30
const INPUT_MIN_HEIGHT := 92
const INPUT_MAX_HEIGHT := 150
const FOLLOW_THRESHOLD := 24.0
const CAPTURE_ARGUMENT := "--capture="
const SCENARIO_ARGUMENT := "--scenario="
const CAPTURE_DELAY_SECONDS := 2.0
const SEND_SETTLE_DELAY_SECONDS := 0.7
const MOUTH_CLOSED := -1.0
const MOUTH_FREQUENCY := 0.008
const MOUTH_AMPLITUDE := 0.8

@export var window_system: WindowSystem = WindowSystem.new()
@export var runtime: RuntimeEnvironment = RuntimeEnvironment.new()
@export var settings: SettingsStore = SettingsStore.new()
@export var files: FilePicker = FilePicker.new()
@export var geometry_store: WindowGeometryStore

var _image_presenter: ImagePresenter
var _session: Session = Session.new()
var _images: Dictionary[String, ImagePresentation] = {}
var _is_playing := false
var _scenario := Session.SCENARIO_CONVERSATION
var _ratio := SplitLayout.DEFAULT_SPLIT_RATIO
var _is_layout_ready := false
var _is_refresh_pending := false
var _should_refresh_again := false

@onready var _avatar: AvatarPanel = %AvatarPanel
@onready var _split: HSplitContainer = %Split
@onready var _scroll: ScrollContainer = %Scroll
@onready var _messages: VBoxContainer = %Messages
@onready var _input: ComposerInput = %Input
@onready var _status: Label = %Status
@onready var _latest: Button = %Latest
@onready var _empty: Label = %Empty
@onready var _picker: FileDialog = %ImagePicker
@onready var _expressions: UnifiedDropdown = %Expressions
@onready var _scenarios: UnifiedDropdown = %Scenarios
@onready var _pick_image_button: Button = %PickImage
@onready var _toggle_play_button: Button = %TogglePlay
@onready var _send_button: Button = %Send


func _ready() -> void:
	_image_presenter = ImagePresenter.new(geometry_store, window_system)
	add_child(_image_presenter)
	_setup_dropdowns()
	_bind_actions()
	_load_ratio()
	_split.dragged.connect(_on_split_dragged)
	resized.connect(_on_resized)
	_session.messages_changed.connect(_on_session_messages_changed)
	_session.select_scenario(_scenario)
	await get_tree().process_frame
	if not is_inside_tree() or is_queued_for_deletion():
		return
	_is_layout_ready = true
	_resize_split()
	await get_tree().process_frame
	if not is_inside_tree() or is_queued_for_deletion():
		return
	await get_tree().process_frame
	if not is_inside_tree() or is_queued_for_deletion():
		return
	_scroll.scroll_vertical = 0
	_apply_scenario_argument()
	_handle_capture_argument_async()


func _process(_delta: float) -> void:
	if _is_playing:
		_avatar.set_mouth_openness(absf(sin(Time.get_ticks_msec() * MOUTH_FREQUENCY)) * MOUTH_AMPLITUDE)


func _exit_tree() -> void:
	_is_playing = false
	_is_layout_ready = false
	_is_refresh_pending = false
	_should_refresh_again = false
	_images.clear()
	files.cancel()
	files.bind(null)
	if files.image_selected.is_connected(_on_files_image_selected):
		files.image_selected.disconnect(_on_files_image_selected)
	if _session.messages_changed.is_connected(_on_session_messages_changed):
		_session.messages_changed.disconnect(_on_session_messages_changed)


func _setup_dropdowns() -> void:
	var expression_items: Array[Dictionary] = []
	for expression in EXPRESSIONS:
		expression_items.append({"id": expression, "label": expression})
	_expressions.set_items(expression_items)
	var scenario_items: Array[Dictionary] = []
	for scenario in Session.SCENARIOS:
		scenario_items.append({"id": scenario, "label": SCENARIO_LABELS[scenario]})
	_scenarios.set_items(scenario_items)
	_scenarios.set_selected_id(_scenario)
	_expressions.activated.connect(_on_expressions_activated)
	_scenarios.activated.connect(_on_scenarios_activated)


func _bind_actions() -> void:
	_latest.pressed.connect(_on_latest_pressed)
	_pick_image_button.pressed.connect(_on_pick_image_pressed)
	_toggle_play_button.pressed.connect(_on_toggle_play_pressed)
	_send_button.pressed.connect(_on_send_pressed)
	files.bind(_picker)
	files.image_selected.connect(_on_files_image_selected)
	_input.send_requested.connect(_on_input_send_requested)
	_input.image_pasted.connect(_on_input_image_pasted)
	_input.text_changed.connect(_on_input_text_changed)


func _load_ratio() -> void:
	if settings.load_settings() == OK:
		var ratio_value: Variant = settings.get_value(
			SplitLayout.LAYOUT_SECTION, SplitLayout.RATIO_KEY, SplitLayout.DEFAULT_SPLIT_RATIO
		)
		_ratio = SplitLayout.normalize_ratio(ratio_value)


func _apply_scenario_argument() -> void:
	for argument in runtime.get_user_arguments():
		if argument.begins_with(SCENARIO_ARGUMENT):
			_change_scenario(argument.trim_prefix(SCENARIO_ARGUMENT))


func _handle_capture_argument_async() -> void:
	for argument in runtime.get_user_arguments():
		if not argument.begins_with(CAPTURE_ARGUMENT):
			continue
		await get_tree().create_timer(CAPTURE_DELAY_SECONDS).timeout
		if not is_inside_tree() or is_queued_for_deletion():
			return
		if not runtime.is_headless():
			await RenderingServer.frame_post_draw
			if not is_inside_tree() or is_queued_for_deletion():
				return
		var result := runtime.capture(get_viewport(), argument.trim_prefix(CAPTURE_ARGUMENT))
		get_tree().quit(0 if result == OK else 1)
		return


func _resize_split() -> void:
	if _is_layout_ready:
		SplitLayout.apply_ratio(_split, _avatar, _split.get_child(1) as Control, _ratio)


func _change_scenario(value: String) -> void:
	if value not in Session.SCENARIOS:
		return
	_image_presenter.close_confirmation(get_window())
	_scenario = value
	_scenarios.set_selected_id(value)
	_is_playing = false
	_avatar.set_mouth_openness(MOUTH_CLOSED)
	_images.clear()
	_session.select_scenario(value)


func _refresh_async() -> void:
	if not is_inside_tree() or is_queued_for_deletion():
		return
	if _is_refresh_pending:
		_should_refresh_again = true
		return
	_is_refresh_pending = true
	var bar := _scroll.get_v_scroll_bar()
	var should_follow := bar.value >= bar.max_value - bar.page - FOLLOW_THRESHOLD
	var previous := bar.value
	while true:
		_should_refresh_again = false
		_rebuild_messages()
		await get_tree().process_frame
		if not is_inside_tree() or is_queued_for_deletion():
			return
		await get_tree().process_frame
		if not is_inside_tree() or is_queued_for_deletion():
			return
		if not _should_refresh_again:
			break
	_is_refresh_pending = false
	if should_follow:
		_to_latest()
	else:
		_scroll.scroll_vertical = roundi(previous)
		_latest.visible = true


func _rebuild_messages() -> void:
	for child in _messages.get_children():
		if child == _empty:
			continue
		_messages.remove_child(child)
		child.queue_free()
	var messages := _session.get_messages()
	var empty_text := str(EMPTY_TEXTS.get(_scenario, ""))
	_empty.text = empty_text
	_empty.visible = messages.is_empty() and not empty_text.is_empty()
	for message in messages:
		var bubble := MessageBubbleScene.instantiate() as MessageBubble
		_messages.add_child(bubble)
		var id := str(message.get("id", ""))
		var visual: ImagePresentation = _images.get(id)
		if visual == null and message.has("image"):
			var texture := load(str(message.get("image", ""))) as Texture2D
			visual = ImagePresentation.create_from_texture(texture)
			_images[id] = visual
		bubble.configure(message, visual.texture if visual != null else null)
		bubble.image_opened.connect(_on_bubble_image_opened.bind(visual))
	_status.text = str(SCENARIO_STATUSES.get(_scenario, ""))


func _to_latest() -> void:
	_scroll.scroll_vertical = int(_scroll.get_v_scroll_bar().max_value)
	_latest.visible = false


func _send() -> void:
	var id := _session.submit_text(_input.text)
	if id.is_empty():
		return
	_input.clear()
	_settle_message_async(id)


func _settle_message_async(id: String) -> void:
	await get_tree().create_timer(SEND_SETTLE_DELAY_SECONDS).timeout
	if not is_inside_tree() or is_queued_for_deletion():
		return
	_session.settle(id, true)


func _open_image(visual: ImagePresentation, is_pending: bool) -> void:
	if visual == null or visual.texture == null:
		_status.text = "无法读取这张图片，请重新选择。"
		return
	_input.release_focus()
	var confirm := Callable()
	if is_pending:
		confirm = func(_current_frame: Texture2D) -> bool:
			var id := _session.submit_image()
			if id.is_empty():
				return false
			_images[id] = visual
			_session.settle(id, true)
			return true
	_image_presenter.open_image(get_window(), func() -> ImagePresentation: return visual, confirm)


func _on_expressions_activated(id: String) -> void:
	_avatar.apply_expression(id)


func _on_scenarios_activated(value: String) -> void:
	_change_scenario(value)


func _on_session_messages_changed() -> void:
	_refresh_async()


func _on_resized() -> void:
	_resize_split()


func _on_split_dragged(_offset: int) -> void:
	_ratio = SplitLayout.get_avatar_ratio(_split, _avatar)
	_resize_split.call_deferred()
	settings.set_value(SplitLayout.LAYOUT_SECTION, SplitLayout.RATIO_KEY, _ratio)
	if settings.save_settings() != OK:
		_status.text = "分区比例无法保存。"


func _on_latest_pressed() -> void:
	_to_latest()


func _on_pick_image_pressed() -> void:
	files.select_image()


func _on_toggle_play_pressed() -> void:
	_is_playing = not _is_playing
	_status.text = "模拟播放中 · 仅演示口型，无声音" if _is_playing else "模拟播放已停止"
	if not _is_playing:
		_avatar.set_mouth_openness(MOUTH_CLOSED)


func _on_send_pressed() -> void:
	_send()


func _on_input_send_requested() -> void:
	_send()


func _on_files_image_selected(result: Dictionary) -> void:
	if not bool(result.get("ok", false)):
		ErrorDialog.present(self, "文件选择器不可用或图片无法读取，请重试。")
		return
	var visual := result.get("visual") as ImagePresentation
	if visual == null:
		visual = ImagePresentation.create_from_texture(result.get("texture") as Texture2D)
	_open_image(visual, true)


func _on_input_image_pasted(image: Image) -> void:
	if image == null or image.is_empty():
		_status.text = "无法读取这张图片，请重新选择。"
		return
	_open_image(ImagePresentation.create_from_texture(ImageTexture.create_from_image(image)), true)


func _on_input_text_changed() -> void:
	var lines := _input.get_line_count()
	for line_index in _input.get_line_count():
		lines += _input.get_line_wrap_count(line_index)
	_input.custom_minimum_size.y = clampf(
		lines * INPUT_LINE_HEIGHT + INPUT_VERTICAL_PADDING, INPUT_MIN_HEIGHT, INPUT_MAX_HEIGHT,
	)


func _on_bubble_image_opened(texture: Texture2D, visual: ImagePresentation) -> void:
	_open_image(visual if visual != null else ImagePresentation.create_from_texture(texture), false)
