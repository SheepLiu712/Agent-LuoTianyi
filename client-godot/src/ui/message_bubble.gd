extends VBoxContainer
signal audio_action_requested(action: String)
signal image_opened(texture: Texture2D)
signal image_action_requested(action: String)
signal delivery_action_requested(action: String)
const USER_ICON := preload("res://assets/ui/user_icon.png")
const CHAT_AGENT_ICON := preload("res://assets/ui/tianyi_icon.png")
const AUDIO_ROW_SCENE = preload("res://scenes/ui/chat/message_audio.tscn")
const ToastOverlay = preload("res://src/ui/toast_overlay.gd")
const UiMotion = preload("res://src/ui/ui_motion.gd")
const IMAGE_PREVIEW_MAX := 250.0
## 新状态机不再产生 uncertain；failed 必须保留可见并提供重试/删除。
const HIDDEN_STATUSES: Array[String] = []
const USER_AUDIO_UNAVAILABLE_TEXT := "语音暂不可用，可重试。"
## 用户语音加载失败的提示；没有列出的错误码统一提示"语音加载失败，可重试。"。
const USER_AUDIO_ERROR_TEXT := {
	"TTS_PLAYING": "回复语音播放中，稍后再试。",
	"NOT_FOUND": USER_AUDIO_UNAVAILABLE_TEXT,
	"MEDIA_UNAVAILABLE": USER_AUDIO_UNAVAILABLE_TEXT,
	"HISTORY_EPOCH_MISMATCH": "聊天记录已更新，请重试。",
	"HISTORY_NOT_READY": "聊天记录还在同步，请稍后再试。",
	"AUTH_REJECTED": "登录状态失效，请重新登录。",
	"NOT_LOGGED_IN": "登录状态失效，请重新登录。",
	"TIMEOUT": "下载超时，可重试。",
	"AAC_DECODER_UNAVAILABLE": "当前版本不支持该语音格式。",
	"NETWORK_ERROR": "网络异常，可重试。",
}
@export var own_style: StyleBoxFlat
@onready var _row: HBoxContainer = %Row
@onready var _time_marker: CenterContainer = %TimeMarker
@onready var _time_panel: PanelContainer = %TimePanel
@onready var _time_text: Label = %TimeText
@onready var _system_label: Label = %System
@onready var _avatar: TextureRect = %Avatar
@onready var _body: Control = %Body
@onready var _column: VBoxContainer = %MessageColumn
@onready var _bubble: PanelContainer = %Bubble
@onready var _text: RichTextLabel = %Text
@onready var _history_picture: TextureRect = %HistoryPicture
@onready var _image_button: Button = %ImageButton
@onready var _picture: TextureRect = %Picture
@onready var _caption: Label = %Caption
@onready var _failure_actions: HBoxContainer = %FailureActions
@onready var _retry_button: Button = %RetryButton
@onready var _delete_button: Button = %DeleteButton
@onready var _user_audio_row: HBoxContainer = %UserAudioRow
@onready var _user_audio_play: Button = %UserAudioPlay
@onready var _user_audio_time: Label = %UserAudioTime
@onready var _user_audio_error: Label = %UserAudioError
var _audio
var _own := false
var _system_message := false
var _is_image := false
var _image_status := "idle"
var _user_audio_media: Dictionary = {}
var _user_audio_state: Dictionary = {}
var _layout_pending := false
var _original_size := Vector2i.ZERO
var _ui_style: RefCounted
var _other_style: StyleBoxFlat
var _styled_panel: StyleBoxFlat
var _time_style: StyleBoxFlat
var _user_avatar: Texture2D
var _agent_avatar: Texture2D
var _applied_font_family := ""
var _applied_font_size := -1
var _applied_ui_style_name := ""
var _applied_thumb_max := -1.0
var _layout_padding := -1.0
var _layout_font: Font = null
var _layout_font_size := -1

## 自定义头像只影响自己的气泡；没有上传时仍回落到占位图。
func set_user_avatar(texture: Texture2D) -> void:
	_user_avatar = texture
	if is_node_ready() and _own:
		_avatar.texture = _avatar_texture()

## 天依头像来自远端快照；缺失时继续使用仓库自带的聊天头像。
func set_agent_avatar(texture: Texture2D) -> void:
	_agent_avatar = texture
	if is_node_ready() and not _own:
		_avatar.texture = _avatar_texture()

func _avatar_texture() -> Texture2D:
	if not _own:
		return _agent_avatar if _agent_avatar != null else CHAT_AGENT_ICON
	return _user_avatar if _user_avatar != null else USER_ICON

func set_ui_style(style: RefCounted) -> void:
	if _ui_style != null and _ui_style.style_changed.is_connected(_apply_ui_style):
		_ui_style.style_changed.disconnect(_apply_ui_style)
	_ui_style = style
	_ui_style.style_changed.connect(_apply_ui_style)
	if is_node_ready(): _apply_ui_style()
	if _audio != null: _audio.set_ui_style(style)

func _apply_ui_style() -> void:
	if _ui_style != null and _time_style != null:
		_time_style.bg_color = _ui_style.time_chip_color(_chip_base_color())
	if _ui_style == null or _styled_panel == null:
		return
	var needs_layout := false
	var next_style_name := str(_ui_style.ui_style)
	if next_style_name != _applied_ui_style_name:
		_applied_ui_style_name = next_style_name
		needs_layout = true
	var next_thumb_max := float(_ui_style.get_image_thumb_max()) if _ui_style.has_method("get_image_thumb_max") else IMAGE_PREVIEW_MAX
	if not is_equal_approx(next_thumb_max, _applied_thumb_max):
		_applied_thumb_max = next_thumb_max
		if _is_image or _picture.visible:
			needs_layout = true
	_ui_style.apply_bubble_style(_styled_panel)
	_styled_panel.bg_color = _ui_style.bubble_color(_own, _bubble_base_color())
	if _apply_personalization_typography():
		needs_layout = true
	if needs_layout:
		_queue_layout()


func _apply_personalization_typography() -> bool:
	if _ui_style == null or not is_node_ready():
		return false
	_apply_dark_text_colors(_ui_style.has_method("is_dark") and _ui_style.is_dark())
	var size_changed := _apply_bubble_font_size()
	var family_changed := _apply_bubble_font_family()
	return size_changed or family_changed


func _apply_dark_text_colors(dark: bool) -> void:
	if dark:
		_text.add_theme_color_override("default_color", Color.WHITE if _own else Color("e3edf3"))
		_time_text.add_theme_color_override("font_color", Color("9fb2bf"))
	else:
		_text.remove_theme_color_override("default_color")
		_time_text.remove_theme_color_override("font_color")


func _apply_bubble_font_size() -> bool:
	if _is_image or not _ui_style.has_method("get_chat_font_size"):
		return false
	var fs := int(_ui_style.get_chat_font_size())
	if fs == _applied_font_size:
		return false
	_applied_font_size = fs
	if fs == 13 or fs == 16:
		_text.add_theme_font_size_override("normal_font_size", fs)
	else:
		_text.remove_theme_font_size_override("normal_font_size")
	return true


func _apply_bubble_font_family() -> bool:
	if not _ui_style.has_method("get_font_family"):
		return false
	var family := str(_ui_style.get_font_family())
	if family == _applied_font_family:
		return false
	_applied_font_family = family
	var font := preload("res://src/ui/appearance_preview.gd")._font_for_family(family)
	if font != null:
		_text.add_theme_font_override("normal_font", font)
	else:
		_text.remove_theme_font_override("normal_font")
	return true

## 扁平模式的底色来自共享主题，脚本只负责清透模式的替换。
func _bubble_base_color() -> Color:
	var style := _own_panel_style() if _own else _other_style
	return style.bg_color if style != null else Color.WHITE

func _chip_base_color() -> Color:
	var style := get_theme_stylebox("panel", "MessageTimeChip") as StyleBoxFlat
	return style.bg_color if style != null else Color.WHITE

func _ready() -> void:
	_time_style = _time_panel.get_theme_stylebox("panel").duplicate() as StyleBoxFlat
	_time_panel.add_theme_stylebox_override("panel", _time_style)
	_other_style = _bubble.get_theme_stylebox("panel") as StyleBoxFlat
	_image_button.pressed.connect(func(): image_action_requested.emit("retry" if _image_status == "error" else "preview"))
	# 两个图片入口都用同一套激活信号：鼠标点击与键盘 Enter/Space 行为一致。
	_history_picture.activated.connect(func(): image_action_requested.emit("preview"))
	_picture.activated.connect(func():
		if _picture.texture != null: image_opened.emit(_picture.texture))
	_retry_button.pressed.connect(func(): delivery_action_requested.emit("retry"))
	_delete_button.pressed.connect(func(): delivery_action_requested.emit("delete"))
	_user_audio_play.pressed.connect(_user_audio_pressed)
	UiMotion.bind_interactive_cursors(self)
	resized.connect(_queue_layout)
	_text.theme_changed.connect(_on_theme_changed)
	_bubble.theme_changed.connect(_on_theme_changed)
	_column.minimum_size_changed.connect(_sync_height)
	_queue_layout()

## 场景不再自带一份气泡底板：共享主题是唯一来源，本导出只在确有局部覆盖时生效。
func _own_panel_style() -> StyleBoxFlat:
	if own_style != null:
		return own_style
	return get_theme_stylebox("panel", "MessageBubbleOwn") as StyleBoxFlat

func configure(message: Dictionary, image_texture: Texture2D = null) -> void:
	_system_message = message.role == "system"
	if _system_message:
		_avatar.hide()
		_body.hide()
		_system_label.text = message.text
		_system_label.show()
		return
	_own = message.role == "user"
	_is_image = message.get("type") == "image"
	_row.alignment = BoxContainer.ALIGNMENT_END if _own else BoxContainer.ALIGNMENT_BEGIN
	_avatar.texture = _avatar_texture()
	if _own:
		_row.move_child(_avatar,_row.get_child_count()-1)
	_styled_panel = (_own_panel_style() if _own else _other_style).duplicate() as StyleBoxFlat
	_bubble.add_theme_stylebox_override("panel", _styled_panel)
	_apply_ui_style()
	if _is_image:
		_history_picture.show()
		_image_button.show()
		%Content.move_child(_text, %Content.get_child_count() - 1)
		_text.add_theme_font_size_override("normal_font_size", 12)
	if image_texture != null:
		_picture.texture = image_texture
		_original_size = Vector2i(image_texture.get_size())
		_picture.show()
	_sync_user_audio_media(message)
	update_message(message)

func _on_theme_changed() -> void:
	if _system_message or not is_node_ready():
		return
	var padding := _bubble.get_theme_stylebox("panel").get_minimum_size().x
	var font := _text.get_theme_font("normal_font")
	var font_size := _text.get_theme_font_size("normal_font_size")
	if not is_equal_approx(padding, _layout_padding) or font != _layout_font or font_size != _layout_font_size:
		_queue_layout()


func _resize_bubble() -> void:
	_layout_pending = false
	if _system_message: return
	var maximum := maxf(1, minf(size.x * .9, size.x - _avatar.get_combined_minimum_size().x - _row.get_theme_constant("separation")))
	var padding := _bubble.get_theme_stylebox("panel").get_minimum_size().x
	var font := _text.get_theme_font("normal_font")
	var font_size := _text.get_theme_font_size("normal_font_size")
	_layout_padding = padding
	_layout_font = font
	_layout_font_size = font_size
	var natural := font.get_multiline_string_size(_text.text, HORIZONTAL_ALIGNMENT_LEFT, -1, font_size).x
	var has_picture := _is_image or _picture.visible
	var width := minf(maximum, ceilf(natural + padding))
	if has_picture and _original_size.x > 0 and _original_size.y > 0:
		var preview_size := _fixed_preview_size()
		var available := maxf(1.0, maximum - padding)
		if preview_size.x > available:
			preview_size *= available / preview_size.x
		_apply_preview_size(preview_size)
		width = minf(maximum,maxf(width,preview_size.x+padding))
	_text.visible = not _text.text.is_empty()
	_bubble.visible = _text.visible or has_picture
	_bubble.size_flags_horizontal = Control.SIZE_SHRINK_END if _own else Control.SIZE_SHRINK_BEGIN
	_bubble.custom_minimum_size.x = width
	_sync_height()

## 缩略图尺寸只由原图决定：严格限制在配置的上限（默认 250×250）内，小图保持原像素且永不放大。
func _fixed_preview_size() -> Vector2:
	if _original_size.x <= 0 or _original_size.y <= 0:
		return Vector2.ZERO
	var max_edge := IMAGE_PREVIEW_MAX
	if _ui_style != null and _ui_style.has_method("get_image_thumb_max"):
		max_edge = maxf(64.0, float(_ui_style.get_image_thumb_max()))
	var scale := minf(1.0, minf(
		max_edge / float(_original_size.x),
		max_edge / float(_original_size.y)))
	return Vector2(_original_size) * scale

func _apply_preview_size(value: Vector2) -> void:
	_history_picture.custom_minimum_size = value
	_picture.custom_minimum_size = value

func _queue_layout() -> void:
	if not is_node_ready() or _layout_pending: return
	_layout_pending = true
	_resize_bubble.call_deferred()

func _sync_height() -> void:
	# 外层只贡献高度，不继承子节点最小宽度，长消息才能在窄视口里收缩。
	_body.custom_minimum_size.y = _column.get_combined_minimum_size().y
	_column.offset_bottom = _body.custom_minimum_size.y

func update_message(message: Dictionary) -> void:
	visible = not HIDDEN_STATUSES.has(str(message.get("status", "")))
	if not visible:
		_caption.text = ""
		_caption.hide()
		_failure_actions.hide()
		return
	if not _system_message and _text.text != message.text:
		_text.text = message.text
		_queue_layout()
	if not _system_message:
		_sync_user_audio_media(message)
	var failed: bool = _own and str(message.get("status", "")) == "failed"
	_caption.text = _failure_text(message) if failed else ""
	_caption.visible = failed
	_failure_actions.visible = failed
	if failed:
		_caption.add_theme_color_override("font_color", get_theme_color("delivery_failed", "MessageBubble"))


## 失败提示必须区分「未发送」和「可能已发送」，后者不能诱导用户重复发送。
static func _failure_text(message: Dictionary) -> String:
	match str(message.get("code", "")):
		"DELIVERY_UNCERTAIN":
			return "发送结果未确认，可能已送达"
		"CACHE_WRITE_FAILED":
			return "本地保存失败，重启后可能丢失"
		"SEND_EXPIRED":
			return "排队超时，未发送"
		_:
			return "发送失败"

func set_time_marker(text: String) -> void:
	_time_text.text = text
	_time_marker.visible = not text.is_empty()

func set_audio_state(state: Dictionary) -> void:
	if _system_message:
		return
	if _audio == null and (state.available or not state.code.is_empty()):
		_audio = AUDIO_ROW_SCENE.instantiate()
		if _ui_style != null: _audio.set_ui_style(_ui_style)
		_column.add_child(_audio)
		_audio.action.connect(func(value): audio_action_requested.emit(value))
	if _audio != null:
		_audio.update_state(state)


## 历史 media 只提供时长与可用性；播放状态由会话层推送，二者合并渲染。
func set_user_audio_state(state: Dictionary) -> void:
	if _system_message or state.is_empty():
		return
	_user_audio_state = state.duplicate(true)
	_render_user_audio()


func user_audio_state() -> Dictionary:
	return _user_audio_state.duplicate(true)


static func format_duration_ms(duration_ms: int) -> String:
	if duration_ms <= 0:
		return ""
	var total := int(round(float(duration_ms) / 1000.0))
	var minutes := int(total / 60.0)
	return "%d:%02d" % [minutes, total - minutes * 60]


func _sync_user_audio_media(message: Dictionary) -> void:
	var media := _find_media(message.get("media", []), "user_audio")
	if _same_media(media, _user_audio_media):
		if not media.is_empty() and _user_audio_state.is_empty():
			_render_user_audio()
		return
	_user_audio_media = media
	# 已有播放/加载状态时不回退到历史默认值。
	if _user_audio_state.is_empty() or str(_user_audio_state.get("status", "idle")) == "idle":
		_user_audio_state = {}
	_render_user_audio()


static func _same_media(left: Dictionary, right: Dictionary) -> bool:
	if left.is_empty() or right.is_empty():
		return left.is_empty() and right.is_empty()
	return str(left.get("purpose", "")) == str(right.get("purpose", "")) \
		and bool(left.get("available", false)) == bool(right.get("available", false)) \
		and int(left.get("duration_ms", 0)) == int(right.get("duration_ms", 0)) \
		and str(left.get("mime_type", "")) == str(right.get("mime_type", ""))


func _find_media(media: Variant, purpose: String) -> Dictionary:
	if not media is Array:
		return {}
	for medium in media:
		if medium is Dictionary and str(medium.get("purpose", "")) == purpose:
			return medium.duplicate(true)
	return {}


func _render_user_audio() -> void:
	var available_media := not _user_audio_media.is_empty()
	var state := _user_audio_state
	var show := available_media or not state.is_empty()
	_user_audio_row.visible = show
	_user_audio_row.alignment = BoxContainer.ALIGNMENT_END if _own else BoxContainer.ALIGNMENT_BEGIN
	if not show:
		return
	var status := str(state.get("status", "idle"))
	var code := str(state.get("code", ""))
	var available := bool(state.get("available", _user_audio_media.get("available", true)))
	var duration_ms := int(state.get("duration_ms", _user_audio_media.get("duration_ms", 0)))
	var duration := format_duration_ms(duration_ms)
	var position := float(state.get("position", 0.0))
	_user_audio_play.disabled = status == "loading"
	_user_audio_play.text = {
		"loading": "加载中…",
		"playing": "停止",
	}.get(status, "重试" if code != "" or not available else "播放")
	if status == "playing" and duration_ms > 0:
		_user_audio_time.text = "%s / %s" % [format_duration_ms(int(position * 1000.0)), duration]
	else:
		_user_audio_time.text = duration
	_user_audio_error.text = _user_audio_message(code, available)
	_user_audio_error.visible = not _user_audio_error.text.is_empty()
	_user_audio_play.tooltip_text = "点击播放这条用户语音" if status != "playing" else "停止播放"
	_queue_layout()


static func _user_audio_message(code: String, available: bool) -> String:
	if code.is_empty():
		return "" if available else USER_AUDIO_UNAVAILABLE_TEXT
	return str(USER_AUDIO_ERROR_TEXT.get(code, "语音加载失败，可重试。"))


func _user_audio_pressed() -> void:
	var status := str(_user_audio_state.get("status", "idle"))
	if status == "loading":
		return
	if status == "playing":
		audio_action_requested.emit("user_stop")
		return
	var code := str(_user_audio_state.get("code", ""))
	var available := bool(_user_audio_state.get("available", _user_audio_media.get("available", true)))
	audio_action_requested.emit("user_retry" if code != "" or not available else "user_play")

func set_image_state(state: Dictionary) -> void:
	if not _is_image:
		return
	var next_size := _resolved_original_size(state)
	if _image_state_unchanged(state,next_size):
		return
	_apply_image_state(state,next_size)

func _resolved_original_size(state: Dictionary) -> Vector2i:
	var size: Vector2i = state.get("original_size",Vector2i.ZERO)
	if size == Vector2i.ZERO and state.texture != null:
		size = Vector2i(state.texture.get_size())
	return size

## 可见集合每次变化都会重放同一状态；没有实际变化时不再触发一次重排。
func _image_state_unchanged(state: Dictionary, next_size: Vector2i) -> bool:
	return _image_status == state.status and _history_picture.texture == state.texture and _original_size == next_size

func _apply_image_state(state: Dictionary, next_size: Vector2i) -> void:
	var previous_status := _image_status
	_image_status = state.status
	_history_picture.texture = state.texture
	_original_size = next_size
	_history_picture.visible = state.status == "ready"
	_image_button.visible = state.status != "ready"
	_image_button.disabled = state.status in ["idle","loading"]
	_image_button.text = {"idle":"加载图片…","loading":"正在下载图片…","ready":"打开原图","error":"重试"}.get(state.status,"")
	if state.status == "error" and previous_status != "error":
		ToastOverlay.present_in(self, "图片未加载，可点击重试。", "warning", 2.5, _ui_style)
	if state.status == "ready":
		var preview_size := _fixed_preview_size()
		if preview_size != Vector2.ZERO:
			_apply_preview_size(preview_size)
	_queue_layout()
