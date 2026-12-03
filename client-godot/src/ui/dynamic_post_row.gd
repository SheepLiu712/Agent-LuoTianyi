extends Button
## 动态列表卡片：左侧未读色条、两行正文预览与底部评论数。

const UiMotion = preload("res://src/ui/ui_motion.gd")
const DesignTokens = preload("res://src/ui/design_tokens.gd")

const SOURCE_LABELS := {
	"citywalk": "城市漫步",
	"diary": "天依日记",
	"song_learned": "学会新歌",
	"system_notice": "系统通知",
	"user_post": "生活动态",
}
const SOURCE_FALLBACK := "动态"
const MIN_ROW_HEIGHT := 90.0

var _post: Dictionary = {}
var _avatar_texture: Texture2D
var _is_unread := false
var _comment_total := 0
var _is_dark := false

@onready var _avatar: TextureRect = %Avatar
@onready var _author: Label = %Author
@onready var _time: Label = %Time
@onready var _excerpt: Label = %Excerpt
@onready var _comment_count: Label = %CommentCount
@onready var _source_tag: Label = %Source
@onready var _unread_bar: Panel = %UnreadBar
@onready var _margin: MarginContainer = %Margin


func _ready() -> void:
	mouse_default_cursor_shape = Control.CURSOR_POINTING_HAND
	UiMotion.bind_tactile_press(self)
	_excerpt.resized.connect(_sync_height)
	if not _post.is_empty():
		_apply()
	apply_theme(_is_dark)


static func get_source_label(source_type: String) -> String:
	return str(SOURCE_LABELS.get(source_type, SOURCE_FALLBACK))


static func get_post_source_label(post: Dictionary) -> String:
	return get_source_label(str(post.get("source_type", "")))


func setup(post: Dictionary, avatar_texture: Texture2D) -> void:
	_post = post.duplicate()
	_avatar_texture = avatar_texture
	_comment_total = int(post.get("comment_count", _comment_total))
	if is_node_ready():
		_apply()


func set_avatar(texture: Texture2D) -> void:
	if _avatar_texture == texture:
		return
	_avatar_texture = texture
	if is_node_ready():
		_avatar.texture = _avatar_texture


func set_unread(is_unread: bool) -> void:
	if _is_unread == is_unread:
		return
	_is_unread = is_unread
	if is_node_ready():
		_sync_unread()


func set_comment_count(count: int) -> void:
	_comment_total = maxi(0, count)
	if is_node_ready():
		_comment_count.text = str(_comment_total)


func _apply() -> void:
	_avatar.texture = _avatar_texture
	_author.text = str(_post.get("author_name", ""))
	_time.text = _short_time(str(_post.get("created_at", "")))
	_time.tooltip_text = str(_post.get("created_at", ""))
	_excerpt.text = str(_post.get("content", "")).replace("\n", " ")
	_comment_count.text = str(_comment_total)
	_source_tag.text = get_post_source_label(_post)
	_sync_unread()
	_sync_height.call_deferred()


func _sync_unread() -> void:
	_unread_bar.visible = _is_unread
	var color: Color
	if _is_unread:
		color = DesignTokens.SETTINGS_INK_DARK if _is_dark else DesignTokens.SETTINGS_INK
	else:
		color = DesignTokens.CONTROL_INK_DARK if _is_dark else DesignTokens.CONTROL_INK
	_author.add_theme_color_override("font_color", color)


func apply_theme(dark: bool, palette: Dictionary = {}) -> void:
	_is_dark = dark
	if not is_node_ready():
		return
	var ink := DesignTokens.CONTROL_INK_DARK if dark else DesignTokens.CONTROL_INK
	var muted := DesignTokens.SETTINGS_MUTED_DARK if dark else DesignTokens.SETTINGS_MUTED
	var accent: Color = (
		palette.get("accent", DesignTokens.ACCENT)
		if dark
		else palette.get("deep", DesignTokens.ACCENT_DEEP)
	)
	_time.add_theme_color_override("font_color", muted)
	_excerpt.add_theme_color_override("font_color", ink)
	_comment_count.add_theme_color_override("font_color", muted)
	_source_tag.add_theme_color_override("font_color", muted)
	_unread_bar.modulate = accent
	_sync_unread()


func _sync_height() -> void:
	var target_height := maxf(MIN_ROW_HEIGHT, _margin.get_combined_minimum_size().y)
	if not is_equal_approx(custom_minimum_size.y, target_height):
		custom_minimum_size.y = target_height


static func _short_time(raw: String) -> String:
	if raw.length() >= 16:
		return raw.substr(5, 5)
	return raw
