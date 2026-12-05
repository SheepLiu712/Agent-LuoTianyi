extends "res://src/ui/draft_guard_window.gd"

const WindowSystem = preload("res://src/platform/window_system.gd")
const SettingsStore = preload("res://src/storage/settings_store.gd")
const DynamicsController = preload("res://src/session/dynamics_controller.gd")
const AvatarSync = preload("res://src/session/avatar_sync.gd")
const DraftStore = preload("res://src/storage/draft_store.gd")
const DynamicDetail = preload("res://src/ui/dynamic_detail.gd")
const DynamicPostRow = preload("res://src/ui/dynamic_post_row.gd")
const PublishOverlay = preload("res://src/ui/publish_overlay.gd")
const ClientLog = preload("res://src/logging/client_log.gd")
const ModuleLogger = preload("res://src/logging/module_logger.gd")
const UiStyleController = preload("res://src/application/ui_style_controller.gd")
const DYNAMIC_DETAIL_SCENE = preload("res://scenes/ui/dynamics/dynamic_detail.tscn")
const POST_ROW_SCENE = preload("res://scenes/ui/dynamics/dynamic_post_row.tscn")
const PUBLISH_OVERLAY_SCENE = preload("res://scenes/ui/dynamics/publish_overlay.tscn")
const ErrorDialog = preload("res://src/ui/error_dialog.gd")
const ThemeTransition = preload("res://src/ui/theme_transition.gd")
const ToastOverlay = preload("res://src/ui/toast_overlay.gd")
const UiMotion = preload("res://src/ui/ui_motion.gd")
const DesignTokens = preload("res://src/ui/design_tokens.gd")

const DEFAULT_SPLIT_RATIO := 0.35
const MIN_SPLIT_RATIO := 0.25
const MAX_SPLIT_RATIO := 0.7
const SPLIT_MIN_WIDTH := 300.0
const SPLIT_RIGHT_MIN_WIDTH := 360.0
const LAYOUT_SAVE_DEBOUNCE_SECONDS := 0.3
const UNREAD_CAP := 99
const UNREAD_CAP_LABEL := "99+"
const LOAD_MORE_THRESHOLD_PX := 24.0
const READ_ACTIVITY_KEY_FORMAT := "%s|%s|%s"
const SETTINGS_SECTION := "window"
const SETTINGS_SIZE_KEY := "size"
const SETTINGS_RATIO_KEY := "ratio"
const LOG_EVENT_WINDOW_STATE_CHANGED := "window_state_changed"
const LOG_CODE_INVALID_CONFIG := "INVALID_CONFIG"
const LOG_CODE_SAVE_FAILED := "SAVE_FAILED"

@export var window_system: WindowSystem = WindowSystem.new()
@export var settings: SettingsStore = SettingsStore.new()

var _controller: DynamicsController
var _drafts: DraftStore
var _scope := ""
var _ratio := DEFAULT_SPLIT_RATIO
var _selected := ""
var _read_request_key := ""
var _details: Dictionary[String, DynamicDetail] = {}
var _detail_scroll_positions: Dictionary[String, int] = {}
var _rows: Dictionary[String, DynamicPostRow] = {}
var _publisher: PublishOverlay
var _comments_refreshing: Dictionary[String, bool] = {}
var _posts_snapshot: Array[Dictionary] = []
var _is_refreshing := false
var _is_notice_dismissed := false
var _had_unread_hint := false
var _last_failure_code := ""
var _last_unread_code := ""
var _is_initialized := false
var _refresh_generation := 0
var _layout_save_timer: Timer
var _ui_style: UiStyleController
var _avatar_source: AvatarSync
var _custom_avatar: Texture2D
var _agent_avatar: Texture2D
var _username := ""
var _log: ModuleLogger

@onready var _unread_chip: PanelContainer = %UnreadChip
@onready var _unread: Label = %Unread
@onready var _notice_wrap: MarginContainer = %NoticeWrap
@onready var _notice: Label = %Notice
@onready var _split: HSplitContainer = %Split
@onready var _list_scroll: ScrollContainer = %ListScroll
@onready var _list: VBoxContainer = %List
@onready var _right: PanelContainer = %Right
@onready var _empty: Label = %Empty
@onready var _publish: Button = %Publish
@onready var _refresh_button: Button = %Refresh
@onready var _read_all: Button = %ReadAll


func _ready() -> void:
	super._ready()
	UiMotion.bind_interactive_cursors(self)
	UiMotion.bind_tactile_press(_publish, _get_ui_style)
	if _controller == null:
		return
	_initialize()
	if _ui_style != null:
		_apply_ui_style()


func _exit_tree() -> void:
	_refresh_generation += 1
	if _layout_save_timer != null:
		_layout_save_timer.stop()
	_save_layout()
	if _ui_style != null:
		if _ui_style.style_changed.is_connected(_apply_ui_style):
			_ui_style.style_changed.disconnect(_apply_ui_style)
		if _ui_style.appearance_transition_starting.is_connected(_on_theme_transition_starting):
			_ui_style.appearance_transition_starting.disconnect(_on_theme_transition_starting)


func _unhandled_input(event: InputEvent) -> void:
	if not visible or not (event is InputEventKey and event.pressed and not event.echo):
		return
	if event.is_action_pressed("ui_cancel") and not _publisher_is_visible():
		get_viewport().set_input_as_handled()
		close_requested.emit()
	elif event.keycode == KEY_F5 or (event.ctrl_pressed and event.keycode == KEY_R):
		get_viewport().set_input_as_handled()
		_refresh_async()


func set_logger(logger: ClientLog) -> void:
	_log = logger.create_module_logger("dynamics")


func set_avatar_source(source: AvatarSync) -> void:
	if _avatar_source != null and _avatar_source.avatar_changed.is_connected(_sync_avatar):
		_avatar_source.avatar_changed.disconnect(_sync_avatar)
	_avatar_source = source
	if source == null:
		return
	source.avatar_changed.connect(_sync_avatar)
	_sync_avatar("user", source.get_texture("user"))
	_sync_avatar("agent", source.get_texture("agent"))


func set_ui_style(style: UiStyleController) -> void:
	if _ui_style != null:
		if _ui_style.style_changed.is_connected(_apply_ui_style):
			_ui_style.style_changed.disconnect(_apply_ui_style)
		if _ui_style.has_signal("appearance_transition_starting"):
			if _ui_style.appearance_transition_starting.is_connected(_on_theme_transition_starting):
				_ui_style.appearance_transition_starting.disconnect(_on_theme_transition_starting)
	_ui_style = style
	if _ui_style != null:
		if not _ui_style.style_changed.is_connected(_apply_ui_style):
			_ui_style.style_changed.connect(_apply_ui_style)
		if not _ui_style.appearance_transition_starting.is_connected(_on_theme_transition_starting):
			_ui_style.appearance_transition_starting.connect(_on_theme_transition_starting)
	if is_node_ready():
		_apply_ui_style()


func setup(
	controller: DynamicsController,
	settings_store: SettingsStore = null,
	drafts: DraftStore = null,
	scope: String = ""
) -> void:
	_controller = controller
	if settings_store != null:
		settings = settings_store
	_drafts = drafts
	_scope = scope
	if is_node_ready():
		_initialize()


func get_selected_id() -> String:
	return _selected


func select_post(id: String) -> bool:
	if _controller == null:
		return false
	return _select_post_from_posts(id, _controller.get_posts())


func reset_layout_visuals() -> void:
	_ratio = DEFAULT_SPLIT_RATIO
	call_deferred("_resize_split")


func open_post_async(post: Dictionary) -> bool:
	var opened := false
	if _controller != null and not post.is_empty():
		var id := str(post.get("id", ""))
		if not id.is_empty():
			opened = select_post(id)
			if not opened:
				await _controller.refresh_async()
				if is_instance_valid(self) and is_inside_tree():
					opened = select_post(id)
					if not opened:
						var state: Dictionary = _controller.get_state()
						var code := str(state.get("code", ""))
						if code not in ["", DynamicsController.CODE_OK]:
							await _controller.accept_post_async(post)
							if is_instance_valid(self) and is_inside_tree():
								opened = select_post(id)
	return opened


func is_dirty() -> bool:
	if _publisher_is_valid() and _publisher.is_dirty():
		return true
	for detail: DynamicDetail in _details.values():
		if detail.is_dirty():
			return true
	return false


func flush_drafts() -> bool:
	var is_saved := true
	if _publisher_is_valid():
		is_saved = bool(_publisher.flush_drafts()) and is_saved
	for detail: DynamicDetail in _details.values():
		if is_instance_valid(detail):
			is_saved = bool(detail.flush_drafts()) and is_saved
	return is_saved


func loss_warnings() -> Array[String]:
	if _drafts == null or _scope.is_empty():
		return super.loss_warnings()
	var warnings: Array[String] = []
	if _publisher_is_valid():
		warnings.append_array(_publisher.loss_warnings())
	for detail: DynamicDetail in _details.values():
		if is_instance_valid(detail):
			warnings.append_array(detail.loss_warnings())
	return warnings


func clear_drafts() -> void:
	if _publisher_is_valid():
		_publisher.clear_drafts()
	for detail: DynamicDetail in _details.values():
		if is_instance_valid(detail):
			detail.clear_drafts()


func _initialize() -> void:
	if _is_initialized:
		return
	_is_initialized = true
	var config: SettingsStore = settings
	var load_error: Error = config.load_settings()
	if load_error == OK:
		var saved: Variant = config.get_value(SETTINGS_SECTION, SETTINGS_SIZE_KEY, size)
		if saved is Vector2i:
			var saved_size: Vector2i = saved
			size = saved_size.max(min_size)
		var saved_ratio: Variant = config.get_value(
			SETTINGS_SECTION, SETTINGS_RATIO_KEY, DEFAULT_SPLIT_RATIO
		)
		if saved_ratio is float or saved_ratio is int:
			var ratio_value := float(saved_ratio)
			if is_finite(ratio_value):
				_ratio = clampf(ratio_value, MIN_SPLIT_RATIO, MAX_SPLIT_RATIO)
	elif load_error != ERR_FILE_NOT_FOUND and _log != null:
		var fields := {
			"action": "dynamics",
			"code": LOG_CODE_INVALID_CONFIG,
			"phase": "failed",
			"detail": "dynamics window layout load failed: %s" % error_string(load_error),
		}
		_log.warn(LOG_EVENT_WINDOW_STATE_CHANGED, fields)
	_layout_save_timer = Timer.new()
	_layout_save_timer.one_shot = true
	_layout_save_timer.wait_time = LAYOUT_SAVE_DEBOUNCE_SECONDS
	_layout_save_timer.timeout.connect(_on_layout_save_timeout)
	add_child(_layout_save_timer)
	_publish.pressed.connect(_on_publish_pressed)
	_refresh_button.pressed.connect(_on_refresh_pressed)
	%NoticeRefresh.pressed.connect(_on_notice_refresh_pressed)
	%NoticeClose.pressed.connect(_on_notice_close_pressed)
	%ListEmptyAction.pressed.connect(_on_empty_action)
	_read_all.pressed.connect(_on_read_all_pressed)
	_list_scroll.get_v_scroll_bar().value_changed.connect(_on_list_scroll_value_changed)
	_list_scroll.gui_input.connect(_list_input)
	_split.resized.connect(_on_split_resized)
	_split.dragged.connect(_on_split_dragged)
	size_changed.connect(_on_window_size_changed)
	_controller.dynamics_changed.connect(_on_controller_changed)
	_controller.unread_changed.connect(_on_unread_changed)
	_update()
	_resize_split.call_deferred()
	var state: Dictionary = _controller.get_state()
	if str(state.get("code", "")).is_empty():
		_refresh_async()


func _sync_avatar(side: String, texture: Texture2D) -> void:
	if side == "agent":
		_agent_avatar = texture
	else:
		_custom_avatar = texture
	_username = _avatar_source.get_username() if _avatar_source != null else ""
	for id: String in _rows.keys():
		var row: DynamicPostRow = _rows[id]
		row.set_avatar(_row_avatar(_find_post(id)))
	for id: String in _details.keys():
		var detail: DynamicDetail = _details[id]
		detail.set_avatar_context(_custom_avatar, _username, _agent_avatar)


func _row_avatar(post: Dictionary) -> Texture2D:
	return DynamicDetail.get_avatar_texture(post, _custom_avatar, _username, _agent_avatar)


func _find_post(id: String) -> Dictionary:
	var posts := _posts_snapshot
	if posts.is_empty() and _controller != null:
		posts = _controller.get_posts()
	for post: Dictionary in posts:
		if str(post.get("id", "")) == id:
			return post
	return {}


func _apply_ui_style() -> void:
	if _ui_style == null or not is_node_ready():
		return
	_ui_style.apply_view(
		self,
		{
			"Publish": "action_edit",
			"Refresh": "action_refresh",
			"ReadAll": "action_check_all",
			"NoticeClose": "action_close",
		}
	)
	_apply_window_theme(_ui_style.is_dark())
	_select_style()


func _apply_window_theme(dark: bool) -> void:
	var theme := _window_theme(dark)
	_apply_window_header(dark, theme)
	_apply_window_panels(dark, theme)
	var palette: Dictionary = theme["palette"]
	for row: DynamicPostRow in _rows.values():
		row.apply_theme(dark, palette)
	for detail: DynamicDetail in _details.values():
		detail.apply_theme(dark, palette)
	if _publisher_is_valid() and _publisher.has_method("apply_theme"):
		_publisher.call("apply_theme", dark)


func _window_theme(dark: bool) -> Dictionary:
	var shell := get_node("Panel").get_theme_stylebox("panel").duplicate() as StyleBoxFlat
	if shell != null:
		shell.bg_color = DesignTokens.NIGHT_CANVAS if dark else Color("f2f8fc")
		get_node("Panel").add_theme_stylebox_override("panel", shell)
	var ink := DesignTokens.SETTINGS_INK_DARK if dark else DesignTokens.SETTINGS_INK
	var muted := DesignTokens.SETTINGS_MUTED_DARK if dark else DesignTokens.SETTINGS_MUTED
	var palette := _accent_palette()
	var accent: Color = palette.get("accent", DesignTokens.ACCENT) if dark else palette.get("deep", DesignTokens.ACCENT_DEEP)
	var soft: Color = palette.get("soft", DesignTokens.ACCENT_SOFT)
	var yellow := _ui_style != null and _ui_style.is_yellow_accent()
	var panel_bg := DesignTokens.NIGHT_SURFACE if dark else DesignTokens.SURFACE_WHITE
	var sub_bg := DesignTokens.NIGHT_CHAT if dark else Color("f7fbfe")
	var border: Color = Color(0, 0, 0, 0) if dark else (palette.get("deep", DesignTokens.ACCENT_DEEP) if yellow else DesignTokens.BORDER_FLAT)
	var hover := Color(accent.r, accent.g, accent.b, 0.12 if dark else 0.09)
	return {
		"ink": ink, "muted": muted, "palette": palette, "accent": accent,
		"soft": soft, "yellow": yellow, "panel_bg": panel_bg,
		"sub_bg": sub_bg, "border": border, "hover": hover,
	}


func _apply_window_header(dark: bool, theme: Dictionary) -> void:
	var ink: Color = theme["ink"]
	var accent: Color = theme["accent"]
	var palette: Dictionary = theme["palette"]
	get_node("Panel/Column/ToolbarMargin/Toolbar/Title").add_theme_color_override("font_color", ink)
	%Unread.add_theme_color_override("font_color", Color("ff9a9a") if dark else Color("c73d3d"))
	_set_button_ink(%ReadAll, ink, accent)
	_set_button_ink(%Refresh, ink, accent)
	var primary_ink := UiStyleController.get_contrast_ink(palette.get("accent", DesignTokens.ACCENT))
	_set_button_ink(%Publish, primary_ink, primary_ink)
	_set_button_ink(%ListEmptyAction, primary_ink, primary_ink)
	if _ui_style != null:
		_ui_style.apply_primary_button(%Publish, palette)
		_ui_style.apply_primary_button(%ListEmptyAction, palette)
	_apply_ghost_button(%ReadAll, theme["hover"])
	_apply_ghost_button(%NoticeClose, theme["hover"])
	%Notice.add_theme_color_override("font_color", accent)
	%NoticeRefresh.add_theme_color_override("font_color", accent)
	%NoticeRefresh.add_theme_color_override("font_hover_color", accent)
	get_node("Panel/Column/NoticeWrap/NoticeBanner/NoticeRow/NoticeIcon").modulate = accent
	get_node("Panel/Column/NoticeWrap/NoticeBanner/NoticeRow/NoticeIcon").texture = (
		load(DesignTokens.build_icon_path("ui_info_circle", dark)) as Texture2D
	)
	%NoticeClose.add_theme_color_override("icon_normal_color", accent)
	%NoticeClose.add_theme_color_override("icon_hover_color", accent)
	%NoticeClose.add_theme_color_override("icon_pressed_color", accent)


func _apply_window_panels(dark: bool, theme: Dictionary) -> void:
	var ink: Color = theme["ink"]
	var muted: Color = theme["muted"]
	var accent: Color = theme["accent"]
	var palette: Dictionary = theme["palette"]
	var soft: Color = theme["soft"]
	var yellow: bool = theme["yellow"]
	var panel_bg: Color = theme["panel_bg"]
	var sub_bg: Color = theme["sub_bg"]
	var border: Color = theme["border"]
	%ListEmptyTitle.add_theme_color_override("font_color", ink)
	%ListEmptySubtitle.add_theme_color_override("font_color", muted)
	%Empty.add_theme_color_override("font_color", muted)
	var empty_icon := get_node(
		"Panel/Column/CardWrap/MainCard/Split/Left/LeftStack/ListEmptyState/EmptyCol/CircleWrap/EmptyCircle/IconCenter/EmptyIcon"
	) as TextureRect
	empty_icon.modulate = accent
	empty_icon.texture = load(DesignTokens.build_icon_path("ui_edit", dark)) as Texture2D
	_apply_panel_box(%MainCard, panel_bg, border)
	_apply_panel_box(%Right, panel_bg, border)
	_apply_panel_box(
		get_node("Panel/Column/CardWrap/MainCard/Split/Left"),
		sub_bg.lerp(accent, 0.04),
		border
	)
	_apply_panel_box(%UnreadChip, Color("3b2326") if dark else Color("ffe9e9"), Color("6e3535") if dark else Color("f1d2d2"))
	var circle := get_node("Panel/Column/CardWrap/MainCard/Split/Left/LeftStack/ListEmptyState/EmptyCol/CircleWrap/EmptyCircle") as PanelContainer
	_apply_panel_box(
		circle,
		Color(accent.r, accent.g, accent.b, 0.10) if dark else soft,
		Color(0, 0, 0, 0) if dark else (palette.get("deep", DesignTokens.ACCENT_DEEP) if yellow else Color(accent.r, accent.g, accent.b, 0.28))
	)
	_apply_panel_box(
		%NoticeBanner,
		Color(accent.r, accent.g, accent.b, 0.10) if dark else soft,
		Color(0, 0, 0, 0) if dark else (palette.get("deep", DesignTokens.ACCENT_DEEP) if yellow else Color(accent.r, accent.g, accent.b, 0.28))
	)


func _set_button_ink(button: Button, normal: Color, icon: Color) -> void:
	button.add_theme_color_override("font_color", normal)
	button.add_theme_color_override("font_hover_color", normal)
	button.add_theme_color_override("font_pressed_color", normal)
	button.add_theme_color_override("font_focus_color", normal)
	button.add_theme_color_override("icon_normal_color", icon)
	button.add_theme_color_override("icon_hover_color", icon)
	button.add_theme_color_override("icon_pressed_color", icon)


func _apply_ghost_button(button: Button, hover: Color) -> void:
	var normal := StyleBoxFlat.new()
	normal.bg_color = Color(0, 0, 0, 0)
	normal.set_corner_radius_all(6)
	var pressed := StyleBoxFlat.new()
	pressed.bg_color = hover
	pressed.set_corner_radius_all(6)
	button.add_theme_stylebox_override("normal", normal)
	button.add_theme_stylebox_override("hover", pressed)
	button.add_theme_stylebox_override("pressed", pressed)
	button.add_theme_stylebox_override("disabled", normal)


func _apply_panel_box(panel: PanelContainer, background: Color, border: Color) -> void:
	var box := panel.get_theme_stylebox("panel").duplicate() as StyleBoxFlat
	if box == null:
		return
	box.bg_color = background
	box.border_color = border
	if border.a > 0.0:
		box.set_border_width_all(1)
	else:
		box.set_border_width_all(0)
	panel.add_theme_stylebox_override("panel", box)


func _accent_palette() -> Dictionary[String, Color]:
	if _ui_style != null:
		return _ui_style.get_accent_palette()
	return {
		"accent": DesignTokens.ACCENT,
		"deep": DesignTokens.ACCENT_DEEP,
		"soft": DesignTokens.ACCENT_SOFT,
	}


func _get_ui_style() -> UiStyleController:
	return _ui_style


func _on_theme_transition_starting(
	expand_new: bool, _origin_vp: Viewport, _origin_pos: Vector2
) -> void:
	if not visible:
		return
	ThemeTransition.begin_on_viewport(self, expand_new, ThemeTransition.NO_ORIGIN, _ui_style)


func _on_controller_changed() -> void:
	_update()


func _on_unread_changed(_count: int) -> void:
	if _controller != null:
		_update_unread(_controller.get_state())


func _on_publish_pressed() -> void:
	_open_publisher()


func _on_refresh_pressed() -> void:
	_refresh_async()


func _on_notice_refresh_pressed() -> void:
	_refresh_async()


func _on_notice_close_pressed() -> void:
	_is_notice_dismissed = true
	_notice_wrap.hide()


func _on_read_all_pressed() -> void:
	_controller.mark_read_async()
	ToastOverlay.present_in(
		self, "已全部标为已读。", ToastOverlay.KIND_SUCCESS, ToastOverlay.DEFAULT_SECONDS, _ui_style
	)


func _on_list_scroll_value_changed(_value: float) -> void:
	_at_bottom()


func _on_split_resized() -> void:
	_resize_split()


func _on_split_dragged(_offset: int) -> void:
	_ratio = clampf(
		_split.split_offset / maxf(1.0, _split.size.x), MIN_SPLIT_RATIO, MAX_SPLIT_RATIO
	)
	_queue_layout_save()


func _on_window_size_changed() -> void:
	_queue_layout_save()


func _update() -> void:
	if _controller == null:
		return
	var state: Dictionary = _controller.get_state()
	var posts: Array[Dictionary] = _controller.get_posts()
	_posts_snapshot = posts
	_announce_failures(state, posts)
	_update_unread(state)
	_sync_rows(posts)
	_mark_selected_read(posts)
	_sync_details(posts)
	_sync_selection(posts)
	_refresh_placeholder(posts, state)


func _update_unread(state: Dictionary) -> void:
	var count := int(state.get("unread", 0))
	_unread_chip.visible = count > 0
	_unread.text = "%s 条未读" % (UNREAD_CAP_LABEL if count > UNREAD_CAP else str(count))
	var hint := bool(state.get("unread_hint", false))
	if hint and not _had_unread_hint:
		_is_notice_dismissed = false
	_had_unread_hint = hint
	var text := "有新的评论尚未同步到本地列表。" if hint else ""
	_notice.text = text
	_notice_wrap.visible = not text.is_empty() and not _is_notice_dismissed


func _shows_failure(state: Dictionary, posts: Array[Dictionary]) -> bool:
	if posts.is_empty():
		return false
	var phase := str(state.get("phase", ""))
	var code := str(state.get("code", ""))
	return phase == DynamicsController.PHASE_FAILED or code not in ["", DynamicsController.CODE_OK]


func _announce_failures(state: Dictionary, posts: Array[Dictionary]) -> void:
	var code := str(state.get("code", ""))
	var first_failed := (
		str(state.get("phase", "")) == DynamicsController.PHASE_FAILED and posts.is_empty()
	)
	if (_shows_failure(state, posts) or first_failed) and code != _last_failure_code:
		_last_failure_code = code
		if code == DynamicsController.CODE_AUTH_REJECTED:
			ErrorDialog.present(self, "登录已失效，请重新登录。")
		else:
			ErrorDialog.present(self, "暂时加载不出动态，点击重试。" if first_failed else "刷新失败，点击重试。")
	elif not _shows_failure(state, posts) and not first_failed:
		_last_failure_code = ""
	_announce_unread_failure(state)


func _announce_unread_failure(state: Dictionary) -> void:
	var unread_code := str(state.get("unread_code", ""))
	if unread_code not in ["", DynamicsController.CODE_OK] and unread_code != _last_unread_code:
		_last_unread_code = unread_code
		ErrorDialog.present(
			self,
			"登录已失效，请重新登录。"
			if unread_code == DynamicsController.CODE_AUTH_REJECTED
			else "未读状态同步失败。"
		)
	elif unread_code in ["", DynamicsController.CODE_OK]:
		_last_unread_code = ""


func _mark_selected_read(posts: Array[Dictionary]) -> void:
	if _selected.is_empty() or not visible:
		return
	for post: Dictionary in posts:
		var post_id := str(post.get("id", ""))
		if post_id != _selected:
			continue
		if not post.has("last_activity_at"):
			return
		if not _controller.is_unread(post):
			_read_request_key = ""
			return
		var key := (
			READ_ACTIVITY_KEY_FORMAT
			% [
				_selected,
				post.get("last_activity_at", ""),
				post.get("last_activity_id", ""),
			]
		)
		if key == _read_request_key:
			return
		_read_request_key = key
		_controller.dismiss_preview(_selected)
		_controller.mark_post_read_async(_selected)
		return


func _sync_rows(posts: Array[Dictionary]) -> void:
	var live: Dictionary[String, bool] = {}
	for index in posts.size():
		var post: Dictionary = posts[index]
		var post_id := str(post.get("id", ""))
		if post_id.is_empty():
			continue
		live[post_id] = true
		if not _rows.has(post_id):
			_rows[post_id] = _create_row(post)
		var row: DynamicPostRow = _rows[post_id]
		if _ui_style != null:
			row.apply_theme(_ui_style.is_dark(), _accent_palette())
		row.set_avatar(_row_avatar(post))
		row.set_unread(_controller.is_unread(post))
		var comment_count := int(post.get("comment_count", 0))
		if not post.has("comment_count"):
			var comment_state: Dictionary = _controller.get_comments(post_id)
			var comment_items: Variant = comment_state.get("items", [])
			comment_count = comment_items.size() if comment_items is Array else 0
		row.set_comment_count(comment_count)
		_list.move_child(row, index)
		if _details.has(post_id):
			_details[post_id].update_post(post)
	for id: String in _rows.keys():
		if live.has(id):
			continue
		var row: DynamicPostRow = _rows[id]
		_list.remove_child(row)
		row.queue_free()
		_rows.erase(id)
	_select_style()


func _create_row(post: Dictionary) -> DynamicPostRow:
	var row: DynamicPostRow = POST_ROW_SCENE.instantiate()
	var post_id := str(post.get("id", ""))
	row.name = "Post_" + post_id
	row.setup(post, _row_avatar(post))
	row.pressed.connect(_on_row_pressed.bind(post_id))
	_list.add_child(row)
	return row


func _on_row_pressed(id: String) -> void:
	select_post(id)


func _sync_details(posts: Array[Dictionary]) -> void:
	var live: Dictionary[String, bool] = {}
	for post: Dictionary in posts:
		live[str(post.get("id", ""))] = true
	for id: String in _details.keys():
		if live.has(id):
			continue
		var detail: DynamicDetail = _details[id]
		_right.remove_child(detail)
		detail.queue_free()
		_details.erase(id)
		_detail_scroll_positions.erase(id)
		_comments_refreshing.erase(id)


func _sync_selection(posts: Array[Dictionary]) -> void:
	if _selected.is_empty():
		return
	for post: Dictionary in posts:
		if str(post.get("id", "")) == _selected:
			return
	_selected = ""
	_read_request_key = ""
	for detail: DynamicDetail in _details.values():
		detail.hide()


func _refresh_placeholder(posts: Array[Dictionary], state: Dictionary) -> void:
	var is_empty := posts.is_empty()
	_list_scroll.visible = not is_empty
	%ListEmptyState.visible = is_empty
	if is_empty:
		var phase := str(state.get("phase", ""))
		if phase == DynamicsController.PHASE_LOADING:
			%ListEmptyTitle.text = "正在加载动态…"
			%ListEmptySubtitle.text = "请稍候"
			%ListEmptyAction.visible = false
		elif phase == DynamicsController.PHASE_FAILED:
			%ListEmptyTitle.text = "加载失败"
			%ListEmptySubtitle.text = "暂时无法获取动态列表"
			%ListEmptyAction.text = "重试"
			%ListEmptyAction.visible = true
		else:
			%ListEmptyTitle.text = "还没有动态"
			%ListEmptySubtitle.text = "天依发布的动态和你的分享都会出现在这里"
			%ListEmptyAction.text = "发布第一条动态"
			%ListEmptyAction.visible = true
	_empty.visible = _selected.is_empty()
	_empty.text = "选择左侧的一条动态查看详情"
	_refresh_button.disabled = bool(state.get("busy", false))


func _on_empty_action() -> void:
	var state: Dictionary = _controller.get_state()
	if str(state.get("phase", "")) == DynamicsController.PHASE_FAILED:
		_refresh_async()
	else:
		_open_publisher()


func _select_style() -> void:
	var palette := _accent_palette()
	var dark := _ui_style != null and _ui_style.is_dark()
	var accent: Color = palette.get("accent", DesignTokens.ACCENT) if dark else palette.get("deep", DesignTokens.ACCENT_DEEP)
	var yellow := _ui_style != null and _ui_style.is_yellow_accent()
	var normal := get_theme_stylebox("normal", "DynamicsPost").duplicate() as StyleBoxFlat
	var selected := get_theme_stylebox("selected", "DynamicsPost").duplicate() as StyleBoxFlat
	if normal != null:
		normal.bg_color = Color(0, 0, 0, 0)
		normal.border_color = Color(0, 0, 0, 0)
		normal.set_border_width_all(0)
	if selected != null:
		selected.bg_color = (
			Color(accent.r, accent.g, accent.b, 0.18)
			if dark
			else palette.get("soft", DesignTokens.ACCENT_SOFT)
		)
		if dark:
			selected.border_color = Color(0, 0, 0, 0)
			selected.set_border_width_all(0)
		else:
			selected.border_color = palette.get("deep", DesignTokens.ACCENT_DEEP) if yellow else Color(accent.r, accent.g, accent.b, 0.55)
			selected.set_border_width_all(1)
	for id: String in _rows.keys():
		var style := selected if id == _selected else normal
		_rows[id].add_theme_stylebox_override("normal", style)


func _select_post_from_posts(id: String, posts: Array[Dictionary]) -> bool:
	var selected_post: Dictionary = {}
	for post: Dictionary in posts:
		if str(post.get("id", "")) == id:
			selected_post = post
			break
	if selected_post.is_empty():
		return false
	if _selected == id:
		_refresh_selected_comments_async(id)
		return true
	if _controller.is_unread(selected_post):
		_controller.dismiss_preview(id)
		_controller.mark_post_read_async(id)
	if not _selected.is_empty() and _details.has(_selected):
		_detail_scroll_positions[_selected] = _details[_selected].get_reading_position()
	_selected = id
	_read_request_key = ""
	_empty.hide()
	for detail: DynamicDetail in _details.values():
		detail.hide()
	if not _details.has(id):
		var detail: DynamicDetail = DYNAMIC_DETAIL_SCENE.instantiate()
		if _ui_style != null:
			detail.set_ui_style(_ui_style)
			detail.apply_theme(_ui_style.is_dark(), _accent_palette())
		detail.setup(_controller, selected_post, _drafts, _scope)
		detail.set_avatar_context(_custom_avatar, _username, _agent_avatar)
		_details[id] = detail
		_right.add_child(detail)
	_details[id].show()
	var position := int(_detail_scroll_positions.get(id, 0))
	_details[id].restore_reading_position(position)
	_select_style()
	_refresh_selected_comments_async(id)
	return true


func _refresh_selected_comments_async(id: String) -> void:
	if not is_inside_tree() or not _details.has(id) or _comments_refreshing.get(id, false):
		return
	var state: Dictionary = _controller.get_comments(id)
	if bool(state.get("busy", false)):
		return
	var detail: DynamicDetail = _details[id]
	if not is_instance_valid(detail):
		return
	_comments_refreshing[id] = true
	await detail.refresh_comments_async()
	if is_instance_valid(self) and is_inside_tree():
		_comments_refreshing.erase(id)


func _refresh_async() -> void:
	if _is_refreshing:
		return
	_is_refreshing = true
	_is_notice_dismissed = false
	var generation := _refresh_generation
	await _controller.refresh_async()
	if not is_instance_valid(self) or not is_inside_tree() or generation != _refresh_generation:
		return
	if not _selected.is_empty() and _details.has(_selected):
		await _refresh_selected_comments_async(_selected)
	if not is_instance_valid(self) or not is_inside_tree() or generation != _refresh_generation:
		return
	_is_refreshing = false


func _open_publisher() -> void:
	if _publisher_is_valid():
		if _publisher.visible:
			return
		_publisher.open()
		return
	_publisher = PUBLISH_OVERLAY_SCENE.instantiate()
	if _ui_style != null:
		_publisher.set_ui_style(_ui_style)
		_ui_style.apply_view(
			_publisher, {"PublishButton": "action_send", "CancelPublish": "action_close"}
		)
	_publisher.setup(_controller, _drafts, _scope)
	add_child(_publisher)
	_publisher.published.connect(_on_post_published)
	_publisher.open()


func _on_post_published(id: String) -> void:
	_update()
	if (
		not id.is_empty()
		and _posts_snapshot.any(
			func(post: Dictionary) -> bool: return str(post.get("id", "")) == id
		)
	):
		_select_post_from_posts(id, _posts_snapshot)
	_list_scroll.scroll_vertical = 0


func _publisher_is_valid() -> bool:
	return is_instance_valid(_publisher)


func _publisher_is_visible() -> bool:
	return _publisher_is_valid() and _publisher.visible


func _list_input(event: InputEvent) -> void:
	if (
		event is InputEventMouseButton
		and event.pressed
		and event.button_index == MOUSE_BUTTON_WHEEL_DOWN
	):
		_at_bottom.call_deferred()


func _at_bottom() -> void:
	var bar := _list_scroll.get_v_scroll_bar()
	var state: Dictionary = _controller.get_state()
	var is_near_bottom := bar.value + bar.page >= bar.max_value - LOAD_MORE_THRESHOLD_PX
	if is_near_bottom and bool(state.get("has_more", false)) and not bool(state.get("busy", false)):
		_load_more_async()


func _load_more_async() -> void:
	await _controller.load_more_async()
	if not is_instance_valid(self) or not is_inside_tree():
		return


func _resize_split() -> void:
	_split.split_offset = int(
		clampf(
			_split.size.x * _ratio,
			SPLIT_MIN_WIDTH,
			maxf(SPLIT_MIN_WIDTH, _split.size.x - SPLIT_RIGHT_MIN_WIDTH)
		)
	)


func _queue_layout_save() -> void:
	if _layout_save_timer != null and _layout_save_timer.is_inside_tree():
		_layout_save_timer.start()


func _on_layout_save_timeout() -> void:
	_save_layout()


func _save_layout() -> void:
	if window_system.is_minimized(self):
		return
	var config: SettingsStore = settings
	config.set_value(SETTINGS_SECTION, SETTINGS_SIZE_KEY, size.max(min_size))
	config.set_value(SETTINGS_SECTION, SETTINGS_RATIO_KEY, _ratio)
	var save_error: Error = config.save_settings()
	if save_error != OK and _log != null:
		var fields := {
			"action": "dynamics",
			"code": LOG_CODE_SAVE_FAILED,
			"phase": "failed",
			"detail": "dynamics window layout save failed: %s" % error_string(save_error),
		}
		_log.warn(LOG_EVENT_WINDOW_STATE_CHANGED, fields)
