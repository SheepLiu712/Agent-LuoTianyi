extends VBoxContainer
## 角色与 Live2D 设置页：互动、角色区背景、本地显示覆写、性能与省电、位置与缩放。

signal dirty_changed

const Builder = preload("res://src/ui/setting_row_builder.gd")
const SegmentedControl = preload("res://src/ui/segmented_control.gd")
const ToggleSwitch = preload("res://src/ui/toggle_switch.gd")
const ErrorDialog = preload("res://src/ui/error_dialog.gd")
const CROP_SCENE = preload("res://scenes/ui/windows/avatar_crop_dialog.tscn")
const DEFAULT_BG := preload("res://assets/ui/bg2.jpg")
const DEFAULT_AVATAR := preload("res://assets/ui/tianyi_icon.png")
const ROUND_SHADER := preload("res://assets/ui/round_avatar.gdshader")
const UiMotion = preload("res://src/ui/ui_motion.gd")

const KEYS := [
	"avatar_eye_follow", "avatar_report_touch", "avatar_show_unread_card",
	"avatar_bg_path", "local_chat_title", "local_agent_avatar_path",
	"avatar_fps", "avatar_pause_on_inactive",
]

var _prefs: RefCounted
var _assets: RefCounted
var _get_framing: Callable
var _reset_framing: Callable
var _ui_style: RefCounted
var _draft := {}
var _eye_toggle: ToggleSwitch
var _touch_toggle: ToggleSwitch
var _unread_toggle: ToggleSwitch
var _bg_thumb: TextureRect
var _bg_title_label: Label
var _bg_reset_btn: Button
var _title_input: LineEdit
var _avatar_preview: TextureRect
var _avatar_reset_btn: Button
var _fps_seg: SegmentedControl
var _pause_inactive_toggle: ToggleSwitch
var _framing_desc: Label
var _bg_picker: FileDialog
var _avatar_picker: FileDialog
var _crop_dialog: Window


func _ready() -> void:
	size_flags_horizontal = Control.SIZE_EXPAND_FILL
	add_theme_constant_override("separation", 12)
	_build_ui()
	_build_dialogs()
	UiMotion.bind_interactive_cursors(self)
	if _prefs != null:
		refresh_from_preferences()
	refresh_framing()


func setup(preferences: RefCounted, local_assets: RefCounted = null, get_framing: Callable = Callable(), reset_framing: Callable = Callable()) -> void:
	_prefs = preferences
	_assets = local_assets
	_get_framing = get_framing
	_reset_framing = reset_framing
	if is_node_ready():
		refresh_from_preferences()
		refresh_framing()


func set_ui_style(style: RefCounted) -> void:
	_ui_style = style
	if is_node_ready() and _ui_style != null and _ui_style.has_method("accent_palette"):
		apply_theme_palette(_ui_style.accent_palette(), _ui_style.is_dark())


func _build_ui() -> void:
	add_child(Builder.make_header("角色与 Live2D", "本机", "local", "角色的互动、显示内容和性能。"))
	_build_interaction_card()
	_build_bg_card()
	_build_local_display_card()
	_build_perf_card()
	_build_framing_card()


func _build_interaction_card() -> void:
	var card := Builder.make_card("互动")
	add_child(card.card)
	_eye_toggle = ToggleSwitch.new()
	_eye_toggle.toggled.connect(func(on): _set_draft("avatar_eye_follow", on))
	Builder.add_row(card.body, "眼神跟随鼠标", "", [_eye_toggle])
	_touch_toggle = ToggleSwitch.new()
	_touch_toggle.toggled.connect(func(on): _set_draft("avatar_report_touch", on))
	Builder.add_row(card.body, "上报触摸互动", "关闭后点击角色仍有本地动作反馈，但不会再把触摸事件发送到服务器", [_touch_toggle])
	_unread_toggle = ToggleSwitch.new()
	_unread_toggle.toggled.connect(func(on): _set_draft("avatar_show_unread_card", on))
	Builder.add_row(card.body, "角色上方的未读动态卡片", "想专心聊天时可以关闭", [_unread_toggle])


func _build_bg_card() -> void:
	var card := Builder.make_card("角色区背景")
	add_child(card.card)
	_bg_thumb = TextureRect.new()
	_bg_thumb.custom_minimum_size = Vector2(64, 42)
	_bg_thumb.expand_mode = TextureRect.EXPAND_IGNORE_SIZE
	_bg_thumb.stretch_mode = TextureRect.STRETCH_KEEP_ASPECT_COVERED
	_bg_thumb.texture = DEFAULT_BG
	var pick := Button.new()
	pick.text = "选择本地图片"
	pick.custom_minimum_size = Vector2(0, 32)
	pick.theme_type_variation = &"SettingsButton"
	pick.pressed.connect(func(): _bg_picker.popup_centered_ratio(0.6))
	_bg_reset_btn = Button.new()
	_bg_reset_btn.text = "恢复默认"
	_bg_reset_btn.custom_minimum_size = Vector2(0, 32)
	_bg_reset_btn.theme_type_variation = &"SettingsButton"
	_bg_reset_btn.pressed.connect(_reset_bg)
	var row := Builder.add_row(card.body, "内置背景 · bg2.jpg", "支持 PNG / JPG / WebP，使用和头像相同的解码校验", [pick, _bg_reset_btn], _bg_thumb)
	_bg_title_label = _find_title_label(row)


func _build_local_display_card() -> void:
	var card := Builder.make_card("本地显示", false, "只改变本机显示，不修改服务端资料")
	add_child(card.card)
	_title_input = LineEdit.new()
	_title_input.placeholder_text = "和天依聊聊"
	_title_input.max_length = 32
	_title_input.custom_minimum_size = Vector2(210, 34)
	_title_input.theme_type_variation = &"SettingsLineEdit"
	_title_input.text_changed.connect(func(t): _set_draft("local_chat_title", t.strip_edges()))
	Builder.add_row(card.body, "会话标题", "", [_title_input])
	_avatar_preview = TextureRect.new()
	_avatar_preview.custom_minimum_size = Vector2(40, 40)
	_avatar_preview.expand_mode = TextureRect.EXPAND_IGNORE_SIZE
	_avatar_preview.stretch_mode = TextureRect.STRETCH_KEEP_ASPECT_COVERED
	_avatar_preview.texture = DEFAULT_AVATAR
	var mat := ShaderMaterial.new()
	mat.shader = ROUND_SHADER
	_avatar_preview.material = mat
	var pick := Button.new()
	pick.text = "更换"
	pick.custom_minimum_size = Vector2(64, 32)
	pick.theme_type_variation = &"SettingsButton"
	pick.pressed.connect(func(): _avatar_picker.popup_centered_ratio(0.6))
	_avatar_reset_btn = Button.new()
	_avatar_reset_btn.text = "恢复默认"
	_avatar_reset_btn.custom_minimum_size = Vector2(0, 32)
	_avatar_reset_btn.theme_type_variation = &"SettingsButton"
	_avatar_reset_btn.pressed.connect(_reset_agent_avatar)
	Builder.add_row(card.body, "聊天气泡中的角色头像", "默认使用服务器提供的头像", [pick, _avatar_reset_btn], _avatar_preview)


func _build_perf_card() -> void:
	var card := Builder.make_card("性能与省电")
	add_child(card.card)
	_fps_seg = SegmentedControl.new()
	_fps_seg.set_items([{"id": 30, "label": "30 FPS"}, {"id": 60, "label": "60 FPS"}])
	_fps_seg.selected.connect(func(v): _set_draft("avatar_fps", int(v)))
	Builder.add_row(card.body, "渲染帧率", "使用核显或笔记本电脑时，建议选 30 FPS", [_fps_seg])
	_pause_inactive_toggle = ToggleSwitch.new()
	_pause_inactive_toggle.toggled.connect(func(on): _set_draft("avatar_pause_on_inactive", on))
	Builder.add_row(card.body, "最小化或失焦时暂停渲染", "降低 GPU 占用和发热", [_pause_inactive_toggle])


func _build_framing_card() -> void:
	var card := Builder.make_card("")
	add_child(card.card)
	var reset := Button.new()
	reset.text = "重置位置"
	reset.custom_minimum_size = Vector2(88, 32)
	reset.theme_type_variation = &"SettingsButton"
	reset.pressed.connect(_on_reset_framing)
	var row := Builder.add_row(card.body, "角色位置与缩放", "在角色区可以拖动或用滚轮调整", [reset])
	_framing_desc = _find_sub_label(row)


func _build_dialogs() -> void:
	_bg_picker = _make_image_dialog()
	_bg_picker.file_selected.connect(_on_bg_selected)
	add_child(_bg_picker)
	_avatar_picker = _make_image_dialog()
	_avatar_picker.file_selected.connect(_on_avatar_selected)
	add_child(_avatar_picker)


func _make_image_dialog() -> FileDialog:
	var dlg := FileDialog.new()
	dlg.file_mode = FileDialog.FILE_MODE_OPEN_FILE
	dlg.access = FileDialog.ACCESS_FILESYSTEM
	dlg.use_native_dialog = true
	dlg.filters = PackedStringArray(["*.png,*.jpg,*.jpeg,*.webp ; 图片文件"])
	dlg.canceled.connect(dlg.hide)
	return dlg


func refresh_from_preferences() -> void:
	if _prefs == null:
		return
	_draft.clear()
	for key in KEYS:
		_draft[key] = _prefs.get_value(key)
	_sync_controls()


func refresh_framing() -> void:
	if _framing_desc == null:
		return
	var state: Dictionary = _get_framing.call() if _get_framing.is_valid() else {}
	var zoom := float(state.get("zoom", 1.2))
	var offset: Vector2 = state.get("offset", Vector2.ZERO)
	var zoom_pct := roundi(zoom / 1.2 * 100.0)
	_framing_desc.text = "当前缩放 %d%% · 偏移 (%.0f, %.0f)。在角色区可以右键拖动或用滚轮调整" % [
		zoom_pct, offset.x * 100.0, offset.y * 100.0]


func _sync_controls() -> void:
	_eye_toggle.set_pressed_no_signal(bool(_draft.get("avatar_eye_follow", true)))
	_touch_toggle.set_pressed_no_signal(bool(_draft.get("avatar_report_touch", true)))
	_unread_toggle.set_pressed_no_signal(bool(_draft.get("avatar_show_unread_card", true)))
	_title_input.text = str(_draft.get("local_chat_title", "和天依聊聊"))
	_fps_seg.set_selected_id(int(_draft.get("avatar_fps", 60)))
	_pause_inactive_toggle.set_pressed_no_signal(bool(_draft.get("avatar_pause_on_inactive", true)))
	_sync_asset_previews()


func _sync_asset_previews() -> void:
	var bg_path := str(_draft.get("avatar_bg_path", ""))
	var bg_tex: Texture2D = _assets.load_texture(bg_path) if (_assets != null and not bg_path.is_empty()) else null
	_bg_thumb.texture = bg_tex if bg_tex != null else DEFAULT_BG
	if _bg_title_label != null:
		_bg_title_label.text = "自定义背景 · %s" % bg_path.get_file() if not bg_path.is_empty() else "内置背景 · bg2.jpg"
	_bg_reset_btn.disabled = bg_path.is_empty()
	var av_path := str(_draft.get("local_agent_avatar_path", ""))
	var av_tex: Texture2D = _assets.load_texture(av_path) if (_assets != null and not av_path.is_empty()) else null
	_avatar_preview.texture = av_tex if av_tex != null else DEFAULT_AVATAR
	_avatar_reset_btn.disabled = av_path.is_empty()


func _on_bg_selected(path: String) -> void:
	if _assets == null:
		return
	var res: Dictionary = _assets.import_image("avatar_bg", path)
	if not bool(res.get("ok", false)):
		ErrorDialog.present(self, _asset_error_text(str(res.get("code", ""))))
		return
	_set_draft("avatar_bg_path", str(res.get("path", "")))
	_sync_asset_previews()


func _on_avatar_selected(path: String) -> void:
	if _assets == null:
		return
	var opened: Dictionary = _assets.open_image(path)
	if not bool(opened.get("ok", false)):
		ErrorDialog.present(self, _asset_error_text(str(opened.get("code", ""))))
		return
	if not is_instance_valid(_crop_dialog):
		_crop_dialog = CROP_SCENE.instantiate()
		_crop_dialog.saved.connect(_on_avatar_cropped)
		add_child(_crop_dialog)
	_crop_dialog.present(opened.image)


func _on_avatar_cropped(image: Image) -> void:
	if _assets == null:
		return
	var res: Dictionary = _assets.save_cropped_image("local_agent_avatar", image)
	if not bool(res.get("ok", false)):
		ErrorDialog.present(self, _asset_error_text(str(res.get("code", ""))))
		return
	_set_draft("local_agent_avatar_path", str(res.get("path", "")))
	_sync_asset_previews()


func _reset_bg() -> void:
	_set_draft("avatar_bg_path", "")
	_sync_asset_previews()


func _reset_agent_avatar() -> void:
	_set_draft("local_agent_avatar_path", "")
	_sync_asset_previews()


func _on_reset_framing() -> void:
	if _reset_framing.is_valid():
		_reset_framing.call()
	refresh_framing()


func _set_draft(key: String, value: Variant) -> void:
	_draft[key] = value
	dirty_changed.emit()


func is_dirty() -> bool:
	if _prefs == null or _draft.is_empty():
		return false
	for key in KEYS:
		var val: Variant = _draft.get(key)
		if key == "local_chat_title" and str(val).strip_edges().is_empty():
			val = "和天依聊聊"
		if val != _prefs.get_value(key):
			return true
	return false


func discard_changes() -> void:
	refresh_from_preferences()
	dirty_changed.emit()


func save_changes() -> Dictionary:
	if _prefs == null or not is_dirty():
		return {"ok": true, "results": []}
	var to_save := _draft.duplicate(true)
	if str(to_save.get("local_chat_title", "")).strip_edges().is_empty():
		to_save["local_chat_title"] = "和天依聊聊"
	var err: Error = _prefs.save_values(to_save)
	if err == OK:
		_draft = to_save
		_sync_controls()
		dirty_changed.emit()
	var res := {"section": "avatar", "id": "角色与 Live2D", "ok": err == OK, "code": "OK" if err == OK else "LOCAL_SAVE_FAILED"}
	if err != OK:
		res["message"] = "角色与 Live2D 设置保存失败，请重试。"
	return {"ok": err == OK, "results": [res]}


func apply_theme_palette(palette: Dictionary, dark: bool) -> void:
	var deep: Color = palette.get("deep", Color("1278ad"))
	Builder.apply_dark_surfaces(self, dark)
	_fps_seg.apply_palette(deep, dark)


static func _asset_error_text(code: String) -> String:
	return {
		"IMAGE_TOO_LARGE": "图片超过 6 MiB，请换一张小一点的图片。",
		"IMAGE_FORMAT": "仅支持 PNG、JPG、WebP 格式的图片。",
		"IMAGE_DIMENSIONS": "图片尺寸过大，请换一张分辨率更小的图片。",
		"IMAGE_READ_FAILED": "这张图片无法读取，请换一张试试。",
	}.get(code, "图片保存失败，请重试。")


static func _find_title_label(node: Node) -> Label:
	for child in node.find_children("*", "Label", true, false):
		if child.has_meta("ps_title_label"):
			return child as Label
	return null


static func _find_sub_label(node: Node) -> Label:
	for child in node.find_children("*", "Label", true, false):
		if child.has_meta("ps_muted_label"):
			return child as Label
	return null
