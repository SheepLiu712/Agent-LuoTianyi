extends Control
## 主聊天工作区壳：组合导航、角色与聊天视图，协调作用域、分栏、主题与语音表情。

signal avatar_edit_requested(side: String)
signal chat_requested
signal dynamics_requested
signal settings_requested
signal logs_requested
signal dynamic_post_requested(post: Dictionary)
signal image_requested(provider: Callable)
signal attachment_requested(provider: Callable, confirm: Callable)
signal attachment_cleared

const AvatarPanel = preload("res://src/avatar/avatar_panel.gd")
const ChatView = preload("res://src/ui/chat_view.gd")
const ChatSession = preload("res://src/session/chat_session.gd")
const DynamicsController = preload("res://src/session/dynamics_controller.gd")
const SettingsStore = preload("res://src/storage/settings_store.gd")
const DraftStore = preload("res://src/storage/draft_store.gd")
const ClientPreferences = preload("res://src/application/client_preferences.gd")
const UiStyleController = preload("res://src/application/ui_style_controller.gd")
const LocalAssetStore = preload("res://src/storage/local_asset_store.gd")
const ClientLog = preload("res://src/logging/client_log.gd")
const ModuleLogger = preload("res://src/logging/module_logger.gd")
const LogEvents = preload("res://src/logging/log_events.gd")
const LogSchema = preload("res://src/logging/log_schema.gd")
const AccountScope = preload("res://src/domain/account_scope.gd")
const ExpressionFallback = preload("res://src/avatar/expression_fallback.gd")
const UiMotion = preload("res://src/ui/ui_motion.gd")
const Tokens = preload("res://src/ui/design_tokens.gd")
const SplitLayout = preload("res://src/ui/workspace_split_layout.gd")
const TIANYI_AVATAR := preload("res://assets/ui/tianyi_icon.png")
const MAX_UNREAD_BADGE := 99
const LOG_MODULE := "app"
const NAV_ICONS := {
	"NavChat": "nav_chat",
	"NavDynamics": "nav_at",
	"NavSettings": "nav_settings",
	"NavLogs": "nav_scroll",
}

var _chat: ChatSession
var _dynamics: DynamicsController
var _settings: SettingsStore
var _scope_key := ""
var _drafts: DraftStore
var _ui_style: UiStyleController
var _client_log: ClientLog
var _log: ModuleLogger
var _rail_style: StyleBoxFlat
var _ratio := SplitLayout.DEFAULT_SPLIT_RATIO
var _expression_fallback: ExpressionFallback
var _prefs: ClientPreferences
var _local_assets: LocalAssetStore

@onready var _background: TextureRect = %Background
@onready var _navigation: PanelContainer = %Navigation
@onready var _nav_chat: Button = %NavChat
@onready var _nav_dynamics: Button = %NavDynamics
@onready var _dynamics_unread: PanelContainer = %DynamicsUnread
@onready var _dynamics_unread_count: Label = %DynamicsUnreadCount
@onready var _nav_settings: Button = %NavSettings
@onready var _nav_theme: Button = %NavTheme
@onready var _nav_logs: Button = %NavLogs
@onready var _log_unread: PanelContainer = %LogUnread
@onready var _nav_avatar_button: Button = %NavAvatarButton
@onready var _nav_avatar: TextureRect = %NavAvatar
@onready var _active_mark: Panel = %NavChat.get_node("ActiveMark")
@onready var _split: HSplitContainer = %Split
@onready var _avatar: AvatarPanel = %AvatarPanel
@onready var _chat_view: ChatView = %ChatView


func _ready() -> void:
	_bind_navigation()
	_bind_view_events()
	UiMotion.bind_interactive_cursors(_navigation)
	var nav_buttons: Array[BaseButton] = [
		_nav_chat,
		_nav_dynamics,
		_nav_settings,
		_nav_theme,
		_nav_logs,
		_nav_avatar_button,
	]
	for nav_button: BaseButton in nav_buttons:
		UiMotion.bind_tactile_press(nav_button, func() -> UiStyleController: return _ui_style)
	_nav_theme.add_theme_constant_override("icon_max_width", Tokens.ICON_SIZE)
	_split.resized.connect(_on_split_resized)
	_split.dragged.connect(_on_split_dragged)
	_initialize()


func _unhandled_input(event: InputEvent) -> void:
	if not is_visible_in_tree():
		return
	if (
		event is InputEventKey
		and event.pressed
		and not event.echo
		and event.ctrl_pressed
		and event.keycode == KEY_COMMA
	):
		get_viewport().set_input_as_handled()
		settings_requested.emit()


func _exit_tree() -> void:
	_disconnect_preferences()
	_disconnect_style()
	_disconnect_dynamics()
	_disconnect_chat()
	if is_instance_valid(_expression_fallback):
		_expression_fallback.cancel()


func set_personalization(prefs: ClientPreferences, local_assets: LocalAssetStore = null) -> void:
	_disconnect_preferences()
	_prefs = prefs
	_local_assets = local_assets
	_connect_preferences()
	if is_node_ready():
		_apply_personalization()


func setup(
	chat: ChatSession,
	dynamics: DynamicsController,
	settings_store: SettingsStore,
	scope: Dictionary,
	ui_style: UiStyleController,
	log_sink: ClientLog,
	drafts: DraftStore = null
) -> void:
	_disconnect_style()
	_disconnect_dynamics()
	_disconnect_chat()
	_chat = chat
	_dynamics = dynamics
	_settings = settings_store
	_scope_key = AccountScope.cache_key(scope)
	_drafts = drafts
	_ui_style = ui_style
	_client_log = log_sink
	_log = log_sink.create_module_logger(LOG_MODULE) if log_sink != null else null
	if is_node_ready():
		_initialize()


func set_log_problem(is_active: bool) -> void:
	if is_instance_valid(_log_unread):
		_log_unread.visible = is_active


func mount_page(page: Control) -> void:
	%Content.add_child(page)


func select_tab(kind: String) -> void:
	var active := _nav_chat
	if kind == "settings":
		active = _nav_settings
	elif kind == "dynamics":
		active = _nav_dynamics
	for button: Button in [_nav_chat, _nav_settings, _nav_dynamics]:
		button.set_pressed_no_signal(button == active)
	if _active_mark.get_parent() != active:
		_active_mark.reparent(active, false)
	_split.visible = active == _nav_chat
	if _split.visible:
		_resize_split.call_deferred()


func get_avatar_panel() -> AvatarPanel:
	return _avatar


func reset_layout_visuals() -> void:
	_ratio = SplitLayout.DEFAULT_SPLIT_RATIO
	if is_instance_valid(_chat_view):
		_chat_view.set_composer_height(0.0)
	_resize_split.call_deferred()


func is_dirty() -> bool:
	return is_instance_valid(_chat_view) and _chat_view.is_dirty()


func flush_drafts() -> bool:
	return _chat_view.flush_drafts() if is_instance_valid(_chat_view) else true


func loss_warnings() -> Array[String]:
	return _chat_view.get_loss_warnings() if is_instance_valid(_chat_view) else []


func _initialize() -> void:
	if not is_inside_tree() or is_queued_for_deletion():
		return
	_connect_preferences()
	_restore_ratio()
	_apply_style()
	_bind_session()
	_restore_composer_height()
	_resize_split.call_deferred()


func _bind_navigation() -> void:
	_nav_chat.pressed.connect(_on_nav_chat_pressed)
	_nav_dynamics.pressed.connect(_on_nav_dynamics_pressed)
	_nav_settings.pressed.connect(_on_nav_settings_pressed)
	_nav_theme.pressed.connect(_on_theme_toggle_pressed)
	_nav_logs.pressed.connect(_on_nav_logs_pressed)
	_nav_avatar_button.pressed.connect(_on_nav_settings_pressed)


func _bind_view_events() -> void:
	_avatar.avatar_touched.connect(_on_avatar_touched)
	_avatar.dynamic_requested.connect(_on_dynamic_post_requested)
	_chat_view.avatar_edit_requested.connect(avatar_edit_requested.emit)
	_chat_view.image_requested.connect(_on_image_requested)
	_chat_view.attachment_requested.connect(_on_attachment_requested)
	_chat_view.attachment_cleared.connect(_on_attachment_cleared)
	_chat_view.composer_height_changed.connect(_on_composer_height_changed)
	_expression_fallback = ExpressionFallback.new()
	add_child(_expression_fallback)
	_expression_fallback.setup(func(command: String) -> void: _avatar.apply_expression(command))


func _bind_session() -> void:
	_expression_fallback.cancel()
	_avatar.set_logger(_client_log)
	_chat_view.bind_session(_chat, _drafts, _scope_key)
	_apply_personalization()
	if _chat != null:
		_chat.expression_requested.connect(_on_expression_requested)
		_chat.state_changed.connect(_on_chat_state_changed)
		_chat.mouth_changed.connect(_on_mouth_changed)
		_chat.user_avatar_changed.connect(_on_user_avatar_changed)
		_on_chat_state_changed(_chat.get_state())
		_on_user_avatar_changed(_chat.get_user_avatar())
	else:
		_on_user_avatar_changed(null)
	if _dynamics != null:
		_dynamics.unread_changed.connect(_on_unread_changed)
		_dynamics.latest_unread_changed.connect(_on_latest_unread_changed)
		_on_unread_changed(int(_dynamics.get_state().get("unread", 0)))
		_on_latest_unread_changed(_dynamics.get_latest_unread())
	else:
		_on_unread_changed(0)
		_on_latest_unread_changed({})


func _connect_preferences() -> void:
	if _prefs != null and not _prefs.values_changed.is_connected(_on_prefs_changed):
		_prefs.values_changed.connect(_on_prefs_changed)


func _disconnect_preferences() -> void:
	if _prefs != null and _prefs.values_changed.is_connected(_on_prefs_changed):
		_prefs.values_changed.disconnect(_on_prefs_changed)


func _disconnect_style() -> void:
	if _ui_style == null:
		return
	if _ui_style.has_signal("style_changed") and _ui_style.style_changed.is_connected(_on_style_changed):
		_ui_style.style_changed.disconnect(_on_style_changed)
	if _ui_style.appearance_transition_starting.is_connected(_on_theme_transition_starting):
		_ui_style.appearance_transition_starting.disconnect(_on_theme_transition_starting)


func _disconnect_dynamics() -> void:
	if not is_instance_valid(_dynamics):
		return
	if _dynamics.unread_changed.is_connected(_on_unread_changed):
		_dynamics.unread_changed.disconnect(_on_unread_changed)
	if _dynamics.latest_unread_changed.is_connected(_on_latest_unread_changed):
		_dynamics.latest_unread_changed.disconnect(_on_latest_unread_changed)


func _disconnect_chat() -> void:
	if not is_instance_valid(_chat):
		return
	if _chat.expression_requested.is_connected(_on_expression_requested):
		_chat.expression_requested.disconnect(_on_expression_requested)
	if _chat.state_changed.is_connected(_on_chat_state_changed):
		_chat.state_changed.disconnect(_on_chat_state_changed)
	if _chat.mouth_changed.is_connected(_on_mouth_changed):
		_chat.mouth_changed.disconnect(_on_mouth_changed)
	if _chat.user_avatar_changed.is_connected(_on_user_avatar_changed):
		_chat.user_avatar_changed.disconnect(_on_user_avatar_changed)


func _apply_personalization() -> void:
	if _prefs != null:
		_avatar.set_personalization(_prefs, _local_assets)
		_chat_view.set_personalization(_prefs, _local_assets)
	_apply_workspace_layout()


func _apply_workspace_layout() -> void:
	if not is_node_ready() or not is_inside_tree() or is_queued_for_deletion():
		return
	var layout := _get_workspace_layout()
	_avatar.visible = layout != ClientPreferences.WORKSPACE_FOCUS_CHAT
	if not _avatar.visible:
		_split.split_offset = 0
		return
	var should_avatar_be_right := layout == ClientPreferences.WORKSPACE_AVATAR_RIGHT
	_split.move_child(_avatar, 1 if should_avatar_be_right else 0)
	_split.move_child(_chat_view, 0 if should_avatar_be_right else 1)
	_resize_split.call_deferred()


func _get_workspace_layout() -> String:
	return (
		str(_prefs.get_value(ClientPreferences.KEY_WORKSPACE_LAYOUT))
		if _prefs != null
		else ClientPreferences.WORKSPACE_AVATAR_LEFT
	)


func _apply_style() -> void:
	_avatar.set_ui_style(_ui_style)
	_chat_view.set_ui_style(_ui_style)
	if _ui_style == null:
		return
	_ui_style.apply_view(self, NAV_ICONS)
	if _ui_style.has_signal("style_changed") and not _ui_style.style_changed.is_connected(_on_style_changed):
		_ui_style.style_changed.connect(_on_style_changed)
	if not _ui_style.appearance_transition_starting.is_connected(_on_theme_transition_starting):
		_ui_style.appearance_transition_starting.connect(_on_theme_transition_starting)
	_apply_workspace_style()


func _apply_workspace_style() -> void:
	if _ui_style == null or not is_node_ready() or not is_inside_tree() or is_queued_for_deletion():
		return
	if _rail_style == null:
		_rail_style = _navigation.get_theme_stylebox("panel").duplicate() as StyleBoxFlat
		_navigation.add_theme_stylebox_override("panel", _rail_style)
	_ui_style.apply_navigation_rail_style(_rail_style)
	var backdrop := _background.texture as GradientTexture2D
	if backdrop != null and backdrop.gradient != null:
		backdrop.gradient.colors = _ui_style.get_backdrop_gradient_colors()
	_sync_theme_toggle()


func _sync_theme_toggle() -> void:
	var is_dark_now := _ui_style.is_dark()
	_nav_theme.icon = load(
		Tokens.build_icon_path("nav_sun" if is_dark_now else "nav_moon", is_dark_now)
	) as Texture2D
	_nav_theme.text = "日间" if is_dark_now else "夜间"
	_nav_theme.tooltip_text = "切换到日间模式" if is_dark_now else "切换到夜间模式"


func _restore_ratio() -> void:
	var value: Variant = SplitLayout.DEFAULT_SPLIT_RATIO
	if _settings != null:
		value = _settings.get_value(SplitLayout.LAYOUT_SECTION, SplitLayout.RATIO_KEY, value)
	_ratio = SplitLayout.normalize_ratio(value)


func _resize_split() -> void:
	if not is_node_ready() or not is_inside_tree() or is_queued_for_deletion() or not _avatar.visible:
		return
	SplitLayout.apply_ratio(_split, _avatar, _chat_view, _ratio)


func _restore_composer_height() -> void:
	_chat_view.set_composer_height(0.0)
	if _settings == null:
		return
	var key := SplitLayout.get_composer_height_key(_scope_key)
	var height: Variant = _settings.get_value(SplitLayout.LAYOUT_SECTION, key, 0.0)
	if (height is float or height is int) and is_finite(float(height)):
		_chat_view.set_composer_height(float(height))


func _report_settings_save_failure(detail: String, error: Error) -> void:
	if _log == null:
		return
	# 日志写入失败不能递归写日志；保存失败的业务记录仍按模块日志契约交给日志器处理。
	var unused_log_error: Error = (
		_log
		. warn(
			LogEvents.EVENT_SETTINGS_SAVE_FAILED,
			{
				"code": LogEvents.CODE_SETTINGS_SAVE_FAILED,
				"phase": LogSchema.PHASE_FAILED,
				"detail": detail + ": " + error_string(error),
			}
		)
	)


func _on_prefs_changed(keys: Array[String]) -> void:
	if keys.has(ClientPreferences.KEY_WORKSPACE_LAYOUT):
		_apply_workspace_layout()


func _on_style_changed() -> void:
	_apply_workspace_style()


func _on_split_resized() -> void:
	_resize_split()


func _on_split_dragged(_offset: int) -> void:
	if _get_workspace_layout() == ClientPreferences.WORKSPACE_FOCUS_CHAT:
		return
	_ratio = SplitLayout.get_avatar_ratio(_split, _avatar)
	_resize_split.call_deferred()
	if _settings == null:
		return
	_settings.set_value(SplitLayout.LAYOUT_SECTION, SplitLayout.RATIO_KEY, _ratio)
	var error := _settings.save_settings()
	if error != OK:
		_report_settings_save_failure("窗口布局保存失败", error)


func _on_composer_height_changed(height: float) -> void:
	if not is_finite(height) or height <= 0.0 or _settings == null:
		return
	var key := SplitLayout.get_composer_height_key(_scope_key)
	_settings.set_value(SplitLayout.LAYOUT_SECTION, key, height)
	var error := _settings.save_settings()
	if error != OK:
		_report_settings_save_failure("输入框高度保存失败", error)


func _on_theme_toggle_pressed() -> void:
	if _ui_style == null or _prefs == null:
		return
	var next_mode := ClientPreferences.THEME_LIGHT if _ui_style.is_dark() else ClientPreferences.THEME_DARK
	_ui_style.set_transition_origin(get_viewport(), _nav_theme.get_global_rect().get_center())
	var error := _prefs.save_values({ClientPreferences.KEY_THEME_MODE: next_mode})
	if error != OK:
		_ui_style.clear_transition_origin()
		_report_settings_save_failure("主题模式保存失败", error)


func _on_theme_transition_starting(expand_new: bool, origin_vp: Viewport, origin_pos: Vector2) -> void:
	if not is_visible_in_tree():
		return
	var viewport := get_viewport()
	var origin := origin_pos if origin_vp == viewport else UiStyleController.NO_TRANSITION_ORIGIN
	_ui_style.begin_appearance_transition(viewport, expand_new, origin)


func _on_nav_chat_pressed() -> void:
	chat_requested.emit()


func _on_nav_dynamics_pressed() -> void:
	dynamics_requested.emit()


func _on_nav_settings_pressed() -> void:
	settings_requested.emit()


func _on_nav_logs_pressed() -> void:
	logs_requested.emit()


func _on_dynamic_post_requested(post: Dictionary) -> void:
	dynamic_post_requested.emit(post)


func _on_image_requested(provider: Callable) -> void:
	image_requested.emit(provider)


func _on_attachment_requested(provider: Callable, confirm: Callable) -> void:
	attachment_requested.emit(provider, confirm)


func _on_attachment_cleared() -> void:
	attachment_cleared.emit()


func _on_avatar_touched(areas: Array[String]) -> void:
	if _chat != null and (_prefs == null or bool(_prefs.get_value("avatar_report_touch"))):
		_chat.record_touch(areas)


func _on_unread_changed(count: int) -> void:
	_dynamics_unread.visible = count > 0
	_dynamics_unread_count.text = "%d+" % MAX_UNREAD_BADGE if count > MAX_UNREAD_BADGE else str(maxi(count, 0))
	_nav_dynamics.tooltip_text = "动态" if count <= 0 else "动态 · %s 条未读" % count


func _on_user_avatar_changed(texture: Texture2D) -> void:
	_nav_avatar.texture = texture if texture != null else TIANYI_AVATAR


func _on_latest_unread_changed(post: Dictionary) -> void:
	_avatar.set_unread_dynamic(post)


func _on_expression_requested(command: String) -> void:
	if _avatar.apply_expression(command):
		_expression_fallback.request_expression_reset()
		_on_chat_state_changed(_chat.get_state())


func _on_chat_state_changed(state: Dictionary) -> void:
	if _chat == null:
		return
	var is_speaking := bool(state.get("speaking", false))
	_expression_fallback.set_speaking(is_speaking)
	if is_speaking:
		return
	var audio := _chat.get_audio_state()
	if not bool(audio.get("is_playing", false)) and int(audio.get("queued", 0)) == 0:
		_expression_fallback.notify_voice_idle()


func _on_mouth_changed(value: float) -> void:
	_avatar.set_mouth_openness(value)
