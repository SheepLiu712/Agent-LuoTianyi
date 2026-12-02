extends Window
@export var window_system: Resource = preload("res://src/platform/window_system.gd").new()
const StorageService = preload("res://src/storage/storage_service.gd")
const ErrorDialog = preload("res://src/ui/error_dialog.gd")
const ThemeTransition = preload("res://src/ui/theme_transition.gd")
const UiMotion = preload("res://src/ui/ui_motion.gd")
const ChatSettingsPage = preload("res://src/ui/chat_settings_page.gd")
const VoiceSettingsPage = preload("res://src/ui/voice_settings_page.gd")
const AvatarSettingsPage = preload("res://src/ui/avatar_settings_page.gd")
const WindowSettingsPage = preload("res://src/ui/window_settings_page.gd")
const AdvancedSettingsPage = preload("res://src/ui/advanced_settings_page.gd")
const SIDEBAR_TOGGLE_ICON := preload("res://assets/ui/icons/ui_sidebar_toggle.svg")
const SIDEBAR_EXPAND_ICON := preload("res://assets/ui/icons/ui_sidebar_expand.svg")
const SEARCH_ICON := preload("res://assets/ui/icons/ui_search.svg")
const ICON_CHAT := preload("res://assets/ui/icons/ui_chat.svg")
const ICON_VOICE := preload("res://assets/ui/icons/ui_volume.svg")
const ICON_AVATAR := preload("res://assets/ui/icons/ui_sparkle.svg")
const ICON_WINDOW := preload("res://assets/ui/icons/ui_layout.svg")
const ICON_ADVANCED := preload("res://assets/ui/icons/ui_sliders.svg")

const INK_ACTIVE := Color("1278ad")
const INK_NORMAL := Color("3f5563")
const INK_DISABLED := Color("9aaab5")
const NOTICE_SECONDS := {"saving": -1.0, "success": 2.0, "error": 8.0}
const DEFAULT_NOTICE_SECONDS := 2.0

const NAV_KEYWORDS := {
	"profile": "个人资料 头像 账号 服务器 地址 记住 自动登录 退出",
	"preferences": "相处模式 关系 表达风格 性格 关键词 上下文",
	"models": "模型配置 api key 模型 接口 json llm vlm tts",
	"style": "外观与主题 主题 深色 浅色 夜间 清透 扁平 强调色 气泡 壁纸 背景 模糊 遮罩 字体 字号 密度 缩略图 图标 emoji 动效",
	"chat": "聊天与输入 发送 快捷键 enter ctrl 粘贴 图片 预览 时间戳 分组 滚动 回到最新 快捷语 开场白",
	"voice": "语音播放 语音 自动播报 静音 音量 输出设备 耳机 倍速 暂停 试听",
	"avatar": "角色与 live2d 眼神 跟随 触摸 上报 未读 卡片 背景 称呼 标题 头像 帧率 fps 省电 缩放 偏移",
	"window": "窗口与布局 布局 左右 互换 专注 置顶 关闭 托盘 退出 缩放 dpi 窗口 分栏",
	"audio": "存储与缓存 缓存 容量 上限 目录 迁移 磁盘 清理 导入 导出 记忆 python",
	"advanced": "高级 调试 日志 弱网 超时 分页 保留 恢复默认",
}

const DIRTY_LABEL_MAP := [
	["preferences", "相处模式"],
	["models", "模型配置"],
	["style", "外观与主题"],
	["chat", "聊天与输入"],
	["voice", "语音播放"],
	["avatar", "角色与 Live2D"],
	["window", "窗口与布局"],
	["advanced", "高级"],
]

signal saving_finished(ok: bool)
signal logout_requested
signal reconnect_requested

var _preferences: Node
var _models: Node
var _executor: Node
var _clear_cache: Callable
var _storage_service: StorageService
var _cache_directory := ""
var _app_data_directory := ""
var _saving := false
var _close_after_save := false
var _notice_kind := ""
var _ui_style: RefCounted
var _avatar_source: Node
var _media_migration: Object
var _settings_store: Resource
var _scope := ""
var _current_page_key := "profile"
var _sidebar_compact := false
var _full_version := ""
var _mini_version := ""
var _agreement_loader: Callable
var _agreement_dialog: Window
var _data_transfer: Node
var _transfer_session_provider: Callable
var _release_info: Dictionary = {}
var _log: RefCounted
var _context: Dictionary = {}
var _client_prefs: RefCounted

var _search_wrap: PanelContainer
var _search_input: LineEdit
var _empty_label: Label
var _group_headers: Array[Label] = []
var _nav_tabs: Dictionary = {}
var _pane_nodes: Dictionary = {}
var _storage_pane: VBoxContainer
var _chat_page: Control
var _voice_page: Control
var _avatar_page: Control
var _window_page: Control
var _advanced_page: Control

@onready var _preferences_page = %PreferencesPage
@onready var _model_page = %ModelPage
@onready var _profile_page = %ProfilePage
@onready var _toast = %SaveToast
@onready var _content_scroll: ScrollContainer = %Content


func set_logger(logger: RefCounted) -> void:
	_log = logger
	if is_node_ready():
		%AudioPage.set_logger(_log)
		if _advanced_page != null:
			_advanced_page.setup(_client_prefs, _log)


func set_agreement_loader(loader: Callable) -> void:
	_agreement_loader = loader
	if is_node_ready():
		%UserAgreement.disabled = not loader.is_valid()


func set_avatar_source(source: Node) -> void:
	_avatar_source = source
	if is_node_ready():
		_profile_page.set_avatar_source(source)


func set_media_migration(migration: Object) -> void:
	_media_migration = migration
	if is_node_ready():
		%AudioPage.set_media_migration(migration)


func set_data_transfer(controller: Node, session_provider: Callable = Callable()) -> void:
	_data_transfer = controller
	_transfer_session_provider = session_provider
	if is_node_ready():
		%TransferPage.setup(controller, session_provider)


func set_session(session: Dictionary) -> void:
	if is_node_ready():
		%TransferPage.set_session(session)


func set_ui_style(ui_style: RefCounted) -> void:
	if _ui_style != null:
		if _ui_style.style_changed.is_connected(_apply_window_theme):
			_ui_style.style_changed.disconnect(_apply_window_theme)
		if _ui_style.has_signal("before_theme_transition") and _ui_style.before_theme_transition.is_connected(_on_before_theme_transition):
			_ui_style.before_theme_transition.disconnect(_on_before_theme_transition)
	_ui_style = ui_style
	if _ui_style != null:
		if not _ui_style.style_changed.is_connected(_apply_window_theme):
			_ui_style.style_changed.connect(_apply_window_theme)
		if _ui_style.has_signal("before_theme_transition") and not _ui_style.before_theme_transition.is_connected(_on_before_theme_transition):
			_ui_style.before_theme_transition.connect(_on_before_theme_transition)
	if is_node_ready() and _ui_style != null:
		_forward_ui_style()
		_apply_window_theme()


func _exit_tree() -> void:
	if _ui_style != null:
		if _ui_style.style_changed.is_connected(_apply_window_theme):
			_ui_style.style_changed.disconnect(_apply_window_theme)
		if _ui_style.has_signal("before_theme_transition") and _ui_style.before_theme_transition.is_connected(_on_before_theme_transition):
			_ui_style.before_theme_transition.disconnect(_on_before_theme_transition)


func _on_before_theme_transition(expand_new: bool, origin_vp: Viewport, origin_pos: Vector2) -> void:
	if not visible:
		return
	var origin := origin_pos if origin_vp == self else Vector2(-1.0, -1.0)
	ThemeTransition.begin_on_viewport(self, expand_new, origin, _ui_style)


func set_personalization_context(context: Dictionary) -> void:
	_context = context.duplicate(false)
	_client_prefs = context.get("preferences")
	if is_node_ready():
		_bind_personalization_context()


func set_release_info(info: Dictionary) -> void:
	_release_info = info.duplicate(true)
	if is_node_ready():
		_init_version_labels()


func set_cache_controller(controller: RefCounted) -> void:
	%AudioPage.set_cache_controller(controller)


func setup(
	preferences: Node,
	models: Node,
	executor: Node = null,
	clear_cache: Callable = Callable(),
	storage_service: StorageService = null,
	cache_directory: String = "",
	app_data_directory: String = "",
	settings_store: Resource = null,
	scope: String = "",
	data_transfer: Node = null
) -> void:
	_preferences = preferences
	_models = models
	_executor = executor
	_clear_cache = clear_cache
	_storage_service = storage_service
	_cache_directory = cache_directory
	_app_data_directory = app_data_directory
	_settings_store = settings_store
	_scope = scope
	_data_transfer = data_transfer


func _ready() -> void:
	_init_version_labels()
	_build_new_pages_and_sidebar()
	_bind_existing_pages()
	_bind_personalization_context()
	_bind_footer_and_dialogs()
	if _ui_style != null:
		_forward_ui_style()
		_apply_window_theme()
	UiMotion.bind_interactive_cursors(self)
	UiMotion.bind_tactile_press(%SaveAll, func(): return _ui_style)
	set_sidebar_compact(false)
	_sync_dirty_state()
	select_page("profile")


func _build_new_pages_and_sidebar() -> void:
	var sections := get_node("Body/Pages/PagesArea/RightColumn/Content/PageMargin/Sections") as VBoxContainer
	sections.add_theme_constant_override("separation", 0)
	_chat_page = ChatSettingsPage.new()
	_chat_page.name = "ChatSettingsPage"
	_chat_page.dirty_changed.connect(_sync_dirty_state)
	sections.add_child(_chat_page)
	_voice_page = VoiceSettingsPage.new()
	_voice_page.name = "VoiceSettingsPage"
	_voice_page.dirty_changed.connect(_sync_dirty_state)
	sections.add_child(_voice_page)
	_avatar_page = AvatarSettingsPage.new()
	_avatar_page.name = "AvatarSettingsPage"
	_avatar_page.dirty_changed.connect(_sync_dirty_state)
	sections.add_child(_avatar_page)
	_window_page = WindowSettingsPage.new()
	_window_page.name = "WindowSettingsPage"
	_window_page.dirty_changed.connect(_sync_dirty_state)
	_window_page.layout_reset_done.connect(func(): _notify("已重置窗口与分栏布局。", "success"))
	sections.add_child(_window_page)
	_storage_pane = VBoxContainer.new()
	_storage_pane.name = "StoragePane"
	_storage_pane.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	_storage_pane.add_theme_constant_override("separation", 20)
	sections.add_child(_storage_pane)
	%AudioPage.reparent(_storage_pane)
	%TransferPage.reparent(_storage_pane)
	_advanced_page = AdvancedSettingsPage.new()
	_advanced_page.name = "AdvancedSettingsPage"
	_advanced_page.dirty_changed.connect(_sync_dirty_state)
	_advanced_page.open_logs_requested.connect(_on_open_logs_requested)
	_advanced_page.reset_all_requested.connect(_on_reset_all_requested)
	sections.add_child(_advanced_page)
	_pane_nodes = {
		"profile": _profile_page,
		"preferences": _preferences_page,
		"models": _model_page,
		"style": %StylePage,
		"chat": _chat_page,
		"voice": _voice_page,
		"avatar": _avatar_page,
		"window": _window_page,
		"audio": _storage_pane,
		"advanced": _advanced_page,
	}
	_rebuild_sidebar_navigation()


func _rebuild_sidebar_navigation() -> void:
	var nav_col := get_node("Body/Pages/Sidebar/SidebarMargin/NavColumn") as VBoxContainer
	var head_gap := nav_col.get_node("HeadGap")
	_build_sidebar_search(nav_col, head_gap.get_index() + 1)
	_set_tab_label(%StyleTab, "外观与主题")
	_set_tab_label(%AudioTab, "存储与缓存")
	%TransferTab.visible = false
	var chat_tab := _clone_nav_tab("ChatTab", "聊天与输入", ICON_CHAT)
	var voice_tab := _clone_nav_tab("VoiceTab", "语音播放", ICON_VOICE)
	var avatar_tab := _clone_nav_tab("AvatarTab", "角色与 Live2D", ICON_AVATAR)
	var window_tab := _clone_nav_tab("WindowTab", "窗口与布局", ICON_WINDOW)
	var adv_tab := _clone_nav_tab("AdvancedTab", "高级", ICON_ADVANCED)
	_nav_tabs = {
		"profile": %ProfileTab, "preferences": %PreferencesTab, "models": %ModelsTab,
		"style": %StyleTab, "chat": chat_tab, "voice": voice_tab, "avatar": avatar_tab,
		"window": window_tab, "audio": %AudioTab, "advanced": adv_tab,
	}
	var g1 := _make_group_header("账户与陪伴")
	var g2 := _make_group_header("个性化")
	var g3 := _make_group_header("桌面与系统")
	_group_headers = [g1, g2, g3]
	_empty_label = Label.new()
	_empty_label.text = "没有匹配的设置"
	_empty_label.visible = false
	_empty_label.add_theme_font_size_override("font_size", 12)
	_empty_label.add_theme_color_override("font_color", Color("526470"))
	var ordered: Array[Control] = [
		g1, %ProfileTab, %PreferencesTab, %ModelsTab,
		g2, %StyleTab, chat_tab, voice_tab, avatar_tab,
		g3, window_tab, %AudioTab, adv_tab, _empty_label,
	]
	var insert_at := _search_wrap.get_index() + 1
	for item in ordered:
		if item.get_parent() == null:
			nav_col.add_child(item)
		nav_col.move_child(item, insert_at)
		insert_at += 1
	for tab in [chat_tab, voice_tab, avatar_tab, window_tab, adv_tab]:
		tab.owner = self
		tab.unique_name_in_owner = true
	for key: String in _nav_tabs:
		var tab: Button = _nav_tabs[key]
		tab.pressed.connect(func(): select_page(key))


func _build_sidebar_search(nav_col: VBoxContainer, index: int) -> void:
	_search_wrap = PanelContainer.new()
	_search_wrap.name = "SidebarSearchWrap"
	var box := StyleBoxFlat.new()
	box.bg_color = Color.WHITE
	box.set_border_width_all(1)
	box.border_color = Color("dbe7f0")
	box.set_corner_radius_all(6)
	box.content_margin_left = 10.0
	box.content_margin_right = 8.0
	box.content_margin_top = 4.0
	box.content_margin_bottom = 4.0
	_search_wrap.add_theme_stylebox_override("panel", box)
	var row := HBoxContainer.new()
	row.add_theme_constant_override("separation", 6)
	_search_wrap.add_child(row)
	var ico := TextureRect.new()
	ico.texture = SEARCH_ICON
	ico.modulate = Color("526470")
	ico.custom_minimum_size = Vector2(15, 15)
	ico.size_flags_vertical = Control.SIZE_SHRINK_CENTER
	ico.expand_mode = TextureRect.EXPAND_IGNORE_SIZE
	ico.stretch_mode = TextureRect.STRETCH_KEEP_ASPECT_CENTERED
	row.add_child(ico)
	_search_input = LineEdit.new()
	_search_input.name = "SidebarSearch"
	_search_input.placeholder_text = "搜索设置"
	_search_input.flat = true
	_search_input.clear_button_enabled = true
	_search_input.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	_search_input.add_theme_font_size_override("font_size", 12)
	_search_input.text_changed.connect(_on_search_changed)
	row.add_child(_search_input)
	nav_col.add_child(_search_wrap)
	nav_col.move_child(_search_wrap, index)
	_search_input.owner = self
	_search_input.unique_name_in_owner = true


func _make_group_header(text: String) -> Label:
	var lbl := Label.new()
	lbl.text = text
	lbl.add_theme_font_size_override("font_size", 11)
	lbl.add_theme_color_override("font_color", Color("526470"))
	lbl.custom_minimum_size = Vector2(0, 22)
	lbl.vertical_alignment = VERTICAL_ALIGNMENT_BOTTOM
	return lbl


func _clone_nav_tab(node_name: String, label: String, icon_tex: Texture2D) -> Button:
	var tab := %StyleTab.duplicate() as Button
	tab.name = node_name
	tab.tooltip_text = label
	tab.disabled = false
	tab.button_pressed = false
	(tab.get_node("Row/Icon") as TextureRect).texture = icon_tex
	(tab.get_node("Row/Text") as Label).text = label
	(tab.get_node("DirtyDot") as Control).visible = false
	return tab


func _set_tab_label(tab: Button, text: String) -> void:
	tab.tooltip_text = text
	(tab.get_node("Row/Text") as Label).text = text


func _bind_existing_pages() -> void:
	_profile_page.set_avatar_source(_avatar_source)
	_profile_page.logout_requested.connect(func(): logout_requested.emit())
	_preferences_page.setup(_preferences)
	_model_page.setup(_models, _executor)
	%AudioPage.setup(_clear_cache, _storage_service, _cache_directory, _media_migration, _app_data_directory, _settings_store, _scope)
	if _log != null:
		%AudioPage.set_logger(_log)
	%TransferPage.setup(_data_transfer, _transfer_session_provider)
	%TransferPage.reconnect_requested.connect(func(): reconnect_requested.emit())
	%PreferencesTab.disabled = _preferences == null
	%ModelsTab.disabled = _models == null
	%StyleTab.disabled = _ui_style == null
	_preferences_page.dirty_changed.connect(_sync_dirty_state)
	_model_page.dirty_changed.connect(_sync_dirty_state)
	%StylePage.dirty_changed.connect(_sync_dirty_state)


func _bind_personalization_context() -> void:
	var assets: RefCounted = _context.get("local_assets")
	var acc_session: Node = _context.get("account_session")
	var chat_session: Node = _context.get("chat_session")
	var audio_devs: Resource = _context.get("audio_devices")
	if _profile_page.has_method("set_account_session"):
		_profile_page.set_account_session(acc_session)
	if %StylePage.has_method("setup_personalization"):
		%StylePage.setup_personalization(_client_prefs, assets)
	_chat_page.setup(_client_prefs)
	_voice_page.setup(_client_prefs, chat_session, audio_devs)
	_avatar_page.setup(_client_prefs, assets, _context.get("get_avatar_framing", Callable()), _context.get("reset_avatar_framing", Callable()))
	_window_page.setup(_client_prefs, _context.get("reset_window_layout", Callable()))
	if %AudioPage.has_method("setup_storage_controls"):
		%AudioPage.setup_storage_controls(_client_prefs, _context.get("apply_cache_limit", Callable()), _context.get("apply_media_root", Callable()))
	_advanced_page.setup(_client_prefs, _log)


func _bind_footer_and_dialogs() -> void:
	%SidebarToggle.pressed.connect(func(): set_sidebar_compact(not _sidebar_compact))
	%SaveAll.pressed.connect(save_changes)
	%DiscardAll.pressed.connect(_discard_all)
	%CloseSettings.pressed.connect(func(): close_requested.emit())
	%UserAgreement.disabled = not _agreement_loader.is_valid()
	%UserAgreement.pressed.connect(_open_agreement)
	close_requested.connect(_request_close)
	%UnsavedDialog.confirmed.connect(queue_free)
	%UnsavedDialog.custom_action.connect(func(action):
		if action == "save":
			%UnsavedDialog.hide()
			_close_after_save = true
			save_changes())


func _forward_ui_style() -> void:
	var targets := [
		%StylePage, %SaveToast, %PreferencesPage, %ModelPage, %AudioPage,
		%ProfilePage, %TransferPage, _chat_page, _voice_page, _avatar_page,
		_window_page, _advanced_page,
	]
	for node in targets:
		if node != null and node.has_method("set_ui_style"):
			node.set_ui_style(_ui_style)


func _apply_window_theme() -> void:
	if _ui_style == null or not is_node_ready():
		return
	var dark := _is_dark_mode()
	var palette := _active_palette()
	_apply_shell_and_sidebar_theme(dark)
	_apply_pages_theme(palette, dark)
	_update_tabs(_current_page_key)


func _is_dark_mode() -> bool:
	return _ui_style != null and _ui_style.has_method("is_dark") and _ui_style.is_dark()


func _active_palette() -> Dictionary:
	if _ui_style != null and _ui_style.has_method("accent_palette"):
		return _ui_style.accent_palette()
	return {"accent": Color("66ccff"), "deep": INK_ACTIVE, "soft": Color("e6f6ff")}


func _apply_shell_and_sidebar_theme(dark: bool) -> void:
	var body_box := get_node("Body").get_theme_stylebox("panel").duplicate() as StyleBoxFlat
	body_box.bg_color = Color("131d25") if dark else Color("f2f8fc")
	get_node("Body").add_theme_stylebox_override("panel", body_box)
	var side_box := %Sidebar.get_theme_stylebox("panel").duplicate() as StyleBoxFlat
	side_box.bg_color = Color("18242e") if dark else Color("e8f2f8")
	side_box.border_color = Color("293a47") if dark else Color("dbe7f0")
	%Sidebar.add_theme_stylebox_override("panel", side_box)
	if _search_wrap != null:
		var sbox := _search_wrap.get_theme_stylebox("panel") as StyleBoxFlat
		sbox.bg_color = Color("1e2c38") if dark else Color.WHITE
		sbox.border_color = Color("314554") if dark else Color("dbe7f0")
	for grp in _group_headers:
		grp.add_theme_color_override("font_color", Color("8ca3b3") if dark else Color("526470"))


func _apply_pages_theme(palette: Dictionary, dark: bool) -> void:
	for node in [_profile_page, %StylePage, _chat_page, _voice_page, _avatar_page, _window_page, %AudioPage, _advanced_page]:
		if node != null and node.has_method("apply_theme_palette"):
			node.apply_theme_palette(palette, dark)


func _on_search_changed(query: String) -> void:
	var q := query.strip_edges().to_lower()
	var any_hit := false
	var first_hit := ""
	for key: String in _nav_tabs:
		var tab: Button = _nav_tabs[key]
		var haystack := str(NAV_KEYWORDS.get(key, key)).to_lower()
		var hit := q.is_empty() or haystack.contains(q)
		tab.visible = hit
		if hit:
			any_hit = true
			if first_hit.is_empty():
				first_hit = key
	for grp in _group_headers:
		grp.visible = q.is_empty() and not _sidebar_compact
	_empty_label.visible = not any_hit and not _sidebar_compact
	if not q.is_empty() and not first_hit.is_empty():
		select_page(first_hit)


func _open_agreement() -> void:
	if not _agreement_loader.is_valid():
		return
	if is_instance_valid(_agreement_dialog):
		if _agreement_dialog.mode == Window.MODE_MINIMIZED:
			_agreement_dialog.mode = Window.MODE_WINDOWED
		_agreement_dialog.show()
		_agreement_dialog.grab_focus()
		return
	_agreement_dialog = preload("res://scenes/ui/windows/agreement_dialog.tscn").instantiate()
	_agreement_dialog.setup(_agreement_loader)
	if _ui_style != null and _agreement_dialog.has_method("set_ui_style"):
		_agreement_dialog.set_ui_style(_ui_style)
	add_child(_agreement_dialog)
	_agreement_dialog.closed.connect(func(_accepted):
		_agreement_dialog.queue_free()
		_agreement_dialog = null)
	_agreement_dialog.open()


func _init_version_labels() -> void:
	var ver := str(_release_info.get("version", "")).strip_edges()
	if ver.is_empty():
		ver = str(ProjectSettings.get_setting("application/config/version", ""))
	_full_version = "AgentLuo v" + ver
	var parts := ver.split(".")
	_mini_version = "v" + ".".join(parts.slice(0, mini(2, parts.size())))
	%VersionLabel.text = _full_version


func set_sidebar_compact(compact: bool) -> void:
	_sidebar_compact = compact
	if not is_node_ready():
		return
	%Sidebar.custom_minimum_size.x = 64.0 if compact else 216.0
	var margin_x := 10 if compact else 12
	%SidebarMargin.add_theme_constant_override("margin_left", margin_x)
	%SidebarMargin.add_theme_constant_override("margin_right", margin_x)
	%SidebarTitle.visible = not compact
	%SidebarTitlePad.visible = not compact
	%SidebarToggle.icon = SIDEBAR_EXPAND_ICON if compact else SIDEBAR_TOGGLE_ICON
	_apply_sidebar_chrome_compact(compact)
	for tab in _nav_tabs.values():
		_apply_tab_compact_state(tab, compact)


func _apply_sidebar_chrome_compact(compact: bool) -> void:
	if _search_wrap != null:
		_search_wrap.visible = not compact
	var query_empty := _search_input == null or _search_input.text.strip_edges().is_empty()
	for grp in _group_headers:
		grp.visible = not compact and query_empty
	%VersionMargin.add_theme_constant_override("margin_left", 0 if compact else 10)
	%VersionMargin.add_theme_constant_override("margin_right", 0 if compact else 10)
	%VersionLabel.text = _mini_version if compact else _full_version
	%VersionLabel.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER if compact else HORIZONTAL_ALIGNMENT_LEFT


func _apply_tab_compact_state(tab: Button, compact: bool) -> void:
	tab.custom_minimum_size = Vector2(42, 42) if compact else Vector2(0, 36)
	tab.size_flags_horizontal = Control.SIZE_SHRINK_CENTER if compact else Control.SIZE_FILL
	var row := tab.get_node("Row") as HBoxContainer
	row.alignment = BoxContainer.ALIGNMENT_CENTER if compact else BoxContainer.ALIGNMENT_BEGIN
	row.offset_left = 0.0 if compact else 10.0
	row.offset_right = 0.0 if compact else -10.0
	(row.get_node("Text") as Label).visible = not compact
	var dot := tab.get_node("DirtyDot") as Control
	if compact:
		dot.set_anchors_preset(Control.PRESET_TOP_RIGHT)
		dot.offset_left = -13.0
		dot.offset_right = -6.0
		dot.offset_top = 6.0
		dot.offset_bottom = 13.0
	else:
		dot.set_anchors_preset(Control.PRESET_CENTER_RIGHT)
		dot.offset_left = -17.0
		dot.offset_right = -10.0
		dot.offset_top = -3.5
		dot.offset_bottom = 3.5


func select_page(page: String) -> void:
	var scroll_to_transfer := page == "transfer"
	var target_key := "audio" if scroll_to_transfer else page
	if not _pane_nodes.has(target_key):
		return
	_current_page_key = target_key
	for key: String in _pane_nodes:
		(_pane_nodes[key] as Control).visible = key == target_key
	_update_tabs(target_key)
	_focus_selected_page(target_key, scroll_to_transfer)


func _focus_selected_page(target_key: String, scroll_to_transfer: bool) -> void:
	if scroll_to_transfer:
		%TransferTab.set_pressed_no_signal(true)
		_scroll_to_transfer.call_deferred()
	else:
		_content_scroll.scroll_vertical = 0
	if target_key == "preferences" and _preferences_page != null:
		_preferences_page.retry_if_failed()
	elif target_key == "avatar" and _avatar_page != null:
		_avatar_page.refresh_framing()
	elif target_key == "advanced" and _advanced_page != null:
		_advanced_page.refresh_log_stats()


func _scroll_to_transfer() -> void:
	if is_instance_valid(%TransferPage) and is_instance_valid(_content_scroll):
		_content_scroll.ensure_control_visible(%TransferPage)


func _update_tabs(page: String) -> void:
	var dark := _is_dark_mode()
	var active_ink: Color = Color("8cd8ff") if dark else _active_palette().get("deep", INK_ACTIVE)
	var normal_ink := Color("a8bcc9") if dark else INK_NORMAL
	for key: String in _nav_tabs:
		_apply_tab_visual(_nav_tabs[key], key == page, active_ink, normal_ink)


func _apply_tab_visual(tab: Button, selected: bool, active_ink: Color, normal_ink: Color) -> void:
	if tab.button_pressed != selected:
		tab.button_pressed = selected
	var tint := INK_DISABLED if tab.disabled else (active_ink if selected else normal_ink)
	var row := tab.get_node("Row")
	(row.get_node("Icon") as TextureRect).modulate = tint
	(row.get_node("Text") as Label).add_theme_color_override("font_color", tint)


func open() -> void:
	_sync_dirty_state()
	if is_node_ready():
		%TransferPage.refresh_session()
		if _avatar_page != null:
			_avatar_page.refresh_framing()
		if _advanced_page != null:
			_advanced_page.refresh_log_stats()
	%Chrome.open_window()


func _dirty_sections() -> Dictionary:
	return {
		"preferences": _preferences_page.is_dirty(),
		"models": _model_page.is_dirty(),
		"style": _ui_style != null and %StylePage.ui_style_dirty(),
		"chat": _chat_page != null and _chat_page.is_dirty(),
		"voice": _voice_page != null and _voice_page.is_dirty(),
		"avatar": _avatar_page != null and _avatar_page.is_dirty(),
		"window": _window_page != null and _window_page.is_dirty(),
		"advanced": _advanced_page != null and _advanced_page.is_dirty(),
	}


func _dirty_labels(section_dirty: Dictionary) -> Array[String]:
	var labels: Array[String] = []
	for item in DIRTY_LABEL_MAP:
		if bool(section_dirty.get(item[0], false)):
			labels.append(item[1])
	return labels


func _can_sync_dirty_state() -> bool:
	return is_node_ready() and is_inside_tree() and not is_queued_for_deletion() and not _nav_tabs.is_empty()


func _sync_dirty_state() -> void:
	if not _can_sync_dirty_state():
		return
	var section_dirty := _dirty_sections()
	for key: String in _nav_tabs:
		var dot := _nav_tabs[key].get_node("DirtyDot") as Control
		dot.visible = bool(section_dirty.get(key, false))
	var dirty_labels := _dirty_labels(section_dirty)
	var dirty := _saving or not dirty_labels.is_empty()
	%UnsavedBarWrap.visible = dirty
	%CloseBar.visible = not dirty
	%SaveAll.disabled = _saving or dirty_labels.is_empty()
	%DiscardAll.disabled = _saving or dirty_labels.is_empty()
	%UnsavedSummary.text = "正在保存修改…" if _saving else ("%d 项页面有修改未保存 · %s" % [dirty_labels.size(), "、".join(dirty_labels)] if not dirty_labels.is_empty() else "")
	_clear_success_notice(dirty)


func _discard_all() -> void:
	if _saving:
		return
	_preferences_page.discard_changes()
	_model_page.discard_changes()
	if _ui_style != null:
		%StylePage.discard_ui_style()
	for page in [_chat_page, _voice_page, _avatar_page, _window_page, _advanced_page]:
		if page != null:
			page.discard_changes()
	_sync_dirty_state()


func _on_open_logs_requested() -> void:
	var opener: Variant = _context.get("open_logs")
	if opener is Callable and opener.is_valid():
		opener.call()


func _on_reset_all_requested() -> void:
	if _client_prefs == null:
		return
	var err: Error = _client_prefs.reset_all()
	if err != OK:
		ErrorDialog.present(self, "恢复默认设置失败，请重试。")
		return
	if _ui_style != null and _ui_style.has_method("sync_from_preferences"):
		_ui_style.sync_from_preferences(_client_prefs)
	%StylePage.discard_ui_style()
	for page in [_chat_page, _voice_page, _avatar_page, _window_page, _advanced_page]:
		if page != null:
			page.refresh_from_preferences()
	_sync_dirty_state()
	_notify("已恢复全部默认设置。", "success")


func is_dirty() -> bool:
	if _saving:
		return true
	var sections := _dirty_sections()
	for value in sections.values():
		if bool(value):
			return true
	return false


func is_saving() -> bool:
	return _saving


func is_data_settled() -> bool:
	return _preferences_page.is_data_settled() and _model_page.is_data_settled()


func _request_close() -> void:
	if is_instance_valid(_agreement_dialog):
		_agreement_dialog.request_close()
	if _saving:
		_close_after_save = true
	elif is_dirty():
		%UnsavedDialog.popup_centered()
		%UnsavedDialog.get_cancel_button().grab_focus()
	else:
		hide()


func save_changes() -> Dictionary:
	if _saving:
		return {"ok": false, "results": [{"section": "settings", "id": "设置", "code": "BUSY", "ok": false}]}
	var validation: Dictionary = _model_page.validate_changes()
	if not validation.ok:
		_close_after_save = false
		select_page("models")
		_report(validation.results)
		return validation
	_saving = true
	_sync_dirty_state()
	%BusyBlocker.show()
	%BusyBlocker.grab_focus()
	_notify("正在保存全部修改…", "saving")
	if _ui_style != null and %StylePage.ui_style_dirty() and _ui_style.has_method("set_transition_origin"):
		var save_btn := %SaveAll as Control
		var save_origin: Vector2 = save_btn.get_global_rect().get_center() if save_btn.visible else Vector2(size) * 0.5
		_ui_style.set_transition_origin(self, save_origin)
	var outcome := await _execute_all_saves(validation)
	_saving = false
	%BusyBlocker.hide()
	_report(outcome.results)
	_sync_dirty_state()
	var should_close := _close_after_save and bool(outcome.ok) and not is_dirty()
	_close_after_save = false
	saving_finished.emit(bool(outcome.ok))
	if should_close:
		queue_free()
	return outcome


func _execute_all_saves(validation: Dictionary) -> Dictionary:
	var results: Array = []
	var ok := true
	var async_results := [
		await _model_page.save_changes(validation),
		await _preferences_page.save_changes(),
		await %StylePage.save_ui_style() if _ui_style != null else {"ok": true, "results": []},
	]
	for res in async_results:
		results.append_array(res.results)
		ok = ok and bool(res.ok)
	for page in [_chat_page, _voice_page, _avatar_page, _window_page, _advanced_page]:
		if page != null:
			var page_res: Dictionary = page.save_changes()
			results.append_array(page_res.results)
			ok = ok and bool(page_res.ok)
	return {"ok": ok, "results": results}


func _report(results: Array) -> void:
	var failures := 0
	var successes := 0
	var messages: Array[String] = []
	for result in results:
		if result.ok:
			successes += 1
		else:
			failures += 1
			if result.get("message") is String and not str(result.message).is_empty():
				messages.append(str(result.message))
	if failures == 0:
		_notify("全部修改已保存。", "success")
	else:
		_notify("", "")
		for text in messages:
			ErrorDialog.present(self, text)
		if messages.size() < failures:
			ErrorDialog.present(self, "已保存 %d 项；%d 项未保存，修改仍保留在本次会话。" % [successes, failures])


func _clear_success_notice(dirty: bool) -> void:
	if _notice_kind != "success" or not dirty or _saving:
		return
	_notify("", "")


func _notify(text: String, kind: String) -> void:
	_notice_kind = kind
	if text.is_empty():
		_toast.clear()
		return
	var visual: String = str({"success": "success", "error": "error", "saving": "progress"}.get(kind, "info"))
	_toast.show_kind(text, visual, float(NOTICE_SECONDS.get(kind, DEFAULT_NOTICE_SECONDS)))


func _input(event: InputEvent) -> void:
	if visible and event.is_action_pressed("ui_cancel"):
		get_viewport().set_input_as_handled()
		_request_close()
		return
	if _saving and event is InputEventKey:
		get_viewport().set_input_as_handled()
