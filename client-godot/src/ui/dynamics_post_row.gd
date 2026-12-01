extends Button
## 动态列表卡片：左侧未读色条、两行正文预览与底部评论数。
const UiMotion = preload("res://src/ui/ui_motion.gd")
const SOURCE_LABELS := {
	"citywalk": "城市漫步",
	"diary": "天依日记",
	"song_learned": "学会新歌",
	"system_notice": "系统通知",
	"user_post": "生活动态",
}
const SOURCE_FALLBACK := "动态"

@onready var _avatar: TextureRect = %Avatar
@onready var _author: Label = %Author
@onready var _time: Label = %Time
@onready var _excerpt: Label = %Excerpt
@onready var _comment_count: Label = %CommentCount
@onready var _unread_bar: Panel = %UnreadBar
var _post: Dictionary = {}
var _avatar_texture: Texture2D
var _unread := false
var _comments := 0
var _source_tag: Label


## 来源类型到中文标签的唯一映射；未知或空值统一回退「动态」。
static func source_label(source_type: String) -> String:
	return str(SOURCE_LABELS.get(source_type, SOURCE_FALLBACK))


static func post_source_label(post: Dictionary) -> String:
	return source_label(str(post.get("source_type", "")))


func setup(post: Dictionary, avatar_texture: Texture2D) -> void:
	_post = post
	_avatar_texture = avatar_texture
	_comments = int(post.get("comment_count", _comments))
	if is_node_ready(): _apply()


func set_avatar(texture: Texture2D) -> void:
	if _avatar_texture == texture:
		return
	_avatar_texture = texture
	if is_node_ready(): _avatar.texture = _avatar_texture


func set_unread(unread: bool) -> void:
	if _unread == unread:
		return
	_unread = unread
	if is_node_ready():
		_sync_unread()


func set_comment_count(count: int) -> void:
	_comments = maxi(0, count)
	if is_node_ready():
		_comment_count.text = str(_comments)


func _ready() -> void:
	mouse_default_cursor_shape = Control.CURSOR_POINTING_HAND
	UiMotion.bind_tactile_press(self)
	_excerpt.resized.connect(_sync_height)
	if _post.is_empty(): return
	_apply()


func _apply() -> void:
	_avatar.texture = _avatar_texture
	_author.text = str(_post.get("author_name", ""))
	_time.text = _short_time(str(_post.get("created_at", "")))
	_time.tooltip_text = str(_post.get("created_at", ""))
	_excerpt.text = str(_post.get("content", "")).replace("\n", " ")
	_comment_count.text = str(_comments)
	var tag := _ensure_source_tag()
	if tag != null:
		tag.text = post_source_label(_post)
	_sync_unread()
	_sync_height.call_deferred()


func _sync_unread() -> void:
	_unread_bar.visible = _unread
	_author.add_theme_color_override("font_color", Color("0e2a3b") if _unread else Color("3f5563"))


func _ensure_source_tag() -> Label:
	if _source_tag != null:
		return _source_tag
	var meta: HBoxContainer = get_node_or_null("Margin/Column/MetaWrap/MetaRow")
	if meta == null:
		return null
	_source_tag = Label.new()
	_source_tag.name = "Source"
	_source_tag.mouse_filter = Control.MOUSE_FILTER_IGNORE
	_source_tag.add_theme_font_size_override("font_size", 11)
	_source_tag.add_theme_color_override("font_color", Color("3f5563"))
	meta.add_child(_source_tag)
	return _source_tag


func _sync_height() -> void:
	var margin := get_node_or_null("Margin") as Control
	if margin != null:
		custom_minimum_size.y = maxf(76.0, margin.get_combined_minimum_size().y)


static func _short_time(raw: String) -> String:
	if raw.length() >= 16:
		return raw.substr(5, 5)
	return raw
