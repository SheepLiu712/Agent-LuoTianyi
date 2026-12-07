extends VBoxContainer

const DynamicsController = preload("res://src/session/dynamics_controller.gd")
const DraftStore = preload("res://src/storage/draft_store.gd")
const DraftAutosave = preload("res://src/ui/draft_autosave.gd")
const UiStyleController = preload("res://src/application/ui_style_controller.gd")
const CommentRow = preload("res://src/ui/dynamic_comment_row.gd")
const UnifiedDropdown = preload("res://src/ui/unified_dropdown.gd")
const InputService = preload("res://src/platform/input_service.gd")
const COMMENT_ROW_SCENE = preload("res://scenes/ui/dynamics/dynamic_comment_row.tscn")
const CHAT_AGENT_ICON := preload("res://assets/ui/tianyi_icon.png")
const USER_ICON := preload("res://assets/ui/user_icon.png")
const ErrorDialog = preload("res://src/ui/error_dialog.gd")
const ToastOverlay = preload("res://src/ui/toast_overlay.gd")
const UiMotion = preload("res://src/ui/ui_motion.gd")
const PostRow = preload("res://src/ui/dynamic_post_row.gd")
const DesignTokens = preload("res://src/ui/design_tokens.gd")

const ACTION_REFRESH := "refresh"
const ACTION_COPY := "copy"
const CODE_TIMEOUT := "TIMEOUT"
const CODE_NETWORK_ERROR := "NETWORK_ERROR"
const CODE_OK := DynamicsController.CODE_OK
const CODE_BUSY := DynamicsController.CODE_BUSY
const CODE_INVALID_INPUT := DynamicsController.CODE_INVALID_INPUT
const CODE_COMMENT_NOT_ALLOWED := DynamicsController.CODE_COMMENT_NOT_ALLOWED
const CODE_INVALID_REPLY_TARGET := DynamicsController.CODE_INVALID_REPLY_TARGET
const CODE_UNKNOWN := DynamicsController.CODE_UNKNOWN
const DRAFT_LINE_HEIGHT := 21.0
const DRAFT_PADDING := 23.0
const DRAFT_MIN_HEIGHT := 44.0
const DRAFT_MAX_HEIGHT := 88.0
const LOAD_MORE_THRESHOLD_PX := 24.0
const SECONDS_PER_MINUTE := 60
const SECONDS_PER_HOUR := 3600
const SECONDS_PER_DAY := 86400
const DAYS_PER_WEEK := 7
const HOUR_MAX := 23
const MINUTE_MAX := 59
const SECOND_MAX := 59
const DAYS_IN_MONTH := [31, 0, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31]

@export var input_service: InputService = InputService.new()

var _controller: DynamicsController
var _post: Dictionary = {}
var _reply_target_id := ""
var _drafts: DraftStore
var _scope := ""
var _comment_autosave: DraftAutosave
var _has_reply_target_failure := false
var _rows: Dictionary[String, CommentRow] = {}
var _is_writing := false
var _last_comment_code := ""
var _is_initialized := false
var _ui_style: UiStyleController
var _is_dark := false
var _pending_scroll := -1
var _is_applying_scroll := false
var _is_restore_running := false
var _custom_avatar: Texture2D
var _agent_avatar: Texture2D
var _username := ""

@onready var _scroll: ScrollContainer = %DetailScroll
@onready var _v_scroll_bar: VScrollBar = _scroll.get_v_scroll_bar()
@onready var _column: VBoxContainer = %Column
@onready var _avatar: TextureRect = %Avatar
@onready var _author: Label = %Author
@onready var _created_at: Label = %CreatedAt
@onready var _source_tag: Label = %Source
@onready var _body: RichTextLabel = %Body
@onready var _action_comments: Button = %ActionComments
@onready var _action_copy: Button = %ActionCopy
@onready var _action_more: UnifiedDropdown = %ActionMore
@onready var _comments_heading: Label = %CommentsHeading
@onready var _notice: Label = %Notice
@onready var _composer_bar: PanelContainer = %ComposerBar
@onready var _reply_chip_row: HBoxContainer = %ReplyChipRow
@onready var _reply_label: Label = %ReplyLabel
@onready var _cancel: Button = %CancelReply
@onready var _draft: TextEdit = %CommentDraft
@onready var _send: Button = %Send
@onready var _comments: VBoxContainer = %Comments


func _ready() -> void:
	UiMotion.bind_interactive_cursors(self)
	if _controller == null:
		return
	_initialize()
	apply_theme(_is_dark, _detail_palette())


func _notification(what: int) -> void:
	if what == NOTIFICATION_VISIBILITY_CHANGED and is_node_ready():
		call_deferred("_try_restore_scroll_async")


func _exit_tree() -> void:
	flush_drafts()
	if _comment_autosave != null:
		_comment_autosave.dispose()


static func get_avatar_texture(
		item: Dictionary,
		custom: Texture2D,
		username: String,
		agent_custom: Texture2D = null
) -> Texture2D:
	var author_type := str(item.get("author_type", ""))
	var author_name := str(item.get("author_name", ""))
	if custom != null and author_type == "user" and author_name == username:
		return custom
	if agent_custom != null and author_type == "agent":
		return agent_custom
	return CHAT_AGENT_ICON if author_type == "agent" else USER_ICON


static func format_relative_time(raw: String) -> String:
	if not _is_valid_time_string(raw):
		return raw
	var normalized := raw.replace(" ", "T")
	var epoch := Time.get_unix_time_from_datetime_string(normalized)
	if Time.get_datetime_string_from_unix_time(epoch) != normalized:
		return raw
	var timezone: Dictionary = Time.get_time_zone_from_system()
	var utc_bias_seconds := int(timezone.get("bias", 0)) * SECONDS_PER_MINUTE
	var age_seconds := int(Time.get_unix_time_from_system()) - (epoch - utc_bias_seconds)
	if age_seconds < 0:
		return raw
	return _format_age(age_seconds, raw)


static func _format_age(age_seconds: int, raw: String) -> String:
	if age_seconds < SECONDS_PER_MINUTE:
		return "刚刚"
	if age_seconds < SECONDS_PER_HOUR:
		return "%s分钟前" % floori(float(age_seconds) / SECONDS_PER_MINUTE)
	if age_seconds < SECONDS_PER_DAY:
		return "%s小时前" % floori(float(age_seconds) / SECONDS_PER_HOUR)
	if age_seconds < DAYS_PER_WEEK * SECONDS_PER_DAY:
		return "%s天前" % floori(float(age_seconds) / SECONDS_PER_DAY)
	return raw.left(10)


static func _is_valid_time_string(raw: String) -> bool:
	if raw.length() != 19:
		return false
	if raw.substr(4, 1) != "-" or raw.substr(7, 1) != "-":
		return false
	if raw.substr(10, 1) != " " or raw.substr(13, 1) != ":" or raw.substr(16, 1) != ":":
		return false
	for section in [raw.substr(0, 4), raw.substr(5, 2), raw.substr(8, 2)]:
		if not section.is_valid_int():
			return false
	for section in [raw.substr(11, 2), raw.substr(14, 2), raw.substr(17, 2)]:
		if not section.is_valid_int():
			return false
	return _is_valid_calendar_time(raw)


static func _is_valid_calendar_time(raw: String) -> bool:
	var year := int(raw.substr(0, 4))
	var month := int(raw.substr(5, 2))
	var day := int(raw.substr(8, 2))
	var hour := int(raw.substr(11, 2))
	var minute := int(raw.substr(14, 2))
	var second := int(raw.substr(17, 2))
	if year < 1 or month < 1 or month > DAYS_IN_MONTH.size():
		return false
	var month_days := _days_in_month(year, month)
	return (
		day >= 1
		and day <= month_days
		and hour >= 0
		and hour <= HOUR_MAX
		and minute >= 0
		and minute <= MINUTE_MAX
		and second >= 0
		and second <= SECOND_MAX
	)


static func _days_in_month(year: int, month: int) -> int:
	if month != 2:
		return DAYS_IN_MONTH[month - 1]
	if _is_leap_year(year):
		return 29
	return 28


static func _is_leap_year(year: int) -> bool:
	return year % 400 == 0 or (year % 4 == 0 and year % 100 != 0)


func set_avatar_context(texture: Texture2D, username: String, agent_texture: Texture2D = null) -> void:
	_custom_avatar = texture
	_agent_avatar = agent_texture
	_username = username
	if not is_node_ready() or not _post.has("id"):
		return
	_avatar.texture = _avatar_for(_post)
	var state := _controller.get_comments(str(_post.get("id", "")))
	var items: Array = state.get("items", [])
	for item_variant in items:
		if not item_variant is Dictionary:
			continue
		var item: Dictionary = item_variant
		var comment_id := str(item.get("id", ""))
		if _rows.has(comment_id):
			_rows[comment_id].set_avatar(_avatar_for(item))


func set_ui_style(style: UiStyleController) -> void:
	_ui_style = style


func apply_theme(dark: bool, palette: Dictionary = {}) -> void:
	_is_dark = dark
	if not is_node_ready():
		return
	var theme := _detail_theme(dark, palette)
	_apply_detail_actions(dark, theme)
	_apply_detail_composer(dark, theme)
	var palette_use: Dictionary = theme["palette"]
	for row: CommentRow in _rows.values():
		row.apply_theme(dark, palette_use, theme["yellow"])


func _detail_theme(dark: bool, palette: Dictionary) -> Dictionary:
	var ink := DesignTokens.SETTINGS_INK_DARK if dark else DesignTokens.SETTINGS_INK
	var muted := DesignTokens.SETTINGS_MUTED_DARK if dark else DesignTokens.SETTINGS_MUTED
	var palette_use := palette if not palette.is_empty() else _detail_palette()
	var accent: Color = (
		palette_use.get("accent", DesignTokens.ACCENT)
		if dark
		else palette_use.get("deep", DesignTokens.ACCENT_DEEP)
	)
	var soft: Color = palette_use.get("soft", DesignTokens.ACCENT_SOFT)
	var yellow := _ui_style != null and _ui_style.is_yellow_accent()
	var hover := Color(accent.r, accent.g, accent.b, 0.12 if dark else 0.09)
	return {
		"ink": ink, "muted": muted, "palette": palette_use, "accent": accent,
		"soft": soft, "yellow": yellow, "hover": hover,
	}


func _apply_detail_actions(dark: bool, theme: Dictionary) -> void:
	var ink: Color = theme["ink"]
	var muted: Color = theme["muted"]
	var accent: Color = theme["accent"]
	_author.add_theme_color_override("font_color", ink)
	_created_at.add_theme_color_override("font_color", muted)
	_source_tag.add_theme_color_override("font_color", muted)
	_body.add_theme_color_override("default_color", ink)
	_comments_heading.add_theme_color_override("font_color", muted)
	_notice.add_theme_color_override("font_color", muted)
	_action_comments.add_theme_color_override("font_color", accent)
	_action_comments.add_theme_color_override("font_hover_color", accent)
	_action_comments.add_theme_color_override("font_pressed_color", accent)
	_action_comments.add_theme_color_override("icon_normal_color", accent)
	_action_comments.add_theme_color_override("icon_hover_color", accent)
	_action_comments.add_theme_color_override("icon_pressed_color", accent)
	_action_copy.add_theme_color_override("font_color", ink)
	_action_copy.add_theme_color_override("font_hover_color", ink)
	_action_copy.add_theme_color_override("font_pressed_color", ink)
	_action_copy.add_theme_color_override("icon_normal_color", ink)
	_action_copy.add_theme_color_override("icon_hover_color", ink)
	_action_copy.add_theme_color_override("icon_pressed_color", ink)
	_action_more.add_theme_color_override("icon_normal_color", ink)
	_action_more.add_theme_color_override("icon_hover_color", ink)
	_action_more.add_theme_color_override("icon_pressed_color", ink)
	_action_comments.icon = load(DesignTokens.build_icon_path("ui_comment", dark)) as Texture2D
	_action_copy.icon = load(DesignTokens.build_icon_path("action_copy", dark)) as Texture2D
	_action_more.icon = load(DesignTokens.build_icon_path("ui_more_horiz", dark)) as Texture2D
	_apply_ghost(_action_comments, theme["hover"])
	_apply_ghost(_action_copy, theme["hover"])
	_apply_ghost(_action_more, theme["hover"])


func _apply_detail_composer(dark: bool, theme: Dictionary) -> void:
	var ink: Color = theme["ink"]
	var muted: Color = theme["muted"]
	var accent: Color = theme["accent"]
	var soft: Color = theme["soft"]
	var yellow: bool = theme["yellow"]
	var palette_use: Dictionary = theme["palette"]
	_apply_panel(
		_composer_bar,
		DesignTokens.NIGHT_CHAT if dark else Color("f4f9fc"),
		Color(0, 0, 0, 0) if dark else (palette_use.get("deep", DesignTokens.ACCENT_DEEP) if yellow else Color("edf1f5"))
	)
	var chip := $ComposerBar/ComposerCol/ReplyChipRow/ReplyChip as PanelContainer
	_apply_panel(
		chip,
		Color(accent.r, accent.g, accent.b, 0.12) if dark else soft,
		Color(0, 0, 0, 0) if dark else (palette_use.get("deep", DesignTokens.ACCENT_DEEP) if yellow else Color(accent.r, accent.g, accent.b, 0.28))
	)
	_reply_label.add_theme_color_override("font_color", accent)
	_cancel.add_theme_color_override("font_color", accent)
	_cancel.add_theme_color_override("font_hover_color", accent)
	_draft.add_theme_stylebox_override("normal", _input_style(dark, false, palette_use))
	_draft.add_theme_stylebox_override("focus", _input_style(dark, true, palette_use))
	_draft.add_theme_color_override("font_color", ink)
	_draft.add_theme_color_override("font_placeholder_color", muted)
	_draft.add_theme_color_override("caret_color", accent)
	var primary_ink := UiStyleController.get_contrast_ink(palette_use.get("accent", DesignTokens.ACCENT))
	_send.add_theme_color_override("font_color", primary_ink)
	_send.add_theme_color_override("font_hover_color", primary_ink)
	_send.add_theme_color_override("font_pressed_color", primary_ink)
	if _ui_style != null:
		_ui_style.apply_primary_button(_send, palette_use)


func _apply_ghost(button: Button, hover: Color) -> void:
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


func _apply_panel(panel: PanelContainer, background: Color, border: Color) -> void:
	var box := panel.get_theme_stylebox("panel").duplicate() as StyleBoxFlat
	if box == null:
		return
	box.bg_color = background
	box.border_color = border
	box.set_border_width_all(1 if border.a > 0.0 else 0)
	panel.add_theme_stylebox_override("panel", box)


func _input_style(dark: bool, focused: bool, palette: Dictionary = {}) -> StyleBoxFlat:
	var accent: Color = (
		palette.get("accent", DesignTokens.ACCENT)
		if dark
		else palette.get("deep", DesignTokens.ACCENT_DEEP)
	)
	var box := StyleBoxFlat.new()
	var yellow := (
		_ui_style != null and _ui_style.is_yellow_accent()
	)
	if dark:
		box.bg_color = DesignTokens.NIGHT_RAISED
		box.border_color = accent if focused else Color(0, 0, 0, 0)
		box.set_border_width_all(2 if focused else 0)
	else:
		box.bg_color = Color.WHITE
		box.border_color = (
			palette.get("deep", DesignTokens.ACCENT_DEEP)
			if yellow
			else (accent if focused else Color("dbe7f0"))
		)
		box.set_border_width_all(2 if focused else 1)
	box.set_corner_radius_all(6)
	box.content_margin_left = 10.0
	box.content_margin_right = 10.0
	box.content_margin_top = 8.0
	box.content_margin_bottom = 8.0
	return box


func _detail_palette() -> Dictionary:
	if _ui_style != null:
		return _ui_style.get_accent_palette()
	return {
		"accent": DesignTokens.ACCENT,
		"deep": DesignTokens.ACCENT_DEEP,
		"soft": DesignTokens.ACCENT_SOFT,
	}


func setup(
		controller: DynamicsController,
		post: Dictionary,
		drafts: DraftStore = null,
		scope: String = ""
) -> void:
	if str(post.get("id", "")).is_empty():
		return
	_controller = controller
	_post = post.duplicate(true)
	_drafts = drafts
	_scope = scope
	if is_node_ready():
		_initialize()


func update_post(post: Dictionary) -> void:
	if str(post.get("id", "")).is_empty():
		return
	_post = post.duplicate(true)
	var content := str(_post.get("content", ""))
	if _body.text != content:
		_body.text = content
	_author.text = str(_post.get("author_name", ""))
	_created_at.text = str(_post.get("created_at", ""))
	_source_tag.text = PostRow.get_post_source_label(_post)
	var is_comment_allowed := bool(_post.get("allow_comment", false))
	_notice.visible = not is_comment_allowed
	_composer_bar.visible = is_comment_allowed
	_draft.editable = is_comment_allowed and not _is_writing
	_send.disabled = not _draft.editable
	for row in _rows.values():
		row.set_allow_comment(is_comment_allowed)


func is_dirty() -> bool:
	return _is_writing or not _draft.text.is_empty()


func get_reading_position() -> int:
	return _pending_scroll if _pending_scroll >= 0 else _scroll.scroll_vertical


func restore_reading_position(position: int) -> void:
	_pending_scroll = maxi(0, position)
	_try_restore_scroll_async()


func update_comments() -> void:
	if not is_node_ready() or not _post.has("id"):
		return
	var previous_scroll := _v_scroll_bar.value
	var state := _controller.get_comments(str(_post.get("id", "")))
	_update_comment_status(state)
	var items: Array = state.get("items", [])
	var names: Dictionary[String, String] = {}
	var live_rows: Dictionary[String, bool] = {}
	for item_variant in items:
		if not item_variant is Dictionary:
			continue
		var item: Dictionary = item_variant
		var comment_id := str(item.get("id", ""))
		if comment_id.is_empty():
			continue
		live_rows[comment_id] = true
		names[comment_id] = str(item.get("author_name", ""))
	var count := maxi(items.size(), int(_post.get("comment_count", 0)))
	_action_comments.text = "评论 %d" % count
	_comments_heading.text = "全部评论 · %d" % count
	var row_index := 0
	for item_variant in items:
		if not item_variant is Dictionary:
			continue
		var item: Dictionary = item_variant
		if not str(item.get("id", "")).is_empty():
			_sync_row(item, row_index, names)
			row_index += 1
	_prune_rows(live_rows)
	_sync_reply_target(names, state)
	if _pending_scroll >= 0:
		_try_restore_scroll_async(state)
	elif previous_scroll > 0:
		_pending_scroll = int(previous_scroll)
		_try_restore_scroll_async(state)


func flush_drafts() -> bool:
	var is_successful := true
	if _comment_autosave != null:
		is_successful = _comment_autosave.flush() and is_successful
	if _has_reply_target_failure:
		_set_reply_target(_reply_target_id)
		is_successful = not _has_reply_target_failure and is_successful
	return is_successful


func loss_warnings() -> Array[String]:
	if _drafts == null or _scope.is_empty():
		return ["动态评论草稿"] if is_dirty() else []
	var warnings: Array[String] = []
	if _is_writing:
		warnings.append("评论或回复正在发送，退出后结果可能未确认")
	if not _draft.text.strip_edges().is_empty() and _comment_autosave != null:
		if _comment_autosave.has_failure():
			warnings.append("评论草稿保存失败")
	if _has_reply_target_failure:
		warnings.append("回复对象保存失败")
	return warnings


func clear_drafts() -> void:
	_draft.clear()
	if _comment_autosave != null:
		_comment_autosave.clear()
	_set_reply_target("")
	_has_reply_target_failure = false
	_sync_reply_chip()
	_sync_draft_height()


func refresh_comments_async() -> void:
	if not is_inside_tree() or not _post.has("id"):
		return
	await _controller.refresh_comments_async(str(_post.get("id", "")))
	if not is_instance_valid(self) or not is_inside_tree():
		return


func _initialize() -> void:
	if _is_initialized:
		return
	_is_initialized = true
	_avatar.texture = _avatar_for(_post)
	_author.text = str(_post.get("author_name", ""))
	_created_at.text = str(_post.get("created_at", ""))
	_source_tag.text = PostRow.get_post_source_label(_post)
	_send.pressed.connect(_submit_comment_async)
	_cancel.pressed.connect(_clear_reply_target)
	_action_comments.pressed.connect(_on_action_comments_pressed)
	_action_copy.pressed.connect(_copy_post_body)
	_action_more.set_items([
		{"id": ACTION_REFRESH, "label": "刷新评论"},
		{"id": ACTION_COPY, "label": "复制动态正文"},
	])
	_action_more.activated.connect(_on_action_more_activated)
	_draft.text_changed.connect(_sync_draft_height)
	_v_scroll_bar.value_changed.connect(_on_scroll_value_changed)
	_v_scroll_bar.gui_input.connect(_scroll_input)
	_scroll.gui_input.connect(_scroll_input)
	_column.resized.connect(_on_column_resized)
	_controller.dynamics_changed.connect(update_comments)
	_bind_drafts()
	update_post(_post)
	update_comments()


func _update_comment_status(state: Dictionary) -> void:
	var code := str(state.get("code", ""))
	if code not in ["", CODE_OK]:
		if code != _last_comment_code:
			_last_comment_code = code
			ErrorDialog.present(self, "评论加载失败，已保留现有内容，可重试。")
	else:
		_last_comment_code = ""


func _copy_post_body() -> void:
	var content := str(_post.get("content", ""))
	if input_service.copy_text(content) == OK:
		ToastOverlay.present_in(
			self, "已复制动态正文。", ToastOverlay.KIND_SUCCESS, ToastOverlay.DEFAULT_SECONDS, _ui_style
		)
	else:
		ErrorDialog.present(self, "复制失败，请检查系统剪贴板。")


func _on_action_comments_pressed() -> void:
	_draft.grab_focus()


func _on_action_more_activated(action_id: String) -> void:
	match action_id:
		ACTION_REFRESH:
			refresh_comments_async()
		ACTION_COPY:
			_copy_post_body()


func _sync_draft_height() -> void:
	var line_count := _draft.get_line_count()
	for line_index in _draft.get_line_count():
		line_count += _draft.get_line_wrap_count(line_index)
	var target_height := clampf(
		line_count * DRAFT_LINE_HEIGHT + DRAFT_PADDING,
		DRAFT_MIN_HEIGHT,
		DRAFT_MAX_HEIGHT
	)
	_draft.custom_minimum_size.y = target_height


func _avatar_for(item: Dictionary) -> Texture2D:
	return get_avatar_texture(item, _custom_avatar, _username, _agent_avatar)


func _on_scroll_value_changed(_value: float) -> void:
	_at_bottom()


func _on_column_resized() -> void:
	if _pending_scroll >= 0:
		_try_restore_scroll_async()


func _try_restore_scroll_async(state: Dictionary = {}) -> void:
	if _pending_scroll < 0 or _is_restore_running or not is_inside_tree():
		return
	if not is_visible_in_tree() or not _post.has("id"):
		return
	if state.is_empty():
		state = _controller.get_comments(str(_post.get("id", "")))
	if bool(state.get("busy", false)):
		return
	_is_restore_running = true
	await get_tree().process_frame
	if not is_instance_valid(self) or not is_inside_tree():
		return
	await get_tree().process_frame
	if not is_instance_valid(self) or not is_inside_tree():
		return
	_is_restore_running = false
	if not is_visible_in_tree():
		return
	state = _controller.get_comments(str(_post.get("id", "")))
	if bool(state.get("busy", false)):
		return
	_is_applying_scroll = true
	var maximum := maxi(0, int(_v_scroll_bar.max_value - _v_scroll_bar.page))
	_scroll.scroll_vertical = clampi(_pending_scroll, 0, maximum)
	_is_applying_scroll = false
	_pending_scroll = -1


func _scroll_input(event: InputEvent) -> void:
	if not is_visible_in_tree() or not _is_scroll_input(event):
		return
	_pending_scroll = -1
	_at_bottom.call_deferred()


func _is_scroll_input(event: InputEvent) -> bool:
	if event is InputEventPanGesture or event is InputEventScreenDrag:
		return true
	if event is InputEventKey:
		return _is_scroll_key(event)
	if not event is InputEventMouseButton or not event.pressed:
		return false
	if event.button_index in [MOUSE_BUTTON_WHEEL_UP, MOUSE_BUTTON_WHEEL_DOWN]:
		return true
	return _is_scrollbar_click(event)


func _is_scroll_key(event: InputEventKey) -> bool:
	return event.pressed and event.keycode in [
		KEY_UP,
		KEY_DOWN,
		KEY_PAGEUP,
		KEY_PAGEDOWN,
		KEY_HOME,
		KEY_END,
	]


func _is_scrollbar_click(event: InputEventMouseButton) -> bool:
	return event.button_index == MOUSE_BUTTON_LEFT and _v_scroll_bar.get_global_rect().has_point(
		event.global_position
	)


func _sync_row(item: Dictionary, index: int, names: Dictionary[String, String]) -> void:
	var comment_id := str(item.get("id", ""))
	var target_value: Variant = item.get("parent_comment_id", "")
	var reply_target_id := "" if target_value == null else str(target_value)
	var reply_to_name := "" if reply_target_id.is_empty() else str(names.get(reply_target_id, "较早评论"))
	var is_post_author := _is_post_author(item)
	var row: CommentRow
	if _rows.has(comment_id):
		row = _rows[comment_id]
	else:
		row = COMMENT_ROW_SCENE.instantiate()
		_comments.add_child(row)
		_rows[comment_id] = row
	row.setup(
		_avatar_for(item),
		str(item.get("author_name", "")),
		str(item.get("content", "")),
		format_relative_time(str(item.get("created_at", ""))),
		str(item.get("created_at", "")),
		bool(_post.get("allow_comment", false)),
		_reply_action(comment_id, str(item.get("author_name", ""))),
		is_post_author,
		reply_to_name
	)
	row.apply_theme(_is_dark, _detail_palette(), _ui_style != null and _ui_style.is_yellow_accent())
	row.set_highlighted(comment_id == _reply_target_id)
	_comments.move_child(row, index)


func _prune_rows(live_rows: Dictionary[String, bool]) -> void:
	for comment_id in _rows.keys():
		if live_rows.has(comment_id):
			continue
		var row: CommentRow = _rows[comment_id]
		_comments.remove_child(row)
		row.queue_free()
		_rows.erase(comment_id)


func _is_post_author(item: Dictionary) -> bool:
	var item_author_type := str(item.get("author_type", ""))
	var post_author_type := str(_post.get("author_type", ""))
	var item_author_name := str(item.get("author_name", ""))
	var post_author_name := str(_post.get("author_name", ""))
	return item_author_type == post_author_type and item_author_name == post_author_name


func _reply_action(comment_id: String, author_name: String) -> Callable:
	return Callable(self, "_on_reply_requested").bind(comment_id, author_name)


func _on_reply_requested(comment_id: String, author_name: String) -> void:
	if _is_writing or not bool(_post.get("allow_comment", false)):
		return
	_set_reply_target(comment_id)
	_reply_label.text = "回复 @" + author_name
	_sync_reply_chip()
	_draft.grab_focus()


func _clear_reply_target() -> void:
	_set_reply_target("")
	_sync_reply_chip()


func _sync_reply_chip() -> void:
	_reply_chip_row.visible = not _reply_target_id.is_empty()
	for comment_id in _rows:
		_rows[comment_id].set_highlighted(comment_id == _reply_target_id)


func _bind_drafts() -> void:
	if _drafts == null or _scope.is_empty():
		return
	_comment_autosave = DraftAutosave.new()
	var comment_id := str(_post.get("id", ""))
	_comment_autosave.bind(_draft, _drafts, _scope, "dynamics.comment." + comment_id)
	_reply_target_id = str(_drafts.read_text(_scope, _reply_target_key()))
	_sync_reply_chip()
	_sync_draft_height()


func _set_reply_target(comment_id: String) -> void:
	_reply_target_id = comment_id
	if _drafts == null or _scope.is_empty():
		_has_reply_target_failure = false
		return
	_has_reply_target_failure = int(
		_drafts.write_text(_scope, _reply_target_key(), comment_id)
	) != OK


func _reply_target_key() -> String:
	return "dynamics.reply_to." + str(_post.get("id", ""))


func _sync_reply_target(names: Dictionary[String, String], state: Dictionary) -> void:
	if _reply_target_id.is_empty():
		_sync_reply_chip()
		return
	if names.has(_reply_target_id):
		_reply_label.text = "回复 @" + str(names.get(_reply_target_id, ""))
		_sync_reply_chip()
		return
	var is_loaded := bool(state.get("loaded", false))
	var has_more := bool(state.get("has_more", false))
	var is_busy := bool(state.get("busy", false))
	if is_loaded and not has_more and not is_busy:
		_set_reply_target("")
		_sync_reply_chip()


func _submit_comment_async() -> void:
	if _is_writing or not bool(_post.get("allow_comment", false)):
		return
	_is_writing = true
	update_post(_post)
	_cancel.disabled = true
	var post_id := str(_post.get("id", ""))
	var result := await _controller.comment_async(post_id, _draft.text, _reply_target_id)
	if not is_instance_valid(self) or not is_inside_tree():
		return
	_is_writing = false
	update_post(_post)
	_cancel.disabled = false
	if bool(result.get("ok", false)):
		_draft.clear()
		if _comment_autosave != null:
			_comment_autosave.clear()
		_set_reply_target("")
		_sync_reply_chip()
		_sync_draft_height()
	else:
		var code := str(result.get("code", CODE_UNKNOWN))
		ErrorDialog.present(self, _comment_error_text(code))


func _comment_error_text(code: String) -> String:
	match code:
		CODE_TIMEOUT, CODE_NETWORK_ERROR:
			return "发送结果不确定，请先刷新核实；草稿已保留。"
		CODE_INVALID_INPUT:
			return "评论内容不能为空。"
		CODE_BUSY:
			return "正在发送，请稍候。"
		CODE_COMMENT_NOT_ALLOWED:
			return "此动态不支持评论。"
		CODE_INVALID_REPLY_TARGET:
			return "回复对象已不存在。"
		_:
			return "评论失败，草稿已保留。"


func _at_bottom() -> void:
	if not is_visible_in_tree() or _is_applying_scroll or _pending_scroll >= 0:
		return
	var state := _controller.get_comments(str(_post.get("id", "")))
	if _can_load_more(state):
		_controller.load_comments_async(str(_post.get("id", "")), true)


func _can_load_more(state: Dictionary) -> bool:
	var is_near_bottom := _v_scroll_bar.value + _v_scroll_bar.page
	var should_load := _v_scroll_bar.max_value - LOAD_MORE_THRESHOLD_PX
	var is_loaded := bool(state.get("loaded", false))
	var has_more := bool(state.get("has_more", false))
	var is_busy := bool(state.get("busy", false))
	var code := str(state.get("code", ""))
	return is_near_bottom >= should_load and is_loaded and has_more and not is_busy and code in ["", CODE_OK]
