extends PanelContainer
## 动态的一条评论：头像、作者（含作者徽标）、时间、正文与右侧回复入口。

const REPLY_MENTION_COLOR := Color("1278ad")
const DesignTokens = preload("res://src/ui/design_tokens.gd")
const COMMENT_CORNER_RADIUS := 6

@export var highlight_style: StyleBox

var _is_configured := false
var _avatar_texture: Texture2D
var _author_name := ""
var _body_text := ""
var _reply_to_name := ""
var _time_text := ""
var _tooltip := ""
var _allow_comment := false
var _is_post_author := false
var _reply_action := Callable()
var _normal_style: StyleBox
var _is_dark := false
var _is_highlighted := false
var _palette: Dictionary = {}

@onready var _avatar: TextureRect = %Avatar
@onready var _author: Label = %Author
@onready var _author_badge: PanelContainer = %AuthorBadge
@onready var _body: RichTextLabel = %Body
@onready var _time: Label = %Time
@onready var _reply: Button = %Reply


func _ready() -> void:
	_normal_style = get_theme_stylebox("panel")
	_reply.mouse_default_cursor_shape = Control.CURSOR_POINTING_HAND
	_reply.pressed.connect(_on_reply_pressed)
	if _is_configured:
		_apply()


static func _escape_bbcode(raw: String) -> String:
	return raw.replace("[", "[lb]")


func setup(
		avatar_texture: Texture2D,
		author: String,
		body: String,
		time_text: String,
		created_at: String,
		allow_comment: bool,
		reply_action: Callable,
		is_post_author: bool = false,
		reply_to_name: String = ""
) -> void:
	_avatar_texture = avatar_texture
	_author_name = author
	_body_text = body
	_time_text = time_text
	_tooltip = created_at
	_allow_comment = allow_comment
	_reply_action = reply_action
	_is_post_author = is_post_author
	_reply_to_name = reply_to_name
	_is_configured = true
	if is_node_ready():
		_apply()


func set_avatar(texture: Texture2D) -> void:
	if _avatar_texture == texture:
		return
	_avatar_texture = texture
	if is_node_ready():
		_avatar.texture = _avatar_texture


func set_allow_comment(is_allowed: bool) -> void:
	_allow_comment = is_allowed
	if is_node_ready():
		_reply.visible = _allow_comment


func set_highlighted(is_active: bool) -> void:
	if not is_node_ready():
		return
	_is_highlighted = is_active
	var style := _highlight_for_theme() if is_active else _normal_style
	if style != null:
		add_theme_stylebox_override("panel", style)


func apply_theme(dark: bool, palette: Dictionary = {}) -> void:
	_is_dark = dark
	if not palette.is_empty():
		_palette = palette
	if not is_node_ready():
		return
	var ink := DesignTokens.SETTINGS_INK_DARK if dark else DesignTokens.SETTINGS_INK
	var muted := DesignTokens.SETTINGS_MUTED_DARK if dark else DesignTokens.SETTINGS_MUTED
	var accent: Color = (
		_palette.get("accent", DesignTokens.ACCENT)
		if dark
		else _palette.get("deep", DesignTokens.ACCENT_DEEP)
	)
	var soft: Color = _palette.get("soft", DesignTokens.ACCENT_SOFT)
	var yellow: bool = not _is_dark and _palette.get("deep", DesignTokens.ACCENT_DEEP).is_equal_approx(Color("6e5c00"))
	_author.add_theme_color_override("font_color", ink)
	_time.add_theme_color_override("font_color", muted)
	_body.add_theme_color_override("default_color", ink)
	_reply.add_theme_color_override("font_color", accent)
	_reply.add_theme_color_override("font_hover_color", accent)
	_reply.add_theme_color_override("font_pressed_color", accent)
	var badge := _author_badge.get_theme_stylebox("panel").duplicate() as StyleBoxFlat
	if badge != null:
		badge.bg_color = Color(accent.r, accent.g, accent.b, 0.12) if dark else soft
		badge.border_color = (
			Color(0, 0, 0, 0) if dark
			else (_palette.get("deep", DesignTokens.ACCENT_DEEP) if yellow else Color(accent.r, accent.g, accent.b, 0.28))
		)
		badge.set_border_width_all(0 if dark else 1)
		_author_badge.add_theme_stylebox_override("panel", badge)
	var normal := _build_panel_style(Color(0, 0, 0, 0), Color(0, 0, 0, 0), 0)
	_normal_style = normal
	add_theme_stylebox_override("panel", _highlight_for_theme() if _is_highlighted else normal)


func _highlight_for_theme() -> StyleBoxFlat:
	var accent: Color = (
		_palette.get("accent", DesignTokens.ACCENT)
		if _is_dark
		else _palette.get("deep", DesignTokens.ACCENT_DEEP)
	)
	var soft: Color = _palette.get("soft", DesignTokens.ACCENT_SOFT)
	var yellow: bool = not _is_dark and _palette.get("deep", DesignTokens.ACCENT_DEEP).is_equal_approx(Color("6e5c00"))
	return _build_panel_style(
		Color(accent.r, accent.g, accent.b, 0.10) if _is_dark else soft,
		Color(0, 0, 0, 0) if _is_dark else (
			_palette.get("deep", DesignTokens.ACCENT_DEEP)
			if yellow
			else Color(accent.r, accent.g, accent.b, 0.28)
		),
		0 if _is_dark else 1
	)


func _build_panel_style(background: Color, border: Color, border_width: int) -> StyleBoxFlat:
	var box := StyleBoxFlat.new()
	box.bg_color = background
	box.border_color = border
	box.set_border_width_all(border_width)
	box.set_corner_radius_all(COMMENT_CORNER_RADIUS)
	if _normal_style != null:
		box.content_margin_left = _normal_style.get_content_margin(SIDE_LEFT)
		box.content_margin_top = _normal_style.get_content_margin(SIDE_TOP)
		box.content_margin_right = _normal_style.get_content_margin(SIDE_RIGHT)
		box.content_margin_bottom = _normal_style.get_content_margin(SIDE_BOTTOM)
	return box


func _mention_color() -> Color:
	if _palette.is_empty():
		return REPLY_MENTION_COLOR
	return (
		_palette.get("accent", REPLY_MENTION_COLOR)
		if _is_dark
		else _palette.get("deep", REPLY_MENTION_COLOR)
	)


func _apply() -> void:
	_avatar.texture = _avatar_texture
	_author.text = _author_name
	_author_badge.visible = _is_post_author
	if _reply_to_name.is_empty():
		_body.text = _escape_bbcode(_body_text)
	else:
		_body.text = "[color=#%s]@%s[/color] %s" % [
			_mention_color().to_html(false),
			_escape_bbcode(_reply_to_name),
			_escape_bbcode(_body_text),
		]
	_time.text = _time_text
	_time.tooltip_text = _tooltip
	_reply.visible = _allow_comment


func _on_reply_pressed() -> void:
	if _reply_action.is_valid():
		_reply_action.call()
