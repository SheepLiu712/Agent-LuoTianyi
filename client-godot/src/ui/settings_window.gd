extends Window

## 顶层设置窗口：装配设置页、汇总脏状态并串行保存本地设置。

signal flush_finished(ok: bool)
signal logout_requested
signal reconnect_requested

const WindowSystem = preload("res://src/platform/window_system.gd")
const DEFAULT_WINDOW_SYSTEM = preload("res://resources/platform/platform_window_system.tres")
const AudioDeviceService = preload("res://src/platform/audio_device_service.gd")
const AccountStore = preload("res://src/storage/account_store.gd")
const SettingsStore = preload("res://src/storage/settings_store.gd")
const MigrationPort = preload("res://src/storage/python_media_migration_port.gd")
const CacheSettingsController = preload("res://src/session/cache_settings_controller.gd")
const ToastOverlay = preload("res://src/ui/toast_overlay.gd")
const AgreementDialog = preload("res://src/ui/agreement_dialog.gd")
const AgreementDialogScene = preload("res://scenes/ui/windows/agreement_dialog.tscn")
const ErrorDialog = preload("res://src/ui/error_dialog.gd")
const ThemeTransition = preload("res://src/ui/theme_transition.gd")
const UiMotion = preload("res://src/ui/ui_motion.gd")
const ModelPage = preload("res://src/ui/model_page.gd")
const PreferencesPage = preload("res://src/ui/preferences_page.gd")
const ProfilePage = preload("res://src/ui/profile_page.gd")
const ModelSettingsController = preload("res://src/session/model_settings_controller.gd")
const ModelExecutor = preload("res://src/session/model_executor.gd")
const PreferencesController = preload("res://src/session/preferences_controller.gd")
const AvatarSync = preload("res://src/session/avatar_sync.gd")
const AccountSession = preload("res://src/session/account_session.gd")
const LocalAssetStore = preload("res://src/storage/local_asset_store.gd")
const ClientPreferences = preload("res://src/application/client_preferences.gd")
const ClientLog = preload("res://src/logging/client_log.gd")
const UiStyleController = preload("res://src/application/ui_style_controller.gd")
const Tokens = preload("res://src/ui/design_tokens.gd")
const ChatSession = preload("res://src/session/chat_session.gd")
const ChatSettingsPage = preload("res://src/ui/chat_settings_page.gd")
const VoiceSettingsPage = preload("res://src/ui/voice_settings_page.gd")
const AvatarSettingsPage = preload("res://src/ui/avatar_settings_page.gd")
const WindowSettingsPage = preload("res://src/ui/window_settings_page.gd")
const AdvancedSettingsPage = preload("res://src/ui/advanced_settings_page.gd")
const AppearancePage = preload("res://src/ui/appearance_page.gd")
const DataTransferPage = preload("res://src/ui/data_transfer_page.gd")
const DataTransferController = preload("res://src/session/data_transfer_controller.gd")
const StoragePage = preload("res://src/ui/storage_settings_page.gd")
const SEARCH_ICON := preload("res://assets/ui/icons/ui_search.svg")
const ICON_CHAT := preload("res://assets/ui/icons/ui_chat.svg")
const ICON_VOICE := preload("res://assets/ui/icons/ui_volume.svg")
const ICON_AVATAR := preload("res://assets/ui/icons/ui_sparkle.svg")
const ICON_WINDOW := preload("res://assets/ui/icons/ui_layout.svg")
const ICON_ADVANCED := preload("res://assets/ui/icons/ui_sliders.svg")

const PAGE_PROFILE := "profile"
const PAGE_PREFERENCES := PreferencesPage.SECTION_ID
const PAGE_MODELS := ModelPage.SECTION_ID
const PAGE_STYLE := "style"
const PAGE_CHAT := "chat"
const PAGE_VOICE := "voice"
const PAGE_AVATAR := "avatar"
const PAGE_WINDOW := "window"
const PAGE_STORAGE := "storage"
const PAGE_ADVANCED := "advanced"
const NOTICE_KIND_SUCCESS := "success"
const NOTICE_KIND_ERROR := "error"
const NOTICE_KIND_INFO := "info"
const MINI_VERSION_PART_COUNT := 2
const SIDEBAR_WIDTH_COMPACT := 64.0
const SIDEBAR_WIDTH_EXPANDED := 216.0
const SIDEBAR_MARGIN_COMPACT := 10
const SIDEBAR_MARGIN_EXPANDED := 12
const MUTED_INK := Color("526470")
const SIDEBAR_BORDER := Color("dbe7f0")
const DEFAULT_ACCENT := Color("66ccff")
const DEFAULT_SOFT := Color("e6f6ff")

const INK_ACTIVE := Color("1278ad")
const INK_NORMAL := Color("3f5563")
const INK_DISABLED := Color("9aaab5")
const NOTICE_SECONDS: Dictionary[String, float] = {
	NOTICE_KIND_SUCCESS: ToastOverlay.DEFAULT_SECONDS,
	NOTICE_KIND_ERROR: ToastOverlay.DEFAULT_SECONDS,
}
const DEFAULT_NOTICE_SECONDS := ToastOverlay.DEFAULT_SECONDS

const NAV_KEYWORDS: Dictionary[String, String] = {
	PAGE_PROFILE: "个人资料 头像 账号 服务器 地址 记住 自动登录 退出",
	PAGE_PREFERENCES: "相处模式 关系 表达风格 性格 关键词 上下文",
	PAGE_MODELS: "模型配置 api key 模型 接口 json llm vlm tts",
	PAGE_STYLE: "外观与主题 主题 日间 夜间 1d2a35 清透 扁平 强调色 壁纸 背景 模糊 遮罩 字体 字号 密度 缩略图 动效",
	PAGE_CHAT: "聊天与输入 发送 快捷键 enter ctrl 粘贴 图片 预览 时间戳 分组 滚动 回到最新 快捷语 开场白",
	PAGE_VOICE: "语音播放 语音 自动播报 静音 音量 输出设备 耳机 倍速 暂停 试听",
	PAGE_AVATAR: "角色与 live2d 眼神 跟随 触摸 上报 未读 卡片 背景 称呼 标题 头像 帧率 fps 省电 缩放 偏移",
	PAGE_WINDOW: "窗口与布局 布局 左右 互换 专注 置顶 关闭 托盘 退出 缩放 dpi 窗口 分栏",
	PAGE_STORAGE: "存储与缓存 缓存 容量 上限 目录 迁移 磁盘 清理 导入 导出 记忆 python",
	PAGE_ADVANCED: "高级 调试 日志 弱网 超时 分页 保留 恢复默认 实验 Q弹",
}

const NAV_ICON_NAMES: Dictionary[String, String] = {
	PAGE_PROFILE: "ui_user",
	PAGE_PREFERENCES: "ui_heart",
	PAGE_MODELS: "ui_cpu",
	PAGE_STYLE: "ui_palette",
	PAGE_CHAT: "ui_chat",
	PAGE_VOICE: "ui_volume",
	PAGE_AVATAR: "ui_sparkle",
	PAGE_WINDOW: "ui_layout",
	PAGE_STORAGE: "ui_database",
	PAGE_ADVANCED: "ui_sliders",
}

var _preferences: PreferencesController
var _models: ModelSettingsController
var _executor: ModelExecutor
var _clear_cache: Callable
var _storage_service: AccountStore
var _cache_controller: CacheSettingsController
var _cache_directory := ""
var _app_data_directory := ""
var _is_flushing := false
var _ui_style: UiStyleController
var _avatar_source: AvatarSync
var _media_migration: MigrationPort
var _settings_store: SettingsStore
var _scope := ""
var _current_page_key := PAGE_PROFILE
var _is_sidebar_compact := false
var _full_version := ""
var _mini_version := ""
var _agreement_loader: Callable
var _agreement_dialog: AgreementDialog
var _data_transfer: DataTransferController
var _transfer_session_provider: Callable
var _release_info: Dictionary = {}
var _log: ClientLog
var _context: Dictionary = {}
var _client_prefs: ClientPreferences
var _window_system: WindowSystem = DEFAULT_WINDOW_SYSTEM.duplicate()

var _search_wrap: PanelContainer
var _search_input: LineEdit
var _search_icon: TextureRect
var _empty_label: Label
var _group_headers: Array[Label] = []
var _nav_tabs: Dictionary[String, Button] = {}
var _pane_nodes: Dictionary[String, Control] = {}
var _storage_pane: VBoxContainer
var _chat_page: ChatSettingsPage
var _voice_page: VoiceSettingsPage
var _avatar_page: AvatarSettingsPage
var _window_page: WindowSettingsPage
var _advanced_page: AdvancedSettingsPage

@onready var _preferences_page: PreferencesPage = %PreferencesPage
@onready var _model_page: ModelPage = %ModelPage
@onready var _profile_page: ProfilePage = %ProfilePage
@onready var _appearance_page: AppearancePage = %AppearancePage
@onready var _data_transfer_page: DataTransferPage = %DataTransferPage
@onready var _storage_page: StoragePage = %StoragePage
@onready var _toast: ToastOverlay = %SaveToast
@onready var _content_scroll: ScrollContainer = %Content


## 将设置日志器转发给存储页、高级页和窗口宿主适配器。
func set_logger(logger: ClientLog) -> void:
	_log = logger
	%Chrome.set_logger(_log)
	if is_node_ready():
		_storage_page.set_logger(_log)
		if _advanced_page != null:
			_advanced_page.setup(_client_prefs, _log)


## 注入用户协议正文加载器；无效 Callable 会禁用协议按钮。
func set_agreement_loader(loader: Callable) -> void:
	_agreement_loader = loader
	if is_node_ready():
		%UserAgreement.disabled = not loader.is_valid()


## 注入账号头像同步器并更新个人资料页。
func set_avatar_source(source: AvatarSync) -> void:
	if _avatar_source != null and _avatar_source.avatar_changed.is_connected(_on_avatar_changed):
		_avatar_source.avatar_changed.disconnect(_on_avatar_changed)
	_avatar_source = source
	if _avatar_source != null:
		_avatar_source.avatar_changed.connect(_on_avatar_changed)
	if is_node_ready():
		_profile_page.set_avatar_source(source)
		_appearance_page.set_user_avatar(
			_avatar_source.get_texture(AvatarSync.SIDE_USER) if _avatar_source != null else null
		)


func _on_avatar_changed(side: String, texture: Texture2D) -> void:
	if side == AvatarSync.SIDE_USER and is_node_ready():
		_appearance_page.set_user_avatar(texture)


## 注入 Python 媒体迁移端口并更新存储页。
func set_media_migration(migration: MigrationPort) -> void:
	_media_migration = migration
	if is_node_ready():
		_storage_page.set_media_migration(migration)


## 注入数据传输控制器；会话由 provider 在页面执行操作时读取。
func set_data_transfer(controller: DataTransferController, session_provider: Callable = Callable()) -> void:
	_data_transfer = controller
	_transfer_session_provider = session_provider
	if is_node_ready():
		_data_transfer_page.setup_transfer(controller, session_provider)


## 替换共享外观控制器并维护主题信号订阅。
func set_ui_style(ui_style: UiStyleController) -> void:
	_disconnect_ui_style(_ui_style)
	_ui_style = ui_style
	if _ui_style != null:
		if not _ui_style.style_changed.is_connected(_apply_window_theme):
			_ui_style.style_changed.connect(_apply_window_theme)
		if not _ui_style.appearance_transition_starting.is_connected(_on_theme_transition_starting):
			_ui_style.appearance_transition_starting.connect(_on_theme_transition_starting)
	if is_node_ready() and _ui_style != null:
		_forward_ui_style()
		_apply_window_theme()


func _exit_tree() -> void:
	_disconnect_ui_style(_ui_style)
	if _avatar_source != null and _avatar_source.avatar_changed.is_connected(_on_avatar_changed):
		_avatar_source.avatar_changed.disconnect(_on_avatar_changed)
	_is_flushing = false


func _disconnect_ui_style(style: UiStyleController) -> void:
	if style == null:
		return
	if style.style_changed.is_connected(_apply_window_theme):
		style.style_changed.disconnect(_apply_window_theme)
	if style.appearance_transition_starting.is_connected(_on_theme_transition_starting):
		style.appearance_transition_starting.disconnect(_on_theme_transition_starting)


func _on_theme_transition_starting(expand_new: bool, origin_vp: Viewport, origin_pos: Vector2) -> void:
	if not visible:
		return
	var origin := origin_pos if origin_vp == self else ThemeTransition.NO_ORIGIN
	ThemeTransition.begin_on_viewport(self, expand_new, origin, _ui_style)


## 注入本机偏好、会话与设置子页需要的个性化服务。
func set_personalization_context(context: Dictionary) -> void:
	_context = context.duplicate(false)
	_client_prefs = context.get("preferences") as ClientPreferences
	if is_node_ready():
		_bind_personalization_context()


## 注入版本与产品元数据并刷新侧栏版本标签。
func set_release_info(info: Dictionary) -> void:
	_release_info = info.duplicate(true)
	if is_node_ready():
		_init_version_labels()


## 注入存储与缓存控制器；入树前先保存，页面就绪后转发。
func set_cache_controller(controller: CacheSettingsController) -> void:
	_cache_controller = controller
	if is_node_ready():
		_storage_page.set_cache_controller(controller)


## scope 使用 AccountScope.compute_key() 的账号键；数据传输控制器由 set_data_transfer() 注入。
func setup(
	preferences: PreferencesController,
	models: ModelSettingsController,
	executor: ModelExecutor = null,
	clear_cache: Callable = Callable(),
	storage_service: AccountStore = null,
	cache_directory: String = "",
	app_data_directory: String = "",
	settings_store: SettingsStore = null,
	scope: String = ""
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


func _ready() -> void:
	%Chrome.set_logger(_log)
	if _cache_controller != null:
		_storage_page.set_cache_controller(_cache_controller)
	_init_version_labels()
	_build_new_pages_and_sidebar()
	_bind_existing_pages()
	_bind_personalization_context()
	_bind_footer_and_dialogs()
	if _ui_style != null:
		_forward_ui_style()
		_apply_window_theme()
	UiMotion.bind_interactive_cursors(self)
	set_sidebar_compact(false)
	select_page(PAGE_PROFILE)


func _build_new_pages_and_sidebar() -> void:
	var sections: VBoxContainer = get_node("Body/Pages/PagesArea/RightColumn/Content/PageMargin/Sections")
	sections.add_theme_constant_override("separation", 0)
	_chat_page = ChatSettingsPage.new()
	_chat_page.name = "ChatSettingsPage"
	sections.add_child(_chat_page)
	_voice_page = VoiceSettingsPage.new()
	_voice_page.name = "VoiceSettingsPage"
	sections.add_child(_voice_page)
	_avatar_page = AvatarSettingsPage.new()
	_avatar_page.name = "AvatarSettingsPage"
	sections.add_child(_avatar_page)
	_window_page = WindowSettingsPage.new()
	_window_page.name = "WindowSettingsPage"
	_window_page.layout_reset_completed.connect(
		func() -> void: _notify("已重置窗口与分栏布局。", NOTICE_KIND_SUCCESS)
	)
	sections.add_child(_window_page)
	_storage_pane = VBoxContainer.new()
	_storage_pane.name = "StoragePane"
	_storage_pane.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	_storage_pane.add_theme_constant_override("separation", 20)
	sections.add_child(_storage_pane)
	_storage_page.reparent(_storage_pane)
	_data_transfer_page.reparent(_storage_pane)
	_advanced_page = AdvancedSettingsPage.new()
	_advanced_page.name = "AdvancedSettingsPage"
	_advanced_page.open_logs_requested.connect(_on_open_logs_requested)
	_advanced_page.reset_all_requested.connect(_on_reset_all_requested)
	sections.add_child(_advanced_page)
	_pane_nodes = {
		PAGE_PROFILE: _profile_page,
		PAGE_PREFERENCES: _preferences_page,
		PAGE_MODELS: _model_page,
		PAGE_STYLE: _appearance_page,
		PAGE_CHAT: _chat_page,
		PAGE_VOICE: _voice_page,
		PAGE_AVATAR: _avatar_page,
		PAGE_WINDOW: _window_page,
		PAGE_STORAGE: _storage_pane,
		PAGE_ADVANCED: _advanced_page,
	}
	_rebuild_sidebar_navigation()


func _rebuild_sidebar_navigation() -> void:
	var nav_col: VBoxContainer = get_node("Body/Pages/Sidebar/SidebarMargin/NavColumn")
	var head_gap: Control = nav_col.get_node("HeadGap") as Control
	_build_sidebar_search(nav_col, head_gap.get_index() + 1)
	var chat_tab := _clone_nav_tab("ChatTab", "聊天与输入", ICON_CHAT)
	var voice_tab := _clone_nav_tab("VoiceTab", "语音播放", ICON_VOICE)
	var avatar_tab := _clone_nav_tab("AvatarTab", "角色与 Live2D", ICON_AVATAR)
	var window_tab := _clone_nav_tab("WindowTab", "窗口与布局", ICON_WINDOW)
	var adv_tab := _clone_nav_tab("AdvancedTab", "高级", ICON_ADVANCED)
	_nav_tabs = {
		PAGE_PROFILE: %ProfileTab, PAGE_PREFERENCES: %PreferencesTab, PAGE_MODELS: %ModelsTab,
		PAGE_STYLE: %StyleTab, PAGE_CHAT: chat_tab, PAGE_VOICE: voice_tab, PAGE_AVATAR: avatar_tab,
		PAGE_WINDOW: window_tab, PAGE_STORAGE: %StorageTab, PAGE_ADVANCED: adv_tab,
	}
	var g1 := _make_group_header("账户与陪伴")
	var g2 := _make_group_header("个性化")
	var g3 := _make_group_header("桌面与系统")
	_group_headers = [g1, g2, g3]
	_empty_label = Label.new()
	_empty_label.text = "没有匹配的设置"
	_empty_label.visible = false
	_empty_label.add_theme_font_size_override("font_size", 12)
	_empty_label.add_theme_color_override("font_color", MUTED_INK)
	var ordered: Array[Control] = [
		g1, %ProfileTab, %PreferencesTab, %ModelsTab,
		g2, %StyleTab, chat_tab, voice_tab, avatar_tab,
		g3, window_tab, %StorageTab, adv_tab, _empty_label,
	]
	var insert_at := _search_wrap.get_index() + 1
	for item in ordered:
		if item.get_parent() == null:
			nav_col.add_child(item)
		nav_col.move_child(item, insert_at)
		insert_at += 1
	for tab: Button in [chat_tab, voice_tab, avatar_tab, window_tab, adv_tab]:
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
	box.border_color = SIDEBAR_BORDER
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
	ico.modulate = MUTED_INK
	_search_icon = ico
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
	_search_input.focus_entered.connect(func() -> void: _set_sidebar_search_focus(true))
	_search_input.focus_exited.connect(func() -> void: _set_sidebar_search_focus(false))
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
	return tab


func _bind_existing_pages() -> void:
	_profile_page.set_avatar_source(_avatar_source)
	if _avatar_source != null:
		_appearance_page.set_user_avatar(_avatar_source.get_texture(AvatarSync.SIDE_USER))
	_profile_page.logout_requested.connect(func(): logout_requested.emit())
	_preferences_page.setup(_preferences)
	_model_page.setup(_models, _executor)
	_storage_page.setup(
		_clear_cache, _storage_service, _cache_directory, _media_migration,
		_app_data_directory, _settings_store, _scope
	)
	if _log != null:
		_storage_page.set_logger(_log)
	_data_transfer_page.setup_transfer(_data_transfer, _transfer_session_provider)
	_data_transfer_page.reconnect_requested.connect(func(): reconnect_requested.emit())
	%PreferencesTab.disabled = _preferences == null
	%ModelsTab.disabled = _models == null
	%StyleTab.disabled = _ui_style == null


func _bind_personalization_context() -> void:
	var assets: LocalAssetStore = _context.get("local_assets")
	var acc_session: AccountSession = _context.get("account_session")
	var chat_session: ChatSession = _context.get("chat_session")
	var audio_devs: AudioDeviceService = _context.get("audio_devices")
	_profile_page.set_account_session(acc_session)
	_appearance_page.setup_appearance(_client_prefs, assets, _window_system)
	_chat_page.setup(_client_prefs)
	_voice_page.setup(_client_prefs, chat_session, audio_devs)
	_avatar_page.setup(
		_client_prefs, assets,
		_context.get("get_avatar_framing", Callable()),
		_context.get("reset_avatar_framing", Callable()),
		_context.get("get_avatar_background_aspect_ratio", Callable())
	)
	_window_page.setup(_client_prefs, _context.get("reset_window_layout", Callable()))
	_storage_page.setup_storage_controls(_client_prefs)
	_advanced_page.setup(_client_prefs, _log)


func _bind_footer_and_dialogs() -> void:
	%SidebarToggle.pressed.connect(_on_sidebar_toggle_pressed)
	%UserAgreement.disabled = not _agreement_loader.is_valid()
	%UserAgreement.pressed.connect(_open_agreement)
	close_requested.connect(_request_close)
	for page: Node in [
		_appearance_page, _chat_page, _voice_page, _avatar_page, _window_page, _advanced_page
	]:
		if page != null and page.has_signal("save_failed"):
			page.save_failed.connect(_on_page_save_failed)


func _on_sidebar_toggle_pressed() -> void:
	set_sidebar_compact(not _is_sidebar_compact)


func _forward_ui_style() -> void:
	_appearance_page.set_ui_style(_ui_style)
	_data_transfer_page.set_ui_style(_ui_style)
	var targets: Array[Node] = [
		%SaveToast, %PreferencesPage, %ModelPage, _storage_page,
		%ProfilePage, _chat_page, _voice_page, _avatar_page,
		_window_page, _advanced_page,
	]
	for node: Node in targets:
		if node != null and node.has_method("set_ui_style"):
			node.set_ui_style(_ui_style)


func _apply_window_theme() -> void:
	if _ui_style == null or not is_node_ready():
		return
	var is_dark_mode := _is_dark_mode()
	var palette := _active_palette()
	_apply_shell_and_sidebar_theme(is_dark_mode)
	_apply_pages_theme(palette, is_dark_mode)
	if (
		_appearance_page != null
		and _appearance_page.is_node_ready()
	):
		_appearance_page.refresh_from_preferences()
	_update_tabs(_current_page_key)


func _is_dark_mode() -> bool:
	return _ui_style != null and _ui_style.is_dark()


func _active_palette() -> Dictionary:
	if _ui_style != null:
		return _ui_style.get_accent_palette()
	return {"accent": DEFAULT_ACCENT, "deep": INK_ACTIVE, "soft": DEFAULT_SOFT}


func _sidebar_palette() -> Dictionary[String, Color]:
	if _ui_style != null:
		return _ui_style.get_sidebar_palette()
	return UiStyleController.compute_sidebar_palette(_active_palette(), false)


func _set_sidebar_search_focus(is_focused: bool) -> void:
	if _search_wrap == null:
		return
	var box := _search_wrap.get_theme_stylebox("panel") as StyleBoxFlat
	if box == null:
		return
	var palette := _sidebar_palette()
	box.border_color = palette.get("search_focus", DEFAULT_ACCENT) if is_focused else palette.get("search_border", SIDEBAR_BORDER)
	if _ui_style != null and _ui_style.is_dark():
		box.set_border_width_all(2 if is_focused else 0)
	else:
		box.set_border_width_all(2 if is_focused else 1)
	if _search_icon != null:
		_search_icon.modulate = palette.get("selected_ink", INK_ACTIVE) if is_focused else palette.get("muted_ink", MUTED_INK)


func _apply_shell_and_sidebar_theme(dark: bool) -> void:
	var palette := _sidebar_palette()
	var body_box := get_node("Body").get_theme_stylebox("panel").duplicate() as StyleBoxFlat
	body_box.bg_color = Tokens.NIGHT_CANVAS if dark else Color("f2f8fc")
	get_node("Body").add_theme_stylebox_override("panel", body_box)
	var side_box := %Sidebar.get_theme_stylebox("panel").duplicate() as StyleBoxFlat
	side_box.bg_color = palette.get("surface", Color("e8f2f8"))
	side_box.border_color = palette.get("border", Color("dbe7f0"))
	%Sidebar.add_theme_stylebox_override("panel", side_box)
	if _search_wrap != null:
		var sbox := _search_wrap.get_theme_stylebox("panel") as StyleBoxFlat
		var is_focused := _search_input != null and _search_input.has_focus()
		sbox.bg_color = palette.get("search_surface", Color.WHITE)
		sbox.border_color = (
			palette.get("search_focus", DEFAULT_ACCENT)
			if is_focused
			else palette.get("search_border", SIDEBAR_BORDER)
		)
		sbox.set_border_width_all(2 if is_focused else (0 if dark else 1))
	if _search_icon != null:
		var is_focused := _search_input != null and _search_input.has_focus()
		_search_icon.modulate = (
			palette.get("selected_ink", INK_ACTIVE)
			if is_focused
			else palette.get("muted_ink", MUTED_INK)
		)
		_search_icon.texture = _theme_icon("ui_search", dark)
	for grp in _group_headers:
		grp.add_theme_color_override("font_color", palette.get("muted_ink", MUTED_INK))
	_apply_sidebar_navigation_theme(dark)
	_apply_sidebar_text_theme(dark)
	_apply_sidebar_toggle_theme(dark)


func _apply_sidebar_navigation_theme(dark: bool) -> void:
	var palette := _sidebar_palette()
	var normal := _make_nav_style(Color(0, 0, 0, 0))
	var hover := _make_nav_style(palette.get("hover", Color(0, 0, 0, 0)))
	var active := _make_nav_style(
		palette.get("selected", Color.WHITE),
		palette.get("selected_border", Color(0, 0, 0, 0))
	)
	for tab: Button in _nav_tabs.values():
		tab.add_theme_stylebox_override("normal", normal)
		tab.add_theme_stylebox_override("hover", hover)
		tab.add_theme_stylebox_override("pressed", active)
		tab.add_theme_stylebox_override("hover_pressed", active)
		tab.add_theme_stylebox_override("focus", active)
		tab.add_theme_stylebox_override("disabled", normal)
	for key: String in _nav_tabs:
		var icon_rect := _nav_tabs[key].get_node_or_null("Row/Icon") as TextureRect
		if icon_rect != null:
			icon_rect.texture = _theme_icon(str(NAV_ICON_NAMES.get(key, "ui_palette")), dark)


func _make_nav_style(background: Color, border: Color = Color(0, 0, 0, 0)) -> StyleBoxFlat:
	var box := StyleBoxFlat.new()
	box.bg_color = background
	box.set_corner_radius_all(6)
	if border.a > 0.0:
		box.set_border_width_all(1)
		box.border_color = border
	return box


func _apply_sidebar_text_theme(_dark: bool) -> void:
	var palette := _sidebar_palette()
	var title_color: Color = palette.get("title_ink", INK_NORMAL)
	var muted_color: Color = palette.get("muted_ink", MUTED_INK)
	var selected_ink: Color = palette.get("selected_ink", INK_ACTIVE)
	%SidebarTitle.add_theme_color_override("font_color", title_color)
	%VersionLabel.add_theme_color_override("font_color", muted_color)
	%UserAgreement.add_theme_color_override("font_color", muted_color)
	%UserAgreement.add_theme_color_override("font_hover_color", selected_ink)
	%FooterSeparator.add_theme_color_override("font_color", muted_color)
	if _empty_label != null:
		_empty_label.add_theme_color_override("font_color", muted_color)


func _apply_sidebar_toggle_theme(dark: bool) -> void:
	var palette := _sidebar_palette()
	var icon_color: Color = palette.get("normal_ink", Color("3f5563"))
	var hover_icon: Color = palette.get("selected_ink", INK_ACTIVE)
	%SidebarToggle.add_theme_color_override("icon_normal_color", icon_color)
	%SidebarToggle.add_theme_color_override("icon_hover_color", hover_icon)
	%SidebarToggle.add_theme_color_override("icon_pressed_color", hover_icon)
	%SidebarToggle.add_theme_color_override("icon_focus_color", hover_icon)
	%SidebarToggle.icon = _theme_icon("ui_sidebar_expand" if _is_sidebar_compact else "ui_sidebar_toggle", dark)
	var normal := StyleBoxFlat.new()
	normal.bg_color = Color(0, 0, 0, 0)
	normal.set_corner_radius_all(6)
	var hover := StyleBoxFlat.new()
	hover.bg_color = palette.get("toggle_hover", Color(0, 0, 0, 0))
	hover.set_corner_radius_all(6)
	%SidebarToggle.add_theme_stylebox_override("normal", normal)
	%SidebarToggle.add_theme_stylebox_override("hover", hover)
	%SidebarToggle.add_theme_stylebox_override("pressed", hover)


func _theme_icon(icon_name: String, dark: bool) -> Texture2D:
	return load(Tokens.build_icon_path(icon_name, dark)) as Texture2D


func _apply_pages_theme(palette: Dictionary, dark: bool) -> void:
	_appearance_page.apply_theme_palette(palette, dark)
	_data_transfer_page.apply_theme_palette(palette, dark)
	var pages := [
		_profile_page, _chat_page, _voice_page,
		_avatar_page, _window_page, _storage_page, _advanced_page,
	]
	for node in pages:
		if node != null and node.has_method("apply_theme_palette"):
			node.apply_theme_palette(palette, dark)


func _on_search_changed(query: String) -> void:
	var q := query.strip_edges().to_lower()
	var has_match := false
	var first_hit := ""
	for key: String in _nav_tabs:
		var tab: Button = _nav_tabs[key]
		var haystack := str(NAV_KEYWORDS.get(key, key)).to_lower()
		var is_match := q.is_empty() or haystack.contains(q)
		tab.visible = is_match
		if is_match:
			has_match = true
			if first_hit.is_empty():
				first_hit = key
	for grp in _group_headers:
		grp.visible = q.is_empty() and not _is_sidebar_compact
	_empty_label.visible = not has_match and not _is_sidebar_compact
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
	_agreement_dialog = AgreementDialogScene.instantiate() as AgreementDialog
	_agreement_dialog.setup(_agreement_loader)
	if _ui_style != null:
		_agreement_dialog.set_ui_style(_ui_style)
	add_child(_agreement_dialog)
	_agreement_dialog.closed.connect(func(_is_accepted: bool) -> void:
		_agreement_dialog.queue_free()
		_agreement_dialog = null)
	_agreement_dialog.open()


func _init_version_labels() -> void:
	var ver := str(_release_info.get("version", "")).strip_edges()
	if ver.is_empty():
		ver = str(ProjectSettings.get_setting("application/config/version", ""))
	var product := str(_release_info.get("product", "AgentLuo")).strip_edges()
	if product.is_empty():
		product = "AgentLuo"
	_full_version = "%s v%s" % [product, ver]
	var parts := ver.split(".")
	_mini_version = "v" + ".".join(parts.slice(0, mini(MINI_VERSION_PART_COUNT, parts.size())))
	%VersionLabel.text = _full_version


func set_sidebar_compact(compact: bool) -> void:
	_is_sidebar_compact = compact
	if not is_node_ready():
		return
	%Sidebar.custom_minimum_size.x = SIDEBAR_WIDTH_COMPACT if compact else SIDEBAR_WIDTH_EXPANDED
	var margin_x := SIDEBAR_MARGIN_COMPACT if compact else SIDEBAR_MARGIN_EXPANDED
	%SidebarMargin.add_theme_constant_override("margin_left", margin_x)
	%SidebarMargin.add_theme_constant_override("margin_right", margin_x)
	%SidebarTitle.visible = not compact
	%SidebarTitlePad.visible = not compact
	%UserAgreement.visible = not compact
	%FooterSeparator.visible = not compact
	%SidebarToggle.icon = _theme_icon("ui_sidebar_expand" if compact else "ui_sidebar_toggle", _is_dark_mode())
	_apply_sidebar_chrome_compact(compact)
	for tab in _nav_tabs.values():
		_apply_tab_compact_state(tab, compact)


func _apply_sidebar_chrome_compact(compact: bool) -> void:
	if _search_wrap != null:
		_search_wrap.visible = not compact
	var is_query_empty := _search_input == null or _search_input.text.strip_edges().is_empty()
	for grp in _group_headers:
		grp.visible = not compact and is_query_empty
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


func select_page(page: String) -> void:
	if not _pane_nodes.has(page):
		return
	_current_page_key = page
	for key: String in _pane_nodes:
		_pane_nodes[key].visible = key == page
	_update_tabs(page)
	_focus_selected_page(page)


func _focus_selected_page(target_key: String) -> void:
	_content_scroll.scroll_vertical = 0
	if target_key == PAGE_PREFERENCES and _preferences_page != null:
		_preferences_page.retry_if_failed()
	elif target_key == PAGE_AVATAR and _avatar_page != null:
		_avatar_page.refresh_framing()
	elif target_key == PAGE_ADVANCED and _advanced_page != null:
		_advanced_page.refresh_log_stats()


func _update_tabs(page: String) -> void:
	var palette := _sidebar_palette()
	var active_ink: Color = palette.get("selected_ink", INK_ACTIVE)
	var normal_ink: Color = palette.get("normal_ink", INK_NORMAL)
	for key: String in _nav_tabs:
		_apply_tab_visual(_nav_tabs[key], key == page, active_ink, normal_ink)


func _apply_tab_visual(tab: Button, selected: bool, active_ink: Color, normal_ink: Color) -> void:
	if tab.button_pressed != selected:
		tab.button_pressed = selected
	var tint := INK_DISABLED if tab.disabled else (active_ink if selected else normal_ink)
	var row := tab.get_node("Row")
	(row.get_node("Icon") as TextureRect).modulate = tint
	(row.get_node("Text") as Label).add_theme_color_override("font_color", tint)


## 显示预热或复用的设置窗口并刷新动态页面数据。
func open() -> void:
	if is_node_ready() and _search_input != null:
		_search_input.clear()
		_on_search_changed("")
	if is_node_ready():
		_data_transfer_page.refresh_session()
		if _avatar_page != null:
			_avatar_page.refresh_framing()
		if _advanced_page != null:
			_advanced_page.refresh_log_stats()
	%Chrome.open_window()


func _dirty_sections() -> Dictionary:
	return {
		PAGE_PREFERENCES: _preferences_page.is_dirty(),
		PAGE_MODELS: _model_page.is_dirty(),
		PAGE_STYLE: _appearance_page.is_appearance_dirty(),
		PAGE_CHAT: _chat_page != null and _chat_page.is_dirty(),
		PAGE_VOICE: _voice_page != null and _voice_page.is_dirty(),
		PAGE_AVATAR: _avatar_page != null and _avatar_page.is_dirty(),
		PAGE_WINDOW: _window_page != null and _window_page.is_dirty(),
		PAGE_ADVANCED: _advanced_page != null and _advanced_page.is_dirty(),
	}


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
	if _ui_style != null:
		_ui_style.sync_from_preferences(_client_prefs)
	_appearance_page.discard_appearance()
	for page in [_chat_page, _voice_page, _avatar_page, _window_page, _advanced_page]:
		if page != null:
			page.refresh_from_preferences()
	_storage_page.setup_storage_controls(_client_prefs)
	_notify("已恢复全部默认设置。", NOTICE_KIND_SUCCESS)


## 返回任何设置页是否仍有未提交修改（用于退出前安全检查）。
func is_dirty() -> bool:
	var sections: Dictionary = _dirty_sections()
	for value: Variant in sections.values():
		if bool(value):
			return true
	return false


## 返回退出前的统一刷新是否仍在进行。
func is_saving() -> bool:
	return _is_flushing


## 返回偏好和模型页的首次加载是否都已结束。
func is_data_settled() -> bool:
	return is_node_ready() and _preferences_page.is_data_settled() and _model_page.is_data_settled()


func _request_close() -> void:
	if is_instance_valid(_agreement_dialog):
		_agreement_dialog.request_close()
	get_viewport().gui_release_focus()
	for page: Node in [
		_appearance_page, _chat_page, _voice_page, _avatar_page, _window_page, _advanced_page
	]:
		if page != null and page.has_method("flush_pending_changes"):
			page.flush_pending_changes()
	hide()


## 退出应用前统一刷新所有设置页；成功返回 true，失败保留窗口并提示。
func flush_pending_changes_async() -> bool:
	if _is_flushing:
		return not is_dirty()
	_is_flushing = true
	if is_inside_tree():
		get_viewport().gui_release_focus()
	var local_ok := true
	for page: Node in [
		_appearance_page, _chat_page, _voice_page, _avatar_page, _window_page, _advanced_page
	]:
		if page != null and page.has_method("flush_pending_changes"):
			var result: Dictionary = page.flush_pending_changes()
			local_ok = local_ok and bool(result.get("ok", false))
	var preferences_ok := await _preferences_page.flush_pending_changes_async()
	var models_ok := await _model_page.flush_pending_changes_async()
	_is_flushing = false
	var ok := local_ok and preferences_ok and models_ok and not is_dirty()
	flush_finished.emit(ok)
	return ok


func _on_page_save_failed(message: String) -> void:
	_notify(message, NOTICE_KIND_ERROR)


func _notify(text: String, kind: String) -> void:
	if text.is_empty():
		_toast.clear()
		return
	var visual: String = {
		NOTICE_KIND_SUCCESS: ToastOverlay.KIND_SUCCESS,
		NOTICE_KIND_ERROR: ToastOverlay.KIND_ERROR,
	}.get(kind, ToastOverlay.KIND_INFO)
	_toast.show_kind(text, visual, float(NOTICE_SECONDS.get(kind, DEFAULT_NOTICE_SECONDS)))


func _input(event: InputEvent) -> void:
	if visible and event.is_action_pressed("ui_cancel"):
		get_viewport().set_input_as_handled()
		_request_close()
		return
