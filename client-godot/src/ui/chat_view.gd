extends MarginContainer
## 聊天主视图：将消息、附件、草稿、阅读定位和主题展示绑定到聊天会话。

signal image_requested(provider: Callable)
signal attachment_requested(provider: Callable, confirm: Callable)
signal attachment_cleared
## 松手才发一次：应用层据此写盘，拖动过程中不碰磁盘。
signal composer_height_changed(height: float)

const PopupToggle = preload("res://src/ui/popup_toggle.gd")
const HistorySync = preload("res://src/session/history_sync.gd")
const ChatSession = preload("res://src/session/chat_session.gd")
const WebSocketTransport = preload("res://src/network/websocket_transport.gd")
const MessageDelivery = preload("res://src/session/message_delivery.gd")
const ReadingPositionStore = preload("res://src/storage/reading_position_store.gd")
const FilePicker = preload("res://src/platform/file_picker.gd")
const WindowSystem = preload("res://src/platform/window_system.gd")
const Attachment = preload("res://src/media/image_attachment.gd")
const ImagePresentation = preload("res://src/media/image_presentation.gd")
const DraftStore = preload("res://src/storage/draft_store.gd")
const DraftAutosave = preload("res://src/ui/draft_autosave.gd")
const LocalAssetStore = preload("res://src/storage/local_asset_store.gd")
const ErrorDialog = preload("res://src/ui/error_dialog.gd")
const DecisionDialog = preload("res://src/ui/decision_dialog.gd")
const StatusBanner = preload("res://src/ui/status_banner.gd")
const ToastOverlay = preload("res://src/ui/toast_overlay.gd")
const UiMotion = preload("res://src/ui/ui_motion.gd")
const VirtualMessageList = preload("res://src/ui/virtual_message_list.gd")
const MessageBubble = preload("res://src/ui/message_bubble.gd")
const MessageAudio = preload("res://src/ui/message_audio.gd")
const UiStyleController = preload("res://src/application/ui_style_controller.gd")
const Tokens = preload("res://src/ui/design_tokens.gd")
const ClientPreferences = preload("res://src/application/client_preferences.gd")
const ComposerInput = preload("res://src/ui/composer_input.gd")
const ComposerResizeHandle = preload("res://src/ui/composer_resize_handle.gd")
const WallpaperShader = preload("res://assets/ui/wallpaper_blur.gdshader")
const DefaultChatAvatar = preload("res://assets/ui/tianyi_icon.png")
const DecisionDialogScene = preload("res://scenes/ui/components/decision_dialog.tscn")
const ConnectionPhase = WebSocketTransport.Phase
const CONNECTION_LABELS := {
	ConnectionPhase.IDLE: "离线",
	ConnectionPhase.CONNECTING: "正在连接…",
	ConnectionPhase.AUTHENTICATING: "正在验证账户…",
	ConnectionPhase.INITIALIZING: "账户已验证，正在初始化聊天…",
	ConnectionPhase.READY: "在线",
	ConnectionPhase.RECONNECTING: "连接已断开，正在重试",
	ConnectionPhase.AUTH_REJECTED: "离线",
}
const PENDING_CONNECTION_PHASES: Array[int] = [
	ConnectionPhase.CONNECTING,
	ConnectionPhase.AUTHENTICATING,
	ConnectionPhase.INITIALIZING,
	ConnectionPhase.RECONNECTING,
]
const HISTORY_PHASE_LABELS := {
	HistorySync.HistoryPhase.FIRST_LOADING: "正在同步最近聊天记录…",
	HistorySync.HistoryPhase.FIRST_FAILED: "历史同步失败，可重试或跳过。",
	HistorySync.HistoryPhase.FAILED: "部分历史加载失败，已加载内容保留。",
}
const CHAT_ERROR_TEXT := {
	ChatSession.CODE_CANCELLED: "",
	ChatSession.CODE_REMOTE_AUDIO_ERROR: "语音生成失败，可继续文字聊天。",
	ChatSession.CODE_AUDIO_ERROR: "这条语音无法播放。",
	ChatSession.CODE_CACHE_CLEAR_FAILED: "部分语音文件被占用，关闭后重试。",
	ChatSession.CODE_SEND_REJECTED: "消息未发送，内容已保留。",
	ChatSession.CODE_INVALID_RESPONSE: "服务器响应异常，请稍后重试。",
	ChatSession.CODE_SAVE_FAILED: "",
}
const IMAGE_ERROR_TEXT := {
	ChatSession.CODE_IMAGE_TOO_LARGE: "图片压缩后仍过大，请选择较小的图片。",
	ChatSession.CODE_IMAGE_DIMENSIONS: "图片尺寸过大（最多8192像素、1600万像素）。",
	ChatSession.CODE_IMAGE_FORMAT: "支持 PNG、JPEG、GIF、WebP 和 BMP 图片。",
	FilePicker.READ_FAILED_CODE: "图片无法读取，请检查文件后重试。",
	FilePicker.UNAVAILABLE_CODE: "文件选择器暂时不可用，请稍后重试。",
}
const CODE_CACHE_CONFIG_FAILED := "CACHE_CONFIG_FAILED"
const STORAGE_ERROR_CODES: Array[String] = [
	CODE_CACHE_CONFIG_FAILED,
	HistorySync.CODE_CACHE_RESET_FAILED,
	HistorySync.CODE_STORAGE_UNAVAILABLE,
]
const VIEW_ICONS := {
	"ImageButton": "action_image",
	"Send": "action_send",
	"Latest": "action_arrow_down",
	"Unread": "action_arrow_down",
	"VolumeButton": "media_volume",
}
const WALLPAPER_KEYS: Array[String] = [
	"chat_wallpaper_enabled",
	"chat_wallpaper_path",
	"chat_wallpaper_blur",
	"chat_wallpaper_mask",
]
const MIN_COMPOSER_HEIGHT := 44.0
const MAX_COMPOSER_HEIGHT := 320.0
const AUTO_MAX_HEIGHT := 128.0
const COMPOSER_LINE_HEIGHT := 22.0
const COMPOSER_PADDING := 22.0
const CHAT_CARD_RADIUS := 10
const STATUS_DOT_RADIUS := 4
const SEND_ICON_WIDTH := 16
const QUICK_PROMPT_HEIGHT := 32
const PROMPT_MENU_OFFSET := Vector2i(0, 120)
const PROMPT_MENU_WIDTH := 220
const POPUP_REVEAL_SCALE := Vector2(0.15, 1.0)
const POPUP_REVEAL_OFFSET := 4.0
const POPUP_REVEAL_SECONDS := 0.16
const COMPACT_BREAKPOINT := 520.0
const MIN_WALLPAPER_BLUR := 0.0
const MAX_WALLPAPER_BLUR := 20.0
const WALLPAPER_MASK_LIMIT := 60
const DARK_WALLPAPER_BRIGHTNESS := 0.55
const DEFAULT_WALLPAPER_BLUR := 6.0
const DEFAULT_WALLPAPER_MASK := 35
const PERCENT_SCALE := 100.0
const UNKNOWN_CONNECTION_PHASE := -1
const TEXT_DRAFT_KEY := "chat.text"
const IMAGE_DRAFT_KEY := "chat.image"
const DOT_ONLINE := Color("228b54")
const DOT_BUSY := Color("c77d18")
const DOT_THINKING := Color("1278ad")
const DOT_OFFLINE := Color("8da0ad")
const STATUS_TEXT_DARK := Color("9fb2bf")
const STATUS_TEXT_LIGHT := Color("3f5563")

@export var window_system: WindowSystem = WindowSystem.new()
@export var files: FilePicker = FilePicker.new()

var _attachment: Dictionary = {}
var _drafts: DraftStore
var _scope := ""
var _text_draft: DraftAutosave
var _has_attachment_save_failure := false
var _session: ChatSession
var _is_initialized := false
var _ui_style: UiStyleController
var _card_style: StyleBoxFlat
var _composer_box_style: StyleBoxFlat
var _status_dot_style: StyleBoxFlat
var _is_input_focused := false
var _auto_height := MIN_COMPOSER_HEIGHT
var _manual_height := 0.0
# 未读目标不在当前窗口时等下一页；用户显式操作会取消。
var _has_pending_unread_jump := false
var _last_error_code := ""
var _last_history_phase: int = HistorySync.HistoryPhase.IDLE
var _announced_messages: Dictionary[String, bool] = {}
var _has_announced_auth := false
var _has_announced_history_incomplete := false
var _is_refresh_queued := false
var _volume_trigger: PopupToggle
var _connection_retry: Button
var _connection_cancel: Button
var _prefs: ClientPreferences
var _local_assets: LocalAssetStore
var _wallpaper_rect: TextureRect
var _wallpaper_mat: ShaderMaterial
var _composer_prompt_btn: Button
var _composer_prompt_menu: PopupMenu
var _server_agent_avatar: Texture2D
var _loaded_wallpaper_path := ""
var _loaded_wallpaper_tex: Texture2D

@onready var _background: Panel = $Background
@onready var _title: Label = $Margin/Column/HeaderMargin/Heading/Identity/Title
@onready var _avatar: TextureRect = $Margin/Column/HeaderMargin/Heading/Avatar
@onready var _status_row: HBoxContainer = $Margin/Column/HeaderMargin/Heading/Identity/StatusRow
@onready var _status_dot: Panel = %StatusDot
@onready var _status: Label = %Status
@onready var _composer_box: PanelContainer = %ComposerBox
@onready var _history_status: Label = %HistoryStatus
@onready var _history_retry: Button = %HistoryRetry
@onready var _history_skip: Button = %HistorySkip
@onready var _history_reset: Button = %HistoryReset
@onready var _history_row: HBoxContainer = %HistoryRow
@onready var _history_banner: PanelContainer = %HistoryBanner
@onready var _scroll: VirtualMessageList = %Scroll
@onready var _latest: Button = %Latest
@onready var _unread: Button = %Unread
@onready var _volume: HSlider = %Volume
@onready var _volume_button: Button = %VolumeButton
@onready var _volume_popup: PopupPanel = %VolumePopup
@onready var _volume_margin: MarginContainer = %VolumePopup/VolumeMargin
@onready var _input: ComposerInput = %Input
@onready var _send_button: Button = %Send
# 输入区上沿的分隔线就是拖动带。
@onready var _composer: ComposerResizeHandle = %ComposerSurface
@onready var _image_button: Button = %ImageButton
@onready var _picker: FileDialog = %ImagePicker
@onready var _image_status: Label = %ImageStatus
@onready var _attachment_thumbnail: TextureRect = %AttachmentThumbnail
@onready var _attachment_bar: HBoxContainer = %AttachmentBar
@onready var _preview_button: Button = %PreviewImage
@onready var _remove_button: Button = %RemoveImage
@onready var _empty_welcome: CenterContainer = %EmptyWelcome
@onready var _quick_prompts: HFlowContainer = %QuickPrompts
@onready var _hint: Label = %Hint


func _ready() -> void:
	_volume_trigger = PopupToggle.new(_volume_button, _volume_popup)
	_card_style = _background.get_theme_stylebox("panel").duplicate() as StyleBoxFlat
	_background.add_theme_stylebox_override("panel", _card_style)
	_composer_box_style = StyleBoxFlat.new()
	_composer_box.add_theme_stylebox_override("panel", _composer_box_style)
	_status_dot_style = StyleBoxFlat.new()
	_status_dot_style.bg_color = DOT_OFFLINE
	_status_dot_style.set_corner_radius_all(STATUS_DOT_RADIUS)
	_status_dot.add_theme_stylebox_override("panel", _status_dot_style)
	_bind_control_actions()
	_apply_ui_style()
	_scroll.set_preferences(_prefs)
	UiMotion.bind_interactive_cursors(self)
	for button: Button in [_send_button, _latest, _unread]:
		UiMotion.bind_tactile_press(button, func() -> UiStyleController: return _ui_style)
	for child in _quick_prompts.get_children():
		if child is Button:
			UiMotion.bind_tactile_press(child, func() -> UiStyleController: return _ui_style)
			child.pressed.connect(_on_quick_prompt_pressed.bind(child.text))
	_apply_personalization()
	_update_density()
	_initialize()


func _notification(what: int) -> void:
	if what == NOTIFICATION_WM_WINDOW_FOCUS_OUT and _prefs != null and bool(_prefs.get_value("voice_pause_on_blur")):
		if is_instance_valid(_session):
			_session.pause_voice()


func _exit_tree() -> void:
	if _volume_trigger != null:
		_volume_trigger.dispose()
	flush_drafts()
	files.cancel()
	files.bind(null)
	if files.image_selected.is_connected(_on_files_image_selected):
		files.image_selected.disconnect(_on_files_image_selected)
	if files.canceled.is_connected(_on_files_canceled):
		files.canceled.disconnect(_on_files_canceled)
	_disconnect_session_signals()
	if is_instance_valid(_session):
		_session.stop_user_audio()
	if _text_draft != null:
		_text_draft.dispose()
	if _prefs != null and _prefs.values_changed.is_connected(_on_prefs_changed):
		_prefs.values_changed.disconnect(_on_prefs_changed)
	if _ui_style != null and _ui_style.style_changed.is_connected(_on_style_changed):
		_ui_style.style_changed.disconnect(_on_style_changed)
	if get_window().focus_entered.is_connected(_on_window_focus_entered):
		get_window().focus_entered.disconnect(_on_window_focus_entered)
	_is_initialized = false
	_is_refresh_queued = false


func set_ui_style(style: UiStyleController) -> void:
	if _ui_style != null and _ui_style.style_changed.is_connected(_on_style_changed):
		_ui_style.style_changed.disconnect(_on_style_changed)
	_ui_style = style
	if _ui_style != null:
		_ui_style.style_changed.connect(_on_style_changed)
	if is_node_ready():
		_apply_ui_style()


func set_personalization(prefs: ClientPreferences, local_assets: LocalAssetStore = null) -> void:
	if _prefs != null and _prefs.values_changed.is_connected(_on_prefs_changed):
		_prefs.values_changed.disconnect(_on_prefs_changed)
	_prefs = prefs
	_local_assets = local_assets
	if _prefs != null:
		_prefs.values_changed.connect(_on_prefs_changed)
	if is_node_ready():
		_scroll.set_preferences(_prefs)
		_apply_personalization()


func bind_session(session: ChatSession, drafts: DraftStore = null, scope: String = "") -> void:
	if _session == session and _drafts == drafts and _scope == scope:
		return
	if _is_initialized:
		flush_drafts()
		_disconnect_session_signals()
		if is_instance_valid(_session):
			_session.set_image_selecting(false)
			_session.stop_user_audio()
		if _text_draft != null:
			_text_draft.dispose()
		_text_draft = null
		_session = null
		_input.clear()
		_update_auto_height()
		_reset_attachment_ui()
		attachment_cleared.emit()
		_announced_messages.clear()
		_has_pending_unread_jump = false
		_has_announced_auth = false
		_has_announced_history_incomplete = false
		_last_error_code = ""
		_last_history_phase = HistorySync.HistoryPhase.IDLE
		_is_initialized = false
	_session = session
	_drafts = drafts
	_scope = scope
	if is_node_ready():
		_initialize()


func is_dirty() -> bool:
	return not _input.text.strip_edges().is_empty() or not _attachment.is_empty()


## 0（或任何小于最小值的数）表示只跟随文本自动高度。
func set_composer_height(height: float) -> void:
	_manual_height = 0.0 if height < MIN_COMPOSER_HEIGHT else minf(height, MAX_COMPOSER_HEIGHT)
	_apply_height()


func flush_drafts() -> bool:
	var is_successful := true
	if _text_draft != null:
		is_successful = _text_draft.flush() and is_successful
	if not _attachment.is_empty() and _has_attachment_save_failure:
		_persist_attachment()
		is_successful = not _has_attachment_save_failure and is_successful
	return is_successful


func get_loss_warnings() -> Array[String]:
	var warnings: Array[String] = []
	if _drafts == null or _scope.is_empty():
		if is_dirty():
			warnings.append("聊天输入中的未发送文字或图片")
		return warnings
	if not _input.text.strip_edges().is_empty() and _text_draft != null and _text_draft.has_failure():
		warnings.append("聊天草稿保存失败")
	if not _attachment.is_empty() and _has_attachment_save_failure:
		warnings.append("待发送图片保存失败")
	return warnings


func _apply_ui_style() -> void:
	if not is_node_ready():
		return
	var style := _ui_style if _ui_style != null else UiStyleController.new()
	if _ui_style != null:
		_ui_style.apply_view(self, VIEW_ICONS)
	_scroll.set_ui_style(_ui_style)
	style.apply_chat_card_style(_card_style)
	if _card_style != null and not style.is_crystal():
		_card_style.set_corner_radius_all(CHAT_CARD_RADIUS)
	style.apply_composer_box_style(_composer_box_style)
	_send_button.add_theme_constant_override("icon_max_width", SEND_ICON_WIDTH)
	_apply_dark_and_wallpaper_style()
	_sync_composer_focus_border()
	_sync_history_banner(_last_history_phase)


func _on_prefs_changed(keys: Array[String]) -> void:
	if _prefs == null or not is_node_ready():
		return
	if keys.is_empty():
		_apply_personalization()
		return
	if keys.has("send_shortcut"):
		_sync_send_shortcut()
		_update_density()
	if keys.has("local_chat_title") or keys.has("local_agent_avatar_path"):
		_sync_local_identity()
	if keys.has("quick_prompts") or keys.has("show_quick_prompts_empty") or keys.has("show_quick_prompts_composer"):
		_sync_quick_prompts()
	for key in keys:
		if key in WALLPAPER_KEYS:
			_apply_dark_and_wallpaper_style()
			break


func _apply_personalization() -> void:
	if _prefs == null or not is_node_ready():
		return
	_sync_send_shortcut()
	_update_density()
	_sync_local_identity()
	_sync_quick_prompts()
	_apply_dark_and_wallpaper_style()


func _sync_send_shortcut() -> void:
	var mode: ComposerInput.SendShortcut = ComposerInput.SendShortcut.ENTER
	if str(_prefs.get_value("send_shortcut")) == "ctrl_enter":
		mode = ComposerInput.SendShortcut.CTRL_ENTER
	_input.set_send_shortcut(mode)


func _ensure_wallpaper_node() -> void:
	if _wallpaper_rect != null:
		return
	_background.clip_children = CanvasItem.CLIP_CHILDREN_AND_DRAW
	_wallpaper_mat = ShaderMaterial.new()
	_wallpaper_mat.shader = WallpaperShader
	_wallpaper_rect = TextureRect.new()
	_wallpaper_rect.name = "ChatWallpaper"
	_wallpaper_rect.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	_wallpaper_rect.mouse_filter = Control.MOUSE_FILTER_IGNORE
	_wallpaper_rect.expand_mode = TextureRect.EXPAND_IGNORE_SIZE
	_wallpaper_rect.stretch_mode = TextureRect.STRETCH_KEEP_ASPECT_COVERED
	_wallpaper_rect.material = _wallpaper_mat
	_wallpaper_rect.visible = false
	_background.add_child(_wallpaper_rect)


func _apply_dark_and_wallpaper_style() -> void:
	if not is_node_ready():
		return
	var is_dark := _ui_style != null and _ui_style.is_dark()
	_apply_header_colors(is_dark)
	_apply_wallpaper_visual(is_dark)


func _apply_header_colors(is_dark: bool) -> void:
	_title.add_theme_color_override("font_color", Tokens.SETTINGS_INK_DARK if is_dark else Tokens.SETTINGS_INK)
	_status.add_theme_color_override("font_color", STATUS_TEXT_DARK if is_dark else STATUS_TEXT_LIGHT)


func _apply_wallpaper_visual(is_dark: bool) -> void:
	if _wallpaper_rect == null:
		_ensure_wallpaper_node()
	var wallpaper: Dictionary = _ui_style.get_wallpaper_config() if _ui_style != null else {}
	var is_enabled := bool(wallpaper.get("enabled", false))
	var texture := _load_wallpaper_texture(is_enabled, str(wallpaper.get("path", "")))
	_wallpaper_rect.texture = texture
	_wallpaper_rect.visible = texture != null
	if texture == null:
		return
	var blur := clampf(float(wallpaper.get("blur", DEFAULT_WALLPAPER_BLUR)), MIN_WALLPAPER_BLUR, MAX_WALLPAPER_BLUR)
	var mask := clampi(int(wallpaper.get("mask", DEFAULT_WALLPAPER_MASK)), -WALLPAPER_MASK_LIMIT, WALLPAPER_MASK_LIMIT)
	var mask_color := Color.WHITE if mask >= 0 else Color.BLACK
	mask_color.a = float(absi(mask)) / PERCENT_SCALE
	_wallpaper_mat.set_shader_parameter("blur_radius", blur)
	_wallpaper_mat.set_shader_parameter("mask_color", mask_color)
	_wallpaper_mat.set_shader_parameter("brightness", DARK_WALLPAPER_BRIGHTNESS if is_dark else 1.0)


func _load_wallpaper_texture(is_enabled: bool, path: String) -> Texture2D:
	if not is_enabled or _local_assets == null or path.is_empty():
		_loaded_wallpaper_path = ""
		_loaded_wallpaper_tex = null
		return null
	if path == _loaded_wallpaper_path and _loaded_wallpaper_tex != null:
		return _loaded_wallpaper_tex
	_loaded_wallpaper_path = path
	_loaded_wallpaper_tex = _local_assets.load_texture(path)
	return _loaded_wallpaper_tex


func _sync_local_identity() -> void:
	if _prefs != null:
		var custom_title := str(_prefs.get_value("local_chat_title")).strip_edges()
		_title.text = custom_title if not custom_title.is_empty() else "和天依聊聊"
	var resolved_avatar := _resolved_agent_avatar()
	_avatar.texture = resolved_avatar if resolved_avatar != null else DefaultChatAvatar
	_scroll.set_agent_avatar(resolved_avatar)


func _resolved_agent_avatar() -> Texture2D:
	if _prefs != null and _local_assets != null:
		var path := str(_prefs.get_value("local_agent_avatar_path"))
		if not path.is_empty():
			var local_texture: Texture2D = _local_assets.load_texture(path)
			if local_texture != null:
				return local_texture
	return _server_agent_avatar


func _sync_quick_prompts() -> void:
	if _prefs == null:
		return
	var raw_prompts: Variant = _prefs.get_value("quick_prompts")
	var prompts: Array[String] = []
	if raw_prompts is Array:
		for value in raw_prompts:
			if value is String:
				prompts.append(value)
	var should_show_empty := bool(_prefs.get_value("show_quick_prompts_empty"))
	_quick_prompts.visible = should_show_empty and not prompts.is_empty()
	for child in _quick_prompts.get_children():
		_quick_prompts.remove_child(child)
		child.queue_free()
	for prompt in prompts:
		var button := Button.new()
		button.text = prompt
		button.custom_minimum_size = Vector2(0, QUICK_PROMPT_HEIGHT)
		button.theme_type_variation = &"ChatPillButton"
		button.mouse_default_cursor_shape = Control.CURSOR_POINTING_HAND
		UiMotion.bind_tactile_press(button, func() -> UiStyleController: return _ui_style)
		button.pressed.connect(_on_quick_prompt_pressed.bind(prompt))
		_quick_prompts.add_child(button)
	_sync_composer_prompt_button(prompts, bool(_prefs.get_value("show_quick_prompts_composer")))


func _sync_composer_prompt_button(prompts: Array[String], is_enabled: bool) -> void:
	if _composer_prompt_btn == null:
		var toolbar := _image_button.get_parent() as HBoxContainer
		if toolbar == null:
			return
		_composer_prompt_btn = Button.new()
		_composer_prompt_btn.name = "QuickPromptTool"
		_composer_prompt_btn.text = "快捷语"
		_composer_prompt_btn.tooltip_text = "插入常用快捷语"
		_composer_prompt_btn.custom_minimum_size = Vector2(0, QUICK_PROMPT_HEIGHT)
		_composer_prompt_btn.theme_type_variation = &"SettingsButton"
		_composer_prompt_btn.pressed.connect(_on_composer_prompt_button_pressed)
		toolbar.add_child(_composer_prompt_btn)
		toolbar.move_child(_composer_prompt_btn, _volume_button.get_index() + 1)
		_composer_prompt_menu = PopupMenu.new()
		_composer_prompt_menu.id_pressed.connect(_on_composer_prompt_menu_id_pressed)
		add_child(_composer_prompt_menu)
	_composer_prompt_btn.visible = is_enabled and not prompts.is_empty()
	_composer_prompt_menu.clear()
	for index in prompts.size():
		_composer_prompt_menu.add_item(str(prompts[index]), index)


func _on_composer_prompt_button_pressed() -> void:
	if _composer_prompt_menu == null or _composer_prompt_menu.item_count == 0:
		return
	var pos := (
		_composer_prompt_btn.get_global_rect().position
		if get_viewport().gui_embed_subwindows
		else _composer_prompt_btn.get_screen_position()
	)
	_composer_prompt_menu.popup(Rect2i(Vector2i(pos) - PROMPT_MENU_OFFSET, Vector2i(PROMPT_MENU_WIDTH, 0)))


func _on_composer_prompt_menu_id_pressed(id: int) -> void:
	if _composer_prompt_menu == null:
		return
	var index := _composer_prompt_menu.get_item_index(id)
	if index >= 0:
		_fill_quick_prompt(_composer_prompt_menu.get_item_text(index))


func _initialize() -> void:
	if _is_initialized or not is_instance_valid(_session):
		return
	_is_initialized = true
	_session.user_avatar_changed.connect(_on_session_user_avatar_changed)
	_session.agent_avatar_changed.connect(_on_session_agent_avatar_changed)
	_session.message_audio_changed.connect(_on_session_message_audio_changed)
	_session.user_audio_changed.connect(_on_session_user_audio_changed)
	_session.message_image_changed.connect(_on_session_message_image_changed)
	_session.message_changed.connect(_on_session_message_changed)
	_session.state_changed.connect(_on_session_state_changed)
	_on_session_user_avatar_changed(_session.get_user_avatar())
	_on_session_agent_avatar_changed(_session.get_agent_avatar())
	_restore_drafts()
	_volume.set_value_no_signal(float(_session.get_audio_state().get("volume", 1.0)))
	_on_session_state_changed(_session.get_state())
	_refresh()


func _bind_connection_actions() -> void:
	_connection_retry = Button.new()
	_connection_retry.name = "ConnectionRetry"
	_connection_retry.text = "重试连接"
	_connection_retry.theme_type_variation = &"SettingsButton"
	_connection_retry.visible = false
	_connection_retry.pressed.connect(_on_connection_retry_pressed)
	_status_row.add_child(_connection_retry)
	_connection_cancel = Button.new()
	_connection_cancel.name = "ConnectionCancel"
	_connection_cancel.text = "取消连接"
	_connection_cancel.theme_type_variation = &"SettingsButton"
	_connection_cancel.visible = false
	_connection_cancel.pressed.connect(_on_connection_cancel_pressed)
	_status_row.add_child(_connection_cancel)


func _sync_connection_actions(state: Dictionary) -> void:
	var is_pending := _get_connection_phase(state) in PENDING_CONNECTION_PHASES
	_connection_cancel.visible = is_pending
	_connection_retry.visible = is_pending or str(state.get("code", "")) == ChatSession.CODE_CANCELLED


func _on_volume_button_pressed() -> void:
	if _volume_trigger != null and not _volume_trigger.consume_open_request():
		return
	var popup := _volume_popup
	var button := _volume_button
	var popup_position := (
		button.get_global_rect().position if get_viewport().gui_embed_subwindows else button.get_screen_position()
	)
	popup_position.y -= popup.size.y + UiStyleController.SPACE_SM
	popup.popup(Rect2i(Vector2i(popup_position), popup.size))
	UiMotion.reveal_overlay(_volume_margin, POPUP_REVEAL_SCALE, POPUP_REVEAL_OFFSET, POPUP_REVEAL_SECONDS, _ui_style)


func _send() -> void:
	if not is_instance_valid(_session):
		return
	_session.note_read_interaction()
	# 正在输入仅作输入态提示，失败不影响消息发送。
	var _unused_typing_error: Error = _session.set_typing(false)
	var has_text := not _input.text.strip_edges().is_empty()
	var has_attachment := not _attachment.is_empty()
	if not has_text and not has_attachment:
		return
	if _get_connection_phase(_session.get_state()) in [ConnectionPhase.IDLE, ConnectionPhase.AUTH_REJECTED]:
		ErrorDialog.present(self, "未连接，消息未发送。")
		return
	if has_attachment and not _confirm_attachment(null):
		return
	if has_text and not _session.send_text(_input.text).is_empty():
		_input.clear()
		if _text_draft != null:
			_text_draft.clear()
		_last_error_code = ""
		_update_auto_height()


# 文本自动增高只决定下限：手动拖过的高度不会被一段短文本压回去。
func _on_input_text_changed() -> void:
	# 正在输入状态仅作弱提示，失败时无需打断编辑。
	if is_instance_valid(_session):
		var _unused_typing_error: Error = _session.set_typing(not _input.text.is_empty(), _input.text.length())
		if not _input.text.is_empty() and _prefs != null and bool(_prefs.get_value("voice_pause_on_typing")):
			_session.pause_voice()
	_update_auto_height()


func _on_session_agent_avatar_changed(texture: Texture2D) -> void:
	_server_agent_avatar = texture
	_sync_local_identity()


func _on_input_image_pasted(image: Image) -> void:
	if not is_instance_valid(_session):
		return
	_session.set_image_selecting(true)
	var result: Dictionary = Attachment.encode_image(image)
	_on_files_image_selected(result)
	if not bool(result.get("ok", false)):
		return
	var should_send_directly := _prefs != null and str(_prefs.get_value("paste_image_action")) == "send"
	if should_send_directly and not _should_default_preview_image():
		_confirm_attachment(null)


func _update_auto_height() -> void:
	var lines: int = _input.get_line_count()
	for line_index in _input.get_line_count():
		lines += _input.get_line_wrap_count(line_index)
	_auto_height = clampf(lines * COMPOSER_LINE_HEIGHT + COMPOSER_PADDING, MIN_COMPOSER_HEIGHT, AUTO_MAX_HEIGHT)
	_apply_height()


func _apply_height() -> void:
	_input.custom_minimum_size.y = clampf(maxf(_auto_height, _manual_height), MIN_COMPOSER_HEIGHT, MAX_COMPOSER_HEIGHT)


# 往上拖 relative.y 为负，所以用减法：base - delta 就是「变高」。
func _on_composer_drag_moved(delta_y: float) -> void:
	var base_height := _manual_height if _manual_height > 0.0 else _auto_height
	_manual_height = clampf(base_height - delta_y, MIN_COMPOSER_HEIGHT, MAX_COMPOSER_HEIGHT)
	_apply_height()


func _on_composer_drag_committed() -> void:
	if _manual_height > 0.0:
		composer_height_changed.emit(_manual_height)


func _on_files_image_selected(result: Dictionary) -> void:
	if not is_instance_valid(_session):
		return
	_image_status.show()
	if not bool(result.get("ok", false)):
		_image_status.text = ""
		_image_status.hide()
		var message := str(IMAGE_ERROR_TEXT.get(str(result.get("code", "")), "图片格式无效或文件已损坏。"))
		ErrorDialog.present(self, message)
		_session.set_image_selecting(false)
		return
	_apply_attachment(result)
	_persist_attachment()
	if _should_default_preview_image():
		_preview_attachment()


func _apply_attachment(result: Dictionary) -> void:
	_attachment = result.duplicate()
	_attachment_thumbnail.texture = result.get("texture") as Texture2D
	_attachment_bar.show()
	_image_status.text = ""
	_image_status.hide()


func _should_default_preview_image() -> bool:
	return _ui_style == null or _ui_style.should_default_preview_image()


func _preview_attachment() -> void:
	if _attachment.is_empty():
		return
	var texture := _attachment.get("texture") as Texture2D
	var visual := _attachment.get("visual") as ImagePresentation
	var provider: Callable = func() -> Variant: return visual if visual != null else texture
	attachment_requested.emit(provider, _confirm_attachment)


func _confirm_attachment(_texture: Texture2D) -> bool:
	if _attachment.is_empty() or not is_instance_valid(_session):
		return false
	var id: String = _session.send_image(_attachment.get("bytes", PackedByteArray()), str(_attachment.get("mime", "")))
	if id.is_empty():
		_image_status.text = ""
		_image_status.hide()
		ErrorDialog.present(self, "图片暂时无法发送，请检查当前连接后重试。图片已保留。")
		return false
	_clear_attachment(false)
	return true


func _clear_attachment(is_canceled: bool) -> void:
	_reset_attachment_ui()
	if _drafts != null and not _scope.is_empty():
		# 草稿清理失败由 DraftStore 记录。
		var _unused_clear_error: Error = _drafts.clear_attachment(_scope, IMAGE_DRAFT_KEY)
	if is_canceled and is_instance_valid(_session):
		_session.set_image_selecting(false)
	attachment_cleared.emit()


# 同一帧内多个流式分片只刷新一次，避免重复深拷贝和整表重排。
func _schedule_refresh() -> void:
	if _is_refresh_queued:
		return
	_is_refresh_queued = true
	_refresh.call_deferred()


func _fill_quick_prompt(prompt_text: String) -> void:
	_input.text = prompt_text
	_input.grab_focus()
	_input.set_caret_column(prompt_text.length())
	_on_input_text_changed()
	if _text_draft != null:
		_text_draft.flush()


func _refresh() -> void:
	_is_refresh_queued = false
	if not is_inside_tree() or is_queued_for_deletion() or not _is_initialized or not is_instance_valid(_session):
		return
	var should_retry_unread := _has_pending_unread_jump
	var messages := _session.get_messages_view()
	_announce_message_failures(messages)
	_scroll.set_messages(messages)
	_sync_empty_welcome(messages)
	_on_scroll_visible_messages_changed(_scroll.get_visible_ids())
	_apply_reading()
	if should_retry_unread and _has_pending_unread_jump:
		_has_pending_unread_jump = false
		_jump_reading()


func _sync_empty_welcome(messages: Array[Dictionary]) -> void:
	var history := _session.get_history_state()
	var phase := int(history.get("phase", HistorySync.HistoryPhase.IDLE))
	_empty_welcome.visible = (
		messages.is_empty()
		and (
			phase
			in [
				HistorySync.HistoryPhase.COMPLETE,
				HistorySync.HistoryPhase.SKIPPED,
				HistorySync.HistoryPhase.IDLE,
			]
		)
	)


func _on_scroll_visible_messages_changed(ids: Array[String]) -> void:
	if not is_instance_valid(_session):
		return
	for id in ids:
		_scroll.set_audio_state(id, _session.get_message_audio(id))
		var user_audio := _session.get_user_audio(id)
		if not user_audio.is_empty():
			_scroll.set_user_audio_state(id, user_audio)
		_session.request_message_image(id)
		_scroll.set_image_state(id, _session.get_message_image(id))
	_update_latest_visibility()
	_report_reading()


func _to_latest() -> void:
	if not is_instance_valid(_session):
		return
	_has_pending_unread_jump = false
	_session.dismiss_unread()
	_unread.hide()
	_scroll.scroll_to_latest()
	_latest.hide()
	_report_reading.call_deferred()


func _sync_composer_focus_border() -> void:
	if _composer_box_style == null:
		return
	var is_crystal: bool = _ui_style != null and _ui_style.is_crystal()
	var is_dark: bool = _ui_style != null and _ui_style.is_dark()
	var is_yellow: bool = _ui_style != null and _ui_style.is_yellow_accent()
	var palette: Dictionary = (
		_ui_style.get_accent_palette() if _ui_style != null else {"accent": Tokens.ACCENT, "deep": Tokens.ACCENT_DEEP}
	)
	var accent: Color = palette.get("accent", Tokens.ACCENT)
	var normal_border := Tokens.BORDER_CRYSTAL_INPUT if is_crystal else Tokens.BORDER_FLAT
	if is_dark:
		_composer_box_style.border_color = accent if _is_input_focused else Color(0, 0, 0, 0)
		_composer_box_style.set_border_width_all(2 if _is_input_focused else 0)
	elif is_yellow:
		_composer_box_style.border_color = palette.get("deep", Tokens.ACCENT_DEEP)
		_composer_box_style.set_border_width_all(2 if _is_input_focused else 1)
	else:
		_composer_box_style.border_color = accent if _is_input_focused else normal_border
		_composer_box_style.set_border_width_all(2 if _is_input_focused else 1)


func _on_session_state_changed(state: Dictionary) -> void:
	_update_history_status(state)
	_sync_connection_actions(state)
	var phase := _get_connection_phase(state)
	_status.text = str(CONNECTION_LABELS.get(phase, ""))
	if phase == ConnectionPhase.IDLE and str(state.get("code", "")) == ChatSession.CODE_CANCELLED:
		_status.text = "连接已取消，可重试"
	var dot_color := DOT_OFFLINE
	if phase == ConnectionPhase.READY:
		dot_color = DOT_ONLINE
	elif phase in PENDING_CONNECTION_PHASES:
		dot_color = DOT_BUSY
	if bool(state.get("thinking", false)):
		_status.text = "天依正在想一想…"
		dot_color = DOT_THINKING
	if bool(state.get("speaking", false)):
		_status.text += " · 正在播放语音"
	_status_dot_style.bg_color = dot_color
	if phase == ConnectionPhase.AUTH_REJECTED:
		if not _has_announced_auth:
			_has_announced_auth = true
			ErrorDialog.present(self, "登录状态已失效，请重新登录。")
	else:
		_has_announced_auth = false
	_announce_chat_code(str(state.get("code", "")))


func _on_session_message_audio_changed(id: String, state: Dictionary) -> void:
	_scroll.set_audio_state(id, state)


func _on_session_user_audio_changed(id: String, state: Dictionary) -> void:
	_scroll.set_user_audio_state(id, state)


func _on_scroll_audio_action_requested_async(id: String, action: String) -> void:
	if not is_instance_valid(_session):
		return
	match action:
		MessageBubble.ACTION_USER_PLAY:
			var _unused_result: Dictionary = await _session.play_user_audio_async(id)
		MessageBubble.ACTION_USER_RETRY:
			var _unused_retry_result: Dictionary = await _session.play_user_audio_async(id, true)
		MessageBubble.ACTION_USER_STOP:
			_session.stop_user_audio()
		MessageAudio.ACTION_PLAY:
			_session.replay(id)
		MessageAudio.ACTION_PAUSE:
			_session.pause_replay()
		MessageAudio.ACTION_RESUME:
			_session.resume_replay()
		MessageAudio.ACTION_STOP:
			_session.stop_replay()


func _apply_reading() -> void:
	if not is_instance_valid(_session):
		return
	var reading: Dictionary = _session.get_reading_state()
	if bool(reading.get(ReadingPositionStore.KEY_PENDING, true)):
		return
	if str(reading.get(ReadingPositionStore.KEY_TARGET_ID, "")).is_empty():
		_unread.hide()
		return
	if bool(reading.get(ReadingPositionStore.KEY_LOCATED, false)):
		_unread.hide()
		return
	if bool(reading.get(ReadingPositionStore.KEY_MANUAL, false)):
		_unread.show()
		if _scroll.has_message(str(reading.get(ReadingPositionStore.KEY_TARGET_ID, ""))):
			_session.reading_located()
	else:
		_jump_reading()


func _jump_reading() -> void:
	if not is_instance_valid(_session):
		return
	var reading: Dictionary = _session.get_reading_state()
	if bool(reading.get(ReadingPositionStore.KEY_PENDING, true)):
		return
	var target := str(reading.get(ReadingPositionStore.KEY_TARGET_ID, ""))
	if target.is_empty():
		_has_pending_unread_jump = false
		_unread.hide()
		return
	if not _scroll.scroll_to_message(target):
		_has_pending_unread_jump = true
		_session.load_older_history()
		return
	_has_pending_unread_jump = false
	_session.reading_located()
	_unread.hide()
	_update_latest_visibility()
	_report_reading.call_deferred()


func _request_unread() -> void:
	if not is_instance_valid(_session):
		return
	_session.note_read_interaction()
	_jump_reading()


# 用户真实滚动会取消待执行的未读跳转，避免下一页到达后反向拉回。
func _on_scroll_user_interacted() -> void:
	if not is_instance_valid(_session):
		return
	_has_pending_unread_jump = false
	_session.note_read_interaction()


func _update_latest_visibility() -> void:
	_latest.visible = not _scroll.is_at_latest()


func _on_scroll_at_latest_changed(is_at_latest: bool) -> void:
	_latest.visible = not is_at_latest


func _report_reading() -> void:
	if is_inside_tree() and is_instance_valid(_session):
		_session.report_visible_messages(
			_scroll.get_visible_ids(), is_visible_in_tree() and window_system.is_focused(get_window())
		)


func _on_scroll_image_action_requested(id: String, action: String) -> void:
	if not is_instance_valid(_session):
		return
	if action == MessageBubble.ACTION_RETRY:
		_session.request_message_image(id, true)
	else:
		var session := _session
		var provider: Callable = func() -> Variant:
			if not is_instance_valid(session) or session != _session:
				return null
			var visual: Variant = session.preview_message_visual(id)
			if visual != null:
				return visual
			var texture := session.preview_message_image(id)
			if texture == null:
				session.request_message_image(id, true)
			return texture
		image_requested.emit(provider)


func _on_scroll_delivery_action_requested(id: String, action: String) -> void:
	if not is_instance_valid(_session):
		return
	if action == MessageBubble.ACTION_RETRY:
		_session.retry_message_async(id)
	elif action == MessageBubble.ACTION_DELETE:
		_session.delete_message_async(id)


func _restore_drafts() -> void:
	if _drafts == null or _scope.is_empty():
		return
	_text_draft = DraftAutosave.new()
	_text_draft.bind(_input, _drafts, _scope, TEXT_DRAFT_KEY)
	if not _input.text.is_empty():
		_input.set_caret_column(_input.text.length())
		_update_auto_height()
	var stored: Dictionary = _drafts.read_attachment(_scope, IMAGE_DRAFT_KEY)
	if stored.is_empty():
		return
	if not bool(stored.get("ok", false)):
		# 草稿清理失败已由 DraftStore._save 内部记录。
		var _clear_err: Error = _drafts.clear_attachment(_scope, IMAGE_DRAFT_KEY)
		_show_image_restore_error()
		return
	var bytes: PackedByteArray = stored.get("bytes", PackedByteArray())
	var result: Dictionary = Attachment.decode_bytes(bytes, str(stored.get("mime", "")))
	if bool(result.get("ok", false)):
		_apply_attachment(result)
	else:
		# 草稿清理失败已由 DraftStore._save 内部记录。
		var _invalid_clear_err: Error = _drafts.clear_attachment(_scope, IMAGE_DRAFT_KEY)
		_show_image_restore_error()


func _persist_attachment() -> void:
	if _drafts == null or _scope.is_empty() or _attachment.is_empty():
		return
	var bytes: PackedByteArray = _attachment.get("bytes", PackedByteArray())
	var error := int(_drafts.write_attachment(_scope, IMAGE_DRAFT_KEY, bytes, str(_attachment.get("mime", ""))))
	_has_attachment_save_failure = error != OK


func _show_image_restore_error() -> void:
	_image_status.text = "上次未发送的图片无法恢复。"
	_image_status.show()
	_session.set_image_selecting(false)


func _update_density() -> void:
	var is_compact := size.x < COMPACT_BREAKPOINT
	_latest.text = "最新" if is_compact else "回到最新"
	_latest.tooltip_text = "回到最新消息"
	_unread.text = "未读" if is_compact else "定位未读"
	_unread.tooltip_text = "定位未读消息"
	if is_instance_valid(_hint):
		var is_ctrl_shortcut := _prefs != null and str(_prefs.get_value("send_shortcut")) == "ctrl_enter"
		if is_ctrl_shortcut:
			_hint.text = "Ctrl+Enter 发送" if is_compact else "Ctrl+Enter 发送 · Enter 换行"
		else:
			_hint.text = "Enter 发送" if is_compact else "Enter 发送 · Shift+Enter 换行"


func _sync_older_state(history: Dictionary) -> void:
	var older_state: VirtualMessageList.OlderState = VirtualMessageList.OlderState.IDLE
	match str(history.get("older", HistorySync.STATUS_IDLE)):
		HistorySync.STATUS_LOADING:
			older_state = VirtualMessageList.OlderState.LOADING
		HistorySync.STATUS_EXHAUSTED:
			older_state = VirtualMessageList.OlderState.EXHAUSTED
	_scroll.set_older_state(older_state)


func _update_history_status(state: Dictionary) -> void:
	var raw_history: Variant = state.get("history")
	var history: Dictionary = raw_history if raw_history is Dictionary else {}
	_sync_older_state(history)
	var is_storage_broken := (
		str(history.get("storage", "")) == HistorySync.STATUS_UNAVAILABLE
		or str(history.get("code", "")) in STORAGE_ERROR_CODES
	)
	var is_resetting := str(history.get("storage", "")) == HistorySync.STATUS_RESETTING
	_apply_history_buttons(history, is_storage_broken, is_resetting)
	_history_status.text = _history_status_text(history, is_storage_broken, is_resetting)
	_announce_history_phase(history)
	_apply_reading()
	_sync_history_banner(int(history.get("phase", HistorySync.HistoryPhase.IDLE)))


func _apply_history_buttons(history: Dictionary, is_storage_broken: bool, is_resetting: bool) -> void:
	var phase: int = history.get("phase", HistorySync.HistoryPhase.IDLE)
	var can_retry := not is_storage_broken and not is_resetting
	_history_retry.visible = (
		phase in [HistorySync.HistoryPhase.FIRST_FAILED, HistorySync.HistoryPhase.FAILED] and can_retry
	)
	_history_skip.visible = phase == HistorySync.HistoryPhase.FIRST_FAILED and can_retry
	_history_reset.visible = is_storage_broken and not is_resetting


func _history_status_text(history: Dictionary, is_storage_broken: bool, is_resetting: bool) -> String:
	if is_resetting:
		return "正在重建本地缓存…"
	if is_storage_broken:
		return "本地聊天缓存异常（%s），可尝试重建本地缓存。" % str(history.get("code", HistorySync.CODE_STORAGE_UNAVAILABLE))
	return HISTORY_PHASE_LABELS.get(history.get("phase", HistorySync.HistoryPhase.IDLE), "")


func _announce_history_phase(history: Dictionary) -> void:
	if history.get("phase", HistorySync.HistoryPhase.IDLE) != _last_history_phase:
		_last_history_phase = int(history.get("phase", HistorySync.HistoryPhase.IDLE))
		if _last_history_phase == HistorySync.HistoryPhase.SKIPPED:
			ToastOverlay.present_in(
				self, "已跳过历史同步。", ToastOverlay.KIND_INFO, ToastOverlay.DEFAULT_SECONDS, _ui_style
			)
		_present_history_failure(history)
	if history.get("incomplete", false) and not _has_announced_history_incomplete:
		_has_announced_history_incomplete = true
		ToastOverlay.present_in(self, "部分历史可能缺失。", ToastOverlay.KIND_WARNING, ToastOverlay.DEFAULT_SECONDS, _ui_style)


# 历史版本冲突已由同步层自动重新同步过一次，仍失败时只写日志、不弹窗；横幅里的重试按钮保留。
func _present_history_failure(history: Dictionary) -> void:
	if str(history.get("code", "")) == HistorySync.CODE_HISTORY_EPOCH_MISMATCH:
		return
	if history.get("phase", HistorySync.HistoryPhase.IDLE) == HistorySync.HistoryPhase.FIRST_FAILED:
		ErrorDialog.present(self, "首批历史加载失败，可重试或跳过。")
	elif history.get("phase", HistorySync.HistoryPhase.IDLE) == HistorySync.HistoryPhase.FAILED:
		ToastOverlay.present_in(
			self, "较早历史加载失败，已加载内容保留。", ToastOverlay.KIND_WARNING, ToastOverlay.DEFAULT_SECONDS, _ui_style
		)


func _sync_history_banner(phase: int) -> void:
	var is_shown := (
		not _history_status.text.is_empty() or _history_retry.visible or _history_skip.visible or _history_reset.visible
	)
	_history_row.visible = is_shown
	_history_banner.visible = is_shown
	if is_shown:
		var kind := (
			StatusBanner.StatusKind.INFO
			if phase == HistorySync.HistoryPhase.FIRST_LOADING
			else StatusBanner.StatusKind.MUTED
		)
		StatusBanner.apply_surface_status(_history_banner, _history_status, kind, _ui_style)


func _confirm_reset_history() -> void:
	var dialog := DecisionDialogScene.instantiate() as DecisionDialog
	dialog.title = "重建本地历史"
	dialog.dialog_text = "将备份当前本地库并重新同步服务端历史。未发送消息不会自动重发，可在 recovery 备份中恢复。"
	dialog.ok_button_text = "重建"
	dialog.is_destructive = true
	dialog.confirmed.connect(_on_history_reset_confirmed)
	dialog.confirmed.connect(dialog.queue_free)
	dialog.canceled.connect(dialog.queue_free)
	add_child(dialog)
	dialog.popup_centered()


func _announce_chat_code(code: String) -> void:
	if code.is_empty():
		_last_error_code = ""
		return
	if code == _last_error_code:
		return
	_last_error_code = code
	var text := str(CHAT_ERROR_TEXT.get(code, "服务器暂时无法处理，请稍后重试。"))
	if not text.is_empty():
		ErrorDialog.present(self, text)


func _announce_message_failures(messages: Array[Dictionary]) -> void:
	var retained: Dictionary[String, bool] = {}
	for message in messages:
		var id := str(message.get("id", ""))
		if id.is_empty():
			continue
		if _announced_messages.has(id):
			retained[id] = true
			continue
		if str(message.get("status", "")) != MessageDelivery.STATUS_FAILED:
			continue
		retained[id] = true
		# 从本地库恢复的失败记录由气泡提示，不再每次启动弹阻塞框。
		if bool(message.get("restored", false)):
			continue
		if str(message.get("code", "")) == MessageDelivery.CODE_DELIVERY_UNCERTAIN:
			ErrorDialog.present(self, "消息未确认送达，请刷新核实。")
		else:
			ErrorDialog.present(self, "发送失败")
	_announced_messages = retained


func _bind_control_actions() -> void:
	_volume_button.pressed.connect(_on_volume_button_pressed)
	_input.focus_entered.connect(_on_input_focus_entered)
	_input.focus_exited.connect(_on_input_focus_exited)
	resized.connect(_on_resized)
	_composer.drag_moved.connect(_on_composer_drag_moved)
	_composer.drag_committed.connect(_on_composer_drag_committed)
	_bind_connection_actions()
	_history_retry.pressed.connect(_on_history_retry_pressed)
	_history_skip.pressed.connect(_on_history_skip_pressed)
	_history_reset.pressed.connect(_on_history_reset_pressed)
	_scroll.audio_action_requested.connect(_on_scroll_audio_action_requested_async)
	_scroll.image_action_requested.connect(_on_scroll_image_action_requested)
	_scroll.delivery_action_requested.connect(_on_scroll_delivery_action_requested)
	_scroll.visible_messages_changed.connect(_on_scroll_visible_messages_changed)
	_scroll.at_latest_changed.connect(_on_scroll_at_latest_changed)
	_scroll.user_interacted.connect(_on_scroll_user_interacted)
	_scroll.older_history_requested.connect(_on_scroll_older_history_requested)
	_latest.pressed.connect(_on_latest_pressed)
	_unread.pressed.connect(_on_unread_pressed)
	_input.send_requested.connect(_on_input_send_requested)
	_input.image_pasted.connect(_on_input_image_pasted)
	_image_button.pressed.connect(_on_image_button_pressed)
	files.bind(_picker)
	files.image_selected.connect(_on_files_image_selected)
	files.canceled.connect(_on_files_canceled)
	_preview_button.pressed.connect(_on_preview_image_pressed)
	_remove_button.pressed.connect(_on_remove_image_pressed)
	_input.text_changed.connect(_on_input_text_changed)
	_volume.value_changed.connect(_on_volume_value_changed)
	_send_button.pressed.connect(_on_send_pressed)
	get_window().focus_entered.connect(_on_window_focus_entered)


func _disconnect_session_signals() -> void:
	if not _is_initialized or not is_instance_valid(_session):
		return
	_session.user_avatar_changed.disconnect(_on_session_user_avatar_changed)
	_session.agent_avatar_changed.disconnect(_on_session_agent_avatar_changed)
	_session.message_audio_changed.disconnect(_on_session_message_audio_changed)
	_session.user_audio_changed.disconnect(_on_session_user_audio_changed)
	_session.message_image_changed.disconnect(_on_session_message_image_changed)
	_session.message_changed.disconnect(_on_session_message_changed)
	_session.state_changed.disconnect(_on_session_state_changed)


func _get_connection_phase(state: Dictionary) -> int:
	var name := str(state.get("phase", ""))
	for phase: int in ConnectionPhase.values():
		if WebSocketTransport.phase_text(phase) == name:
			return phase
	return UNKNOWN_CONNECTION_PHASE


func _reset_attachment_ui() -> void:
	_attachment = {}
	_attachment_thumbnail.texture = null
	_attachment_bar.hide()
	_image_status.text = ""
	_image_status.hide()
	_has_attachment_save_failure = false


func _on_style_changed() -> void:
	_apply_ui_style()


func _on_resized() -> void:
	_update_density()


func _on_latest_pressed() -> void:
	_to_latest()


func _on_unread_pressed() -> void:
	_request_unread()


func _on_input_send_requested() -> void:
	_send()


func _on_send_pressed() -> void:
	_send()


func _on_preview_image_pressed() -> void:
	_preview_attachment()


func _on_remove_image_pressed() -> void:
	_clear_attachment(true)


func _on_window_focus_entered() -> void:
	_report_reading()


func _on_session_message_changed() -> void:
	_schedule_refresh()


func _on_history_retry_pressed() -> void:
	if is_instance_valid(_session):
		_session.retry_history()


func _on_history_skip_pressed() -> void:
	if is_instance_valid(_session):
		_session.skip_history()


func _on_history_reset_confirmed() -> void:
	if is_instance_valid(_session):
		_session.reset_history_storage()


func _on_scroll_older_history_requested() -> void:
	if is_instance_valid(_session):
		_session.load_older_history()


func _on_files_canceled() -> void:
	if is_instance_valid(_session):
		_session.set_image_selecting(false)


func _on_connection_retry_pressed() -> void:
	if is_instance_valid(_session):
		_session.retry_connection()


func _on_connection_cancel_pressed() -> void:
	if is_instance_valid(_session):
		_session.cancel_connection()


func _on_history_reset_pressed() -> void:
	if is_instance_valid(_session):
		_confirm_reset_history()


func _on_session_user_avatar_changed(texture: Texture2D) -> void:
	_scroll.set_user_avatar(texture)


func _on_session_message_image_changed(id: String, state: Dictionary) -> void:
	_scroll.set_image_state(id, state)


func _on_input_focus_entered() -> void:
	_is_input_focused = true
	_sync_composer_focus_border()


func _on_input_focus_exited() -> void:
	_is_input_focused = false
	_sync_composer_focus_border()


func _on_quick_prompt_pressed(prompt: String) -> void:
	_fill_quick_prompt(prompt)


func _on_image_button_pressed() -> void:
	if is_instance_valid(_session):
		_session.set_image_selecting(true)
		files.select_image()


func _on_volume_value_changed(value: float) -> void:
	if is_instance_valid(_session):
		_session.set_volume(value)
