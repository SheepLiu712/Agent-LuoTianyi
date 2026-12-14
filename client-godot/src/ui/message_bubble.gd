extends VBoxContainer
## 单条消息单元：正文、图片、双方语音、时间条与投递失败操作。

signal avatar_edit_requested
signal audio_action_requested(action: String)
signal image_opened(texture: Texture2D)
signal image_action_requested(action: String)
signal delivery_action_requested(action: String)

const USER_ICON := preload("res://assets/ui/user_icon.png")
const CHAT_AGENT_ICON := preload("res://assets/ui/tianyi_icon.png")
const AUDIO_ROW_SCENE = preload("res://scenes/ui/chat/message_audio.tscn")
const ImageEntry = preload("res://src/ui/image_entry.gd")
const ImageSource = preload("res://src/storage/history_image_source.gd")
const MessageDelivery = preload("res://src/session/message_delivery.gd")
const MessageAudio = preload("res://src/ui/message_audio.gd")
const UiStyleController = preload("res://src/application/ui_style_controller.gd")
const AppearanceTheme = preload("res://src/ui/appearance_theme.gd")
const ToastOverlay = preload("res://src/ui/toast_overlay.gd")
const UiMotion = preload("res://src/ui/ui_motion.gd")
const AppearancePreview = preload("res://src/ui/appearance_preview.gd")
const IMAGE_PREVIEW_MAX := 250.0
const MIN_IMAGE_PREVIEW_MAX := 64.0
const MAX_BUBBLE_WIDTH_RATIO := 0.9
const IMAGE_CAPTION_FONT_SIZE := 12
const DEFAULT_CHAT_FONT_SIZE := 14
const MILLISECONDS_PER_SECOND := 1000.0
const SECONDS_PER_MINUTE := 60
const ACTION_IMAGE_PREVIEW := "preview"
const ACTION_RETRY := "retry"
const ACTION_DELETE := "delete"
const ACTION_USER_PLAY := "user_play"
const ACTION_USER_RETRY := "user_retry"
const ACTION_USER_STOP := "user_stop"
const USER_AUDIO_IDLE := "idle"
const USER_AUDIO_LOADING := "loading"
const USER_AUDIO_PLAYING := "playing"
const USER_AUDIO_UNAVAILABLE_TEXT := "语音暂不可用，可重试。"
# 用户语音加载失败的提示；没有列出的错误码统一提示"语音加载失败，可重试。"。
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

var _audio: MessageAudio
var _is_own := false
var _is_system_message := false
var _is_image := false
var _image_status := ImageSource.STATUS_IDLE
var _user_audio_media: Dictionary = {}
var _user_audio_state: Dictionary = {}
var _is_layout_pending := false
var _original_size := Vector2i.ZERO
var _ui_style: UiStyleController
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
@onready var _content: VBoxContainer = %Content
@onready var _history_picture: ImageEntry = %HistoryPicture
@onready var _image_button: Button = %ImageButton
@onready var _picture: ImageEntry = %Picture
@onready var _caption: Label = %Caption
@onready var _failure_actions: HBoxContainer = %FailureActions
@onready var _retry_button: Button = %RetryButton
@onready var _delete_button: Button = %DeleteButton
@onready var _user_audio_row: HBoxContainer = %UserAudioRow
@onready var _user_audio_play: Button = %UserAudioPlay
@onready var _user_audio_time: Label = %UserAudioTime
@onready var _user_audio_error: Label = %UserAudioError


func _enter_tree() -> void:
	_connect_style()


func _on_avatar_input(event: InputEvent) -> void:
	if _is_own and event is InputEventMouseButton and event.button_index == MOUSE_BUTTON_LEFT and event.pressed:
		_avatar.accept_event()
		avatar_edit_requested.emit()


func _ready() -> void:
	_avatar.gui_input.connect(_on_avatar_input)
	var time_panel_style := _time_panel.get_theme_stylebox("panel") as StyleBoxFlat
	if time_panel_style != null:
		_time_style = time_panel_style.duplicate() as StyleBoxFlat
		_time_panel.add_theme_stylebox_override("panel", _time_style)
	_other_style = _bubble.get_theme_stylebox("panel") as StyleBoxFlat
	_image_button.pressed.connect(_on_image_button_pressed)
	_history_picture.activated.connect(_on_history_picture_activated)
	_picture.activated.connect(_on_picture_activated)
	_retry_button.pressed.connect(_on_retry_button_pressed)
	_delete_button.pressed.connect(_on_delete_button_pressed)
	_user_audio_play.pressed.connect(_on_user_audio_play_pressed)
	UiMotion.bind_interactive_cursors(self)
	resized.connect(_queue_layout)
	_text.theme_changed.connect(_on_theme_changed)
	_bubble.theme_changed.connect(_on_theme_changed)
	_column.minimum_size_changed.connect(_sync_height)
	_apply_ui_style()
	_queue_layout()


func _exit_tree() -> void:
	_disconnect_style()
	_is_layout_pending = false


# 失败提示必须区分「未发送」和「可能已发送」，后者不能诱导用户重复发送。
static func _failure_text(message: Dictionary) -> String:
	match str(message.get("code", "")):
		MessageDelivery.CODE_DELIVERY_UNCERTAIN:
			return "发送结果未确认，可能已送达"
		MessageDelivery.CODE_CACHE_WRITE_FAILED:
			return "本地保存失败，重启后可能丢失"
		MessageDelivery.CODE_SEND_EXPIRED:
			return "排队超时，未发送"
		_:
			return "发送失败"


static func format_duration_ms(duration_ms: int) -> String:
	if duration_ms <= 0:
		return ""
	var total := roundi(float(duration_ms) / MILLISECONDS_PER_SECOND)
	var minutes := floori(float(total) / SECONDS_PER_MINUTE)
	return "%d:%02d" % [minutes, total - minutes * SECONDS_PER_MINUTE]


static func _same_media(left: Dictionary, right: Dictionary) -> bool:
	if left.is_empty() or right.is_empty():
		return left.is_empty() and right.is_empty()
	return (
		str(left.get("purpose", "")) == str(right.get("purpose", ""))
		and bool(left.get("available", false)) == bool(right.get("available", false))
		and int(left.get("duration_ms", 0)) == int(right.get("duration_ms", 0))
		and str(left.get("mime_type", "")) == str(right.get("mime_type", ""))
	)


static func _user_audio_message(code: String, is_available: bool) -> String:
	if code.is_empty():
		return "" if is_available else USER_AUDIO_UNAVAILABLE_TEXT
	return str(USER_AUDIO_ERROR_TEXT.get(code, "语音加载失败，可重试。"))


## 自定义头像只影响自己的气泡；没有上传时仍回落到占位图。
func set_user_avatar(texture: Texture2D) -> void:
	_user_avatar = texture
	if is_node_ready() and _is_own:
		_avatar.texture = _avatar_texture()


## 天依头像来自远端快照；缺失时继续使用仓库自带的聊天头像。
func set_agent_avatar(texture: Texture2D) -> void:
	_agent_avatar = texture
	if is_node_ready() and not _is_own:
		_avatar.texture = _avatar_texture()


func set_ui_style(style: UiStyleController) -> void:
	_disconnect_style()
	_ui_style = style
	_connect_style()
	if is_node_ready():
		_apply_ui_style()
	if _audio != null:
		_audio.set_ui_style(style)


func configure(message: Dictionary, image_texture: Texture2D = null) -> void:
	_is_system_message = str(message.get("role", "")) == "system"
	_avatar.visible = not _is_system_message
	_body.visible = not _is_system_message
	_system_label.visible = _is_system_message
	if _is_system_message:
		_system_label.text = str(message.get("text", ""))
		return
	_is_own = str(message.get("role", "")) == "user"
	_avatar.mouse_filter = Control.MOUSE_FILTER_STOP if _is_own else Control.MOUSE_FILTER_IGNORE
	_avatar.mouse_default_cursor_shape = Control.CURSOR_POINTING_HAND if _is_own else Control.CURSOR_ARROW
	_avatar.tooltip_text = "编辑我的头像" if _is_own else ""
	_is_image = str(message.get("type", "")) == "image"
	_row.alignment = BoxContainer.ALIGNMENT_END if _is_own else BoxContainer.ALIGNMENT_BEGIN
	_avatar.texture = _avatar_texture()
	_row.move_child(_avatar, _row.get_child_count() - 1 if _is_own else 1)
	var panel_style := _own_panel_style() if _is_own else _other_style
	if panel_style != null:
		_styled_panel = panel_style.duplicate() as StyleBoxFlat
		_bubble.add_theme_stylebox_override("panel", _styled_panel)
	else:
		_styled_panel = null
		_bubble.remove_theme_stylebox_override("panel")
	_history_picture.visible = _is_image
	_image_button.visible = _is_image
	_content.move_child(_text, _content.get_child_count() - 1 if _is_image else 0)
	_picture.texture = image_texture
	_picture.visible = image_texture != null
	_original_size = Vector2i(image_texture.get_size()) if image_texture != null else Vector2i.ZERO
	_apply_ui_style()
	if _is_image and image_texture == null:
		_apply_image_state(ImageSource.STATUS_IDLE, null, Vector2i.ZERO)
	elif image_texture != null:
		_history_picture.hide()
		_image_button.hide()
	update_message(message)


func update_message(message: Dictionary) -> void:
	var text := str(message.get("text", ""))
	if _is_system_message:
		_system_label.text = text
		return
	if _text.text != text:
		_text.text = text
		_queue_layout()
	_sync_user_audio_media(message)
	update_delivery(message)


func update_delivery(message: Dictionary) -> void:
	if _is_system_message:
		return
	var has_failed := _is_own and str(message.get("status", "")) == MessageDelivery.STATUS_FAILED
	_caption.text = _failure_text(message) if has_failed else ""
	_caption.visible = has_failed
	_failure_actions.visible = has_failed
	if has_failed:
		_caption.add_theme_color_override("font_color", get_theme_color("delivery_failed", "MessageBubble"))


func set_time_marker(text: String) -> void:
	_time_text.text = text
	_time_marker.visible = not text.is_empty()


func set_audio_state(state: Dictionary) -> void:
	if _is_system_message:
		return
	if _audio == null and (bool(state.get("available", false)) or not str(state.get("code", "")).is_empty()):
		_audio = AUDIO_ROW_SCENE.instantiate() as MessageAudio
		if _ui_style != null:
			_audio.set_ui_style(_ui_style)
		_column.add_child(_audio)
		_audio.action_requested.connect(func(action_id: String) -> void: audio_action_requested.emit(action_id))
	if _audio != null:
		_audio.update_state(state)


## 历史 media 只提供时长与可用性；播放状态由会话层推送，二者合并渲染。
func set_user_audio_state(state: Dictionary) -> void:
	if _is_system_message or state.is_empty():
		return
	_user_audio_state = state.duplicate(true)
	_render_user_audio()


func set_image_state(state: Dictionary) -> void:
	if not _is_image:
		return
	var status := str(state.get(ImageSource.KEY_STATUS, ImageSource.STATUS_IDLE))
	var raw_texture: Variant = state.get(ImageSource.KEY_TEXTURE)
	var texture: Texture2D = raw_texture if raw_texture is Texture2D else null
	if status not in [
		ImageSource.STATUS_IDLE, ImageSource.STATUS_LOADING, ImageSource.STATUS_READY, ImageSource.STATUS_ERROR,
	]:
		status = ImageSource.STATUS_ERROR
	if status == ImageSource.STATUS_READY and texture == null:
		status = ImageSource.STATUS_ERROR
	var next_size := _resolved_original_size(state, texture)
	if _image_state_unchanged(status, texture, next_size):
		return
	_apply_image_state(status, texture, next_size)


## 列表通过此接口选择测量规则，不读取气泡内部节点。
func is_system_message() -> bool:
	return _is_system_message


func _avatar_texture() -> Texture2D:
	if not _is_own:
		return _agent_avatar if _agent_avatar != null else CHAT_AGENT_ICON
	return _user_avatar if _user_avatar != null else USER_ICON


func _apply_ui_style() -> void:
	if not is_node_ready():
		return
	var needs_layout := _apply_personalization_typography()
	if _ui_style != null and _time_style != null:
		_time_style.bg_color = _ui_style.get_time_chip_color(_chip_base_color())
	if _ui_style == null or _styled_panel == null:
		_apply_bubble_text_colors(_bubble_base_color())
		if needs_layout:
			_queue_layout()
		return
	var next_style_name := _ui_style.ui_style
	if next_style_name != _applied_ui_style_name:
		_applied_ui_style_name = next_style_name
		needs_layout = true
	var next_thumb_max := _ui_style.get_image_thumb_max()
	if not is_equal_approx(next_thumb_max, _applied_thumb_max):
		_applied_thumb_max = next_thumb_max
		if _is_image or _picture.visible:
			needs_layout = true
	_ui_style.apply_bubble_style(_styled_panel, _is_own)
	var bubble_color := _ui_style.get_bubble_color(_is_own, _bubble_base_color())
	_styled_panel.bg_color = bubble_color
	_apply_bubble_text_colors(bubble_color)
	if needs_layout:
		_queue_layout()


func _apply_personalization_typography() -> bool:
	if not is_node_ready():
		return false
	var has_size_changed := _apply_bubble_font_size()
	var has_family_changed := _apply_bubble_font_family()
	return has_size_changed or has_family_changed


func _apply_bubble_text_colors(background: Color) -> void:
	if AppearanceTheme.relative_luminance(background) < 0.42:
		_text.add_theme_color_override("default_color", Color.WHITE if _is_own else Color("e3edf3"))
		_time_text.add_theme_color_override("font_color", Color("9fb2bf"))
	else:
		_text.remove_theme_color_override("default_color")
		_time_text.remove_theme_color_override("font_color")


func _apply_bubble_font_size() -> bool:
	var font_size := IMAGE_CAPTION_FONT_SIZE if _is_image else DEFAULT_CHAT_FONT_SIZE
	if not _is_image and _ui_style != null:
		font_size = _ui_style.get_chat_font_size()
	var has_changed := font_size != _applied_font_size
	_applied_font_size = font_size
	_text.add_theme_font_size_override("normal_font_size", font_size)
	return has_changed


func _apply_bubble_font_family() -> bool:
	var family := _ui_style.get_font_family() if _ui_style != null else "default"
	if family == _applied_font_family:
		return false
	_applied_font_family = family
	var font: Font = AppearancePreview.font_for_family(family)
	if font != null:
		_text.add_theme_font_override("normal_font", font)
	else:
		_text.remove_theme_font_override("normal_font")
	return true


# 扁平模式的底色来自共享主题，脚本只负责清透模式的替换。
func _bubble_base_color() -> Color:
	var style := _own_panel_style() if _is_own else _other_style
	return style.bg_color if style != null else Color.WHITE


func _chip_base_color() -> Color:
	var style := get_theme_stylebox("panel", "MessageTimeChip") as StyleBoxFlat
	return style.bg_color if style != null else Color.WHITE


func _own_panel_style() -> StyleBoxFlat:
	return get_theme_stylebox("panel", "MessageBubbleOwn") as StyleBoxFlat


func _on_theme_changed() -> void:
	if _is_system_message or not is_node_ready():
		return
	var padding := _get_bubble_padding()
	var font := _text.get_theme_font("normal_font")
	var font_size := _text.get_theme_font_size("normal_font_size")
	if not is_equal_approx(padding, _layout_padding) or font != _layout_font or font_size != _layout_font_size:
		_queue_layout()


func _resize_bubble() -> void:
	_is_layout_pending = false
	if not is_inside_tree() or _is_system_message:
		return
	var available_width := size.x - _avatar.get_combined_minimum_size().x - _row.get_theme_constant("separation")
	var maximum := maxf(1.0, minf(size.x * MAX_BUBBLE_WIDTH_RATIO, available_width))
	var padding := _get_bubble_padding()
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
		width = minf(maximum, maxf(width, preview_size.x + padding))
	_text.visible = not _text.text.is_empty()
	_bubble.visible = _text.visible or has_picture
	_bubble.size_flags_horizontal = Control.SIZE_SHRINK_END if _is_own else Control.SIZE_SHRINK_BEGIN
	_bubble.custom_minimum_size.x = width
	_sync_height()


# 缩略图尺寸只由原图决定：严格限制在配置的上限（默认 250×250）内，小图保持原像素且永不放大。
func _fixed_preview_size() -> Vector2:
	if _original_size.x <= 0 or _original_size.y <= 0:
		return Vector2.ZERO
	var max_edge := IMAGE_PREVIEW_MAX
	if _ui_style != null:
		max_edge = maxf(MIN_IMAGE_PREVIEW_MAX, float(_ui_style.get_image_thumb_max()))
	var scale := minf(1.0, minf(
		max_edge / float(_original_size.x),
		max_edge / float(_original_size.y)))
	return Vector2(_original_size) * scale


func _apply_preview_size(value: Vector2) -> void:
	_history_picture.custom_minimum_size = value
	_picture.custom_minimum_size = value


func _queue_layout() -> void:
	if not is_node_ready() or not is_inside_tree() or _is_layout_pending:
		return
	_is_layout_pending = true
	_resize_bubble.call_deferred()


func _sync_height() -> void:
	# 外层只贡献高度，不继承子节点最小宽度，长消息才能在窄视口里收缩。
	_body.custom_minimum_size.y = _column.get_combined_minimum_size().y
	_column.offset_bottom = _body.custom_minimum_size.y


func _sync_user_audio_media(message: Dictionary) -> void:
	var raw_media: Variant = message.get("media", [])
	var items: Array = raw_media if raw_media is Array else []
	var media := _find_media(items, "user_audio")
	if _same_media(media, _user_audio_media):
		if not media.is_empty() and _user_audio_state.is_empty():
			_render_user_audio()
		return
	_user_audio_media = media
	# 已有播放/加载状态时不回退到历史默认值。
	if _user_audio_state.is_empty() or str(_user_audio_state.get("status", USER_AUDIO_IDLE)) == USER_AUDIO_IDLE:
		_user_audio_state = {}
	_render_user_audio()


func _find_media(media: Array, purpose: String) -> Dictionary:
	for medium: Variant in media:
		if medium is Dictionary and str(medium.get("purpose", "")) == purpose:
			return medium.duplicate(true)
	return {}


func _render_user_audio() -> void:
	var has_media := not _user_audio_media.is_empty()
	var state := _user_audio_state
	var is_row_visible := has_media or not state.is_empty()
	_user_audio_row.visible = is_row_visible
	_user_audio_row.alignment = BoxContainer.ALIGNMENT_END if _is_own else BoxContainer.ALIGNMENT_BEGIN
	if not is_row_visible:
		return
	var status := str(state.get("status", USER_AUDIO_IDLE))
	var code := str(state.get("code", ""))
	var is_available := bool(state.get("available", _user_audio_media.get("available", true)))
	var duration_ms := int(state.get("duration_ms", _user_audio_media.get("duration_ms", 0)))
	var duration := format_duration_ms(duration_ms)
	var position_seconds := float(state.get("position", 0.0))
	_user_audio_play.disabled = status == USER_AUDIO_LOADING
	_user_audio_play.text = {
		USER_AUDIO_LOADING: "加载中…",
		USER_AUDIO_PLAYING: "停止",
	}.get(status, "重试" if code != "" or not is_available else "播放")
	if status == USER_AUDIO_PLAYING and duration_ms > 0:
		var position_text := format_duration_ms(roundi(position_seconds * MILLISECONDS_PER_SECOND))
		_user_audio_time.text = "%s / %s" % [position_text, duration]
	else:
		_user_audio_time.text = duration
	_user_audio_error.text = _user_audio_message(code, is_available)
	_user_audio_error.visible = not _user_audio_error.text.is_empty()
	_user_audio_play.tooltip_text = "点击播放这条用户语音" if status != USER_AUDIO_PLAYING else "停止播放"
	_queue_layout()


func _on_user_audio_play_pressed() -> void:
	var status := str(_user_audio_state.get("status", USER_AUDIO_IDLE))
	if status == USER_AUDIO_LOADING:
		return
	if status == USER_AUDIO_PLAYING:
		audio_action_requested.emit(ACTION_USER_STOP)
		return
	var code := str(_user_audio_state.get("code", ""))
	var is_available := bool(_user_audio_state.get("available", _user_audio_media.get("available", true)))
	audio_action_requested.emit(ACTION_USER_RETRY if code != "" or not is_available else ACTION_USER_PLAY)


func _resolved_original_size(state: Dictionary, texture: Texture2D) -> Vector2i:
	var raw_size: Variant = state.get(ImageSource.KEY_ORIGINAL_SIZE, Vector2i.ZERO)
	var original_size: Vector2i = raw_size if raw_size is Vector2i else Vector2i.ZERO
	if (original_size.x <= 0 or original_size.y <= 0) and texture != null:
		original_size = Vector2i(texture.get_size())
	return original_size


# 可见集合重放同一状态时，避免无效重排。
func _image_state_unchanged(status: String, texture: Texture2D, next_size: Vector2i) -> bool:
	return _image_status == status and _history_picture.texture == texture and _original_size == next_size


func _apply_image_state(status: String, texture: Texture2D, next_size: Vector2i) -> void:
	var previous_status := _image_status
	_image_status = status
	_history_picture.texture = texture
	_original_size = next_size
	_history_picture.visible = status == ImageSource.STATUS_READY
	_image_button.visible = status != ImageSource.STATUS_READY
	_image_button.disabled = status != ImageSource.STATUS_ERROR
	_image_button.text = {
		ImageSource.STATUS_IDLE: "加载图片…",
		ImageSource.STATUS_LOADING: "正在下载图片…",
		ImageSource.STATUS_ERROR: "重试",
	}.get(status, "")
	if status == ImageSource.STATUS_ERROR and previous_status != ImageSource.STATUS_ERROR:
		ToastOverlay.present_in(
			self, "图片未加载，可点击重试。", ToastOverlay.KIND_WARNING, ToastOverlay.DEFAULT_SECONDS, _ui_style
		)
	if status == ImageSource.STATUS_READY:
		var preview_size := _fixed_preview_size()
		if preview_size != Vector2.ZERO:
			_apply_preview_size(preview_size)
	_queue_layout()


func _connect_style() -> void:
	if _ui_style != null and not _ui_style.style_changed.is_connected(_apply_ui_style):
		_ui_style.style_changed.connect(_apply_ui_style)


func _disconnect_style() -> void:
	if _ui_style != null and _ui_style.style_changed.is_connected(_apply_ui_style):
		_ui_style.style_changed.disconnect(_apply_ui_style)


func _get_bubble_padding() -> float:
	var style := _bubble.get_theme_stylebox("panel")
	return style.get_minimum_size().x if style != null else 0.0


func _on_image_button_pressed() -> void:
	if _image_status == ImageSource.STATUS_ERROR:
		image_action_requested.emit(ACTION_RETRY)


func _on_history_picture_activated() -> void:
	image_action_requested.emit(ACTION_IMAGE_PREVIEW)


func _on_picture_activated() -> void:
	if _picture.texture != null:
		image_opened.emit(_picture.texture)


func _on_retry_button_pressed() -> void:
	delivery_action_requested.emit(ACTION_RETRY)


func _on_delete_button_pressed() -> void:
	delivery_action_requested.emit(ACTION_DELETE)
