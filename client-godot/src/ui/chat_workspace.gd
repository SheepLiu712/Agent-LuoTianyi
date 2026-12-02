extends Control
## 主聊天工作区页面：组合左侧导航栏、Live2D 角色区与聊天区，负责分栏布局与样式协调。

const AccountScope = preload("res://src/domain/account_scope.gd")
const ExpressionFallback = preload("res://src/avatar/expression_fallback.gd")
const ThemeTransition = preload("res://src/ui/theme_transition.gd")
const UiMotion = preload("res://src/ui/ui_motion.gd")
const ICON_NAV_MOON := preload("res://assets/ui/icons/nav_moon.svg")
const ICON_NAV_SUN := preload("res://assets/ui/icons/nav_sun.svg")
## 导航节点 → 图标名。按图标语义而非节点名映射：NavDynamics 用 @（动态/提及），NavLogs 用卷宗（日志归档）。
const NAV_ICONS := {"NavChat":"nav_chat", "NavDynamics":"nav_at", "NavSettings":"nav_settings", "NavLogs":"nav_scroll"}

signal chat_requested
signal dynamics_requested
signal settings_requested
signal logs_requested
signal dynamic_post_requested(post: Dictionary)
signal image_requested(provider: Callable)
signal attachment_requested(provider: Callable, confirm: Callable)
signal attachment_cleared

const TIANYI_AVATAR := preload("res://assets/ui/tianyi_icon.png")
@onready var _background: TextureRect = %Background
@onready var _navigation: PanelContainer = %Navigation
@onready var _nav_chat: Button = %NavChat
@onready var _nav_dynamics: Button = %NavDynamics
@onready var _dynamics_unread: Control = %DynamicsUnread
@onready var _dynamics_unread_count: Label = %DynamicsUnreadCount
@onready var _nav_settings: Button = %NavSettings
@onready var _nav_theme: Button = %NavTheme
@onready var _nav_logs: Button = %NavLogs
@onready var _log_unread: Control = %LogUnread
@onready var _nav_avatar_button: Button = %NavAvatarButton
@onready var _nav_avatar: TextureRect = %NavAvatar
@onready var _split: HSplitContainer = %Split
@onready var _avatar: Control = %AvatarPanel
@onready var _chat_view: Control = %ChatView

var _chat: Node
var _dynamics: Node
var _settings: Resource
var _scope: Dictionary = {}
var _scope_key := ""
var _drafts: RefCounted
var _ui_style: RefCounted
var _log: RefCounted
var _rail_style: StyleBoxFlat
var _ratio := 1.0 / 3.0
var _initialized := false
var _expression_fallback: Node
var _prefs: RefCounted
var _local_assets: RefCounted


func set_personalization(prefs: RefCounted, local_assets: RefCounted = null) -> void:
	if _prefs != null and _prefs.changed.is_connected(_on_prefs_changed):
		_prefs.changed.disconnect(_on_prefs_changed)
	_prefs = prefs
	_local_assets = local_assets
	if _prefs != null:
		_prefs.changed.connect(_on_prefs_changed)
	if is_node_ready():
		_apply_personalization()


func _on_prefs_changed(keys: Array) -> void:
	if keys.has("workspace_layout"):
		_apply_workspace_layout()


func _apply_personalization() -> void:
	if is_instance_valid(_avatar) and _avatar.has_method("set_personalization"):
		_avatar.set_personalization(_prefs, _local_assets)
	if is_instance_valid(_chat_view) and _chat_view.has_method("set_personalization"):
		_chat_view.set_personalization(_prefs, _local_assets)
	_apply_workspace_layout()


func _apply_workspace_layout() -> void:
	if not is_node_ready() or not is_instance_valid(_split):
		return
	var layout := str(_prefs.get_value("workspace_layout")) if _prefs != null else "avatar_left"
	if layout == "focus_chat":
		_avatar.visible = false
		_split.split_offset = 0
		return
	_avatar.visible = true
	if layout == "avatar_right":
		_split.move_child(_chat_view, 0)
		_split.move_child(_avatar, 1)
	else:
		_split.move_child(_avatar, 0)
		_split.move_child(_chat_view, 1)
	_resize_split.call_deferred()


func reset_layout_visuals() -> void:
	_ratio = 1.0 / 3.0
	if is_instance_valid(_chat_view):
		_chat_view.set_composer_height(0.0)
	_resize_split.call_deferred()


func setup(chat: Node, dynamics: Node, settings_store: Resource, scope: Dictionary, ui_style: RefCounted, log_sink: RefCounted, drafts: RefCounted = null) -> void:
	_chat = chat
	_dynamics = dynamics
	_settings = settings_store
	_scope = scope.duplicate(true)
	_drafts = drafts
	_ui_style = ui_style
	_log = log_sink
	if is_node_ready():
		_initialize()


func set_log_problem(active: bool) -> void:
	if is_instance_valid(_log_unread):
		_log_unread.visible = active


func get_chat_view() -> Control:
	return _chat_view


func get_avatar_panel() -> Control:
	return _avatar


func get_split_ratio() -> float:
	return _ratio


func is_dirty() -> bool:
	return is_instance_valid(_chat_view) and _chat_view.is_dirty()


func flush_drafts() -> bool:
	if not is_instance_valid(_chat_view):
		return true
	return bool(_chat_view.flush_drafts())


func loss_warnings() -> Array[String]:
	if not is_instance_valid(_chat_view):
		return []
	var warnings: Array[String] = []
	for item in _chat_view.loss_warnings():
		warnings.append(str(item))
	return warnings


func focus_chat_nav() -> void:
	_nav_chat.button_pressed = true


func _ready() -> void:
	_bind_navigation()
	UiMotion.bind_interactive_cursors(_navigation)
	for nav_btn in [_nav_chat, _nav_dynamics, _nav_settings, _nav_theme, _nav_logs, _nav_avatar_button]:
		UiMotion.bind_tactile_press(nav_btn, func(): return _ui_style)
	if is_instance_valid(_nav_theme):
		_nav_theme.add_theme_constant_override("icon_max_width", 20)
	if _chat == null:
		return
	_initialize()


func _unhandled_input(event: InputEvent) -> void:
	if not is_visible_in_tree():
		return
	if event is InputEventKey and event.pressed and not event.echo and event.ctrl_pressed and event.keycode == KEY_COMMA:
		get_viewport().set_input_as_handled()
		settings_requested.emit()


func _exit_tree() -> void:
	if _prefs != null and _prefs.changed.is_connected(_on_prefs_changed):
		_prefs.changed.disconnect(_on_prefs_changed)
	_disconnect_style()
	_disconnect_dynamics()
	_disconnect_chat()
	if is_instance_valid(_expression_fallback):
		_expression_fallback.cancel()


func _disconnect_style() -> void:
	if _ui_style == null:
		return
	if _ui_style.style_changed.is_connected(_apply_workspace_style):
		_ui_style.style_changed.disconnect(_apply_workspace_style)
	if _ui_style.has_signal("before_theme_transition") and _ui_style.before_theme_transition.is_connected(_on_before_theme_transition):
		_ui_style.before_theme_transition.disconnect(_on_before_theme_transition)


func _disconnect_dynamics() -> void:
	if _dynamics == null:
		return
	if _dynamics.unread_changed.is_connected(_on_unread_changed):
		_dynamics.unread_changed.disconnect(_on_unread_changed)
	if _dynamics.latest_unread_changed.is_connected(_on_latest_unread_changed):
		_dynamics.latest_unread_changed.disconnect(_on_latest_unread_changed)


func _disconnect_chat() -> void:
	if _chat == null:
		return
	if _chat.expression_requested.is_connected(_on_expression_requested):
		_chat.expression_requested.disconnect(_on_expression_requested)
	if _chat.state_changed.is_connected(_on_chat_state_changed):
		_chat.state_changed.disconnect(_on_chat_state_changed)
	if _chat.mouth_changed.is_connected(_on_mouth_changed):
		_chat.mouth_changed.disconnect(_on_mouth_changed)


func _initialize() -> void:
	if _initialized:
		return
	_initialized = true
	_restore_ratio()
	_apply_style()
	_scope_key = AccountScope.compute_key(str(_scope.get("server", "")), str(_scope.get("username", "")))
	_bind_session()
	_split.resized.connect(_resize_split)
	_split.dragged.connect(_on_split_dragged)
	_resize_split.call_deferred()


func _bind_navigation() -> void:
	_nav_chat.pressed.connect(func():
		_nav_chat.button_pressed = true
		chat_requested.emit())
	_nav_dynamics.pressed.connect(func(): dynamics_requested.emit())
	_nav_settings.pressed.connect(func(): settings_requested.emit())
	if is_instance_valid(_nav_theme):
		_nav_theme.pressed.connect(_on_theme_toggle_pressed)
	_nav_logs.pressed.connect(func(): logs_requested.emit())
	if is_instance_valid(_nav_avatar_button):
		_nav_avatar_button.pressed.connect(func(): settings_requested.emit())


func _bind_session() -> void:
	_avatar.set_logger(_log)
	_avatar.touched.connect(_on_avatar_touched)
	_avatar.dynamic_requested.connect(func(post): dynamic_post_requested.emit(post))
	_chat_view.setup(_chat, _drafts, _scope_key)
	_apply_personalization()
	_chat_view.image_requested.connect(func(provider): image_requested.emit(provider))
	_chat_view.attachment_requested.connect(func(provider, confirm): attachment_requested.emit(provider, confirm))
	_chat_view.attachment_cleared.connect(func(): attachment_cleared.emit())
	_bind_composer_height(_chat_view)
	_expression_fallback = ExpressionFallback.new()
	add_child(_expression_fallback)
	_expression_fallback.setup(_apply_default_expression)
	_chat.expression_requested.connect(_on_expression_requested)
	_chat.state_changed.connect(_on_chat_state_changed)
	_on_chat_state_changed(_chat.get_state())
	_chat.mouth_changed.connect(_on_mouth_changed)
	if _chat.has_signal("user_avatar_changed"):
		_chat.user_avatar_changed.connect(_on_user_avatar_changed)
	if _chat.has_method("get_user_avatar"):
		_on_user_avatar_changed(_chat.get_user_avatar())
	if _dynamics != null:
		_dynamics.unread_changed.connect(_on_unread_changed)
		_dynamics.latest_unread_changed.connect(_on_latest_unread_changed)
		_on_unread_changed(int(_dynamics.get_state().get("unread", 0)))
		_on_latest_unread_changed(_dynamics.get_latest_unread())


func _apply_style() -> void:
	if _ui_style == null:
		return
	_ui_style.apply_view(self, NAV_ICONS)
	if not _ui_style.style_changed.is_connected(_apply_workspace_style):
		_ui_style.style_changed.connect(_apply_workspace_style)
	if _ui_style.has_signal("before_theme_transition") and not _ui_style.before_theme_transition.is_connected(_on_before_theme_transition):
		_ui_style.before_theme_transition.connect(_on_before_theme_transition)
	_apply_workspace_style()
	_avatar.set_ui_style(_ui_style)
	_chat_view.set_ui_style(_ui_style)


func _on_before_theme_transition(expand_new: bool, origin_vp: Viewport, origin_pos: Vector2) -> void:
	if not is_visible_in_tree():
		return
	var vp := get_viewport()
	var origin := origin_pos if origin_vp == vp else Vector2(-1.0, -1.0)
	ThemeTransition.begin_on_viewport(vp, expand_new, origin, _ui_style)


func _on_theme_toggle_pressed() -> void:
	if _ui_style == null or _prefs == null:
		return
	var is_dark_now: bool = _ui_style.has_method("is_dark") and bool(_ui_style.is_dark())
	var next_mode := "light" if is_dark_now else "dark"
	var origin := _nav_theme.get_global_rect().get_center() if is_instance_valid(_nav_theme) else Vector2(-1.0, -1.0)
	if _ui_style.has_method("set_transition_origin"):
		_ui_style.set_transition_origin(get_viewport(), origin)
	_prefs.save_values({"theme_mode": next_mode})


func _apply_workspace_style() -> void:
	if _ui_style == null or not is_node_ready():
		return
	if _rail_style == null:
		_rail_style = _navigation.get_theme_stylebox("panel").duplicate() as StyleBoxFlat
		_navigation.add_theme_stylebox_override("panel", _rail_style)
	_ui_style.apply_navigation_rail_style(_rail_style)
	var backdrop := _background.texture as GradientTexture2D
	if backdrop != null and backdrop.gradient != null:
		backdrop.gradient.colors = _ui_style.backdrop_gradient_colors()
	var dark: bool = _ui_style.has_method("is_dark") and bool(_ui_style.is_dark())
	if is_instance_valid(_nav_theme):
		_nav_theme.icon = ICON_NAV_SUN if dark else ICON_NAV_MOON
		_nav_theme.text = "日间" if dark else "夜间"
		_nav_theme.tooltip_text = "切换到浅色模式" if dark else "切换到深色模式"


func _restore_ratio() -> void:
	if _settings == null:
		return
	var ratio: Variant = _settings.get_value("layout", "ratio", 1.0 / 3.0)
	if _is_number(ratio):
		_ratio = clampf(float(ratio), 0.3, 0.6)


func _on_avatar_touched(areas: Array[String]) -> void:
	if _prefs != null and not bool(_prefs.get_value("avatar_report_touch")):
		return
	_chat.record_touch(areas)


func _on_split_dragged(_offset: int) -> void:
	var layout := str(_prefs.get_value("workspace_layout")) if _prefs != null else "avatar_left"
	if layout == "focus_chat":
		return
	_ratio = _avatar.size.x / maxf(_split.size.x, 1.0)
	if _settings == null:
		return
	_settings.set_value("layout", "ratio", _ratio)
	if _settings.save_settings() != OK:
		_log.record_as("business", "settings_save_failed", {"module":"app", "code":"SETTINGS_SAVE_FAILED", "detail":"窗口布局保存失败", "phase":"failed", "level":"WARN"})


func _resize_split() -> void:
	if not is_node_ready() or not is_instance_valid(_avatar) or not is_instance_valid(_chat_view) or not _avatar.visible:
		return
	var available := _split.size.x
	if available <= 1.0:
		return
	var separation := float(_split.get_theme_constant("separation"))
	var left_ctrl: Control = _split.get_child(0) as Control
	var right_ctrl: Control = _split.get_child(1) as Control
	var left_min := left_ctrl.get_combined_minimum_size().x
	var right_min := right_ctrl.get_combined_minimum_size().x
	var max_left := maxf(left_min, available - right_min - separation)
	var target_ratio := (1.0 - _ratio) if left_ctrl == _chat_view else _ratio
	_split.split_offset = roundi(clampf(available * target_ratio, left_min, max_left))


func _bind_composer_height(view: Control) -> void:
	var key := _composer_height_key(_scope)
	_restore_composer_height(view, key)
	view.composer_height_changed.connect(func(height): _persist_composer_height(height, key))


func _composer_height_key(scope: Dictionary) -> String:
	var scope_key := AccountScope.compute_key(str(scope.get("server", "")), str(scope.get("username", "")))
	return "composer_height" if scope_key.is_empty() else "composer_height." + scope_key


func _restore_composer_height(view: Control, key: String) -> void:
	if _settings == null:
		return
	var stored: Variant = _settings.get_value("layout", key, 0.0)
	if _is_number(stored):
		view.set_composer_height(float(stored))


func _persist_composer_height(height: float, key: String) -> void:
	if height <= 0.0 or _settings == null:
		return
	_settings.set_value("layout", key, height)
	if _settings.save_settings() != OK:
		_log.record_as("business", "settings_save_failed", {"module":"app", "code":"SETTINGS_SAVE_FAILED", "detail":"输入框高度保存失败", "phase":"failed", "level":"WARN"})


func _is_number(value: Variant) -> bool:
	return (value is float or value is int) and is_finite(float(value))


func _on_unread_changed(count: int) -> void:
	if is_instance_valid(_dynamics_unread):
		_dynamics_unread.visible = count > 0
	if is_instance_valid(_dynamics_unread_count):
		_dynamics_unread_count.text = "99+" if count > 99 else str(maxi(count, 0))
	if is_instance_valid(_nav_dynamics):
		_nav_dynamics.tooltip_text = "动态" if count <= 0 else "动态 · %s 条未读" % count


func _on_user_avatar_changed(texture: Texture2D) -> void:
	if is_instance_valid(_nav_avatar):
		_nav_avatar.texture = texture if texture != null else TIANYI_AVATAR


func _on_latest_unread_changed(post: Dictionary) -> void:
	if is_instance_valid(_avatar):
		_avatar.set_unread_dynamic(post)


func _on_expression_requested(command: String) -> void:
	if is_instance_valid(_avatar):
		if _avatar.avatar.apply_expression(command) and _expression_fallback != null:
			_expression_fallback.expression_requested()
			_on_chat_state_changed(_chat.get_state())


func _on_chat_state_changed(state: Dictionary) -> void:
	if _expression_fallback == null:
		return
	if bool(state.get("speaking", false)):
		_expression_fallback.set_speaking(true)
		return
	var audio: Dictionary = _chat.get_audio_state()
	_expression_fallback.set_speaking(false)
	if not bool(audio.get("playing", false)) and int(audio.get("queued", 0)) == 0:
		_expression_fallback.voice_idle()


func _apply_default_expression(command: String) -> void:
	if is_instance_valid(_avatar):
		_avatar.avatar.apply_expression(command)


func _on_mouth_changed(value: float) -> void:
	if is_instance_valid(_avatar):
		_avatar.avatar.set_mouth_openness(value)
