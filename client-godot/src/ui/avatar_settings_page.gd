extends "res://src/ui/settings_page_base.gd"
## 角色与 Live2D 设置页：互动、角色区背景、本地显示覆写、性能与省电、位置与缩放。

const SegmentedControl = preload("res://src/ui/segmented_control.gd")
const ToggleSwitch = preload("res://src/ui/toggle_switch.gd")
const ErrorDialog = preload("res://src/ui/error_dialog.gd")
const IMAGE_CROP_WINDOW_SCENE = preload("res://scenes/ui/windows/image_crop_window.tscn")
const LocalAssetStore = preload("res://src/storage/local_asset_store.gd")
const AvatarFraming = preload("res://src/avatar/avatar_framing.gd")
const ImageCropWindow = preload("res://src/ui/image_crop_window.gd")
const ImageFraming = preload("res://src/media/image_framing.gd")
const DEFAULT_BG := preload("res://assets/ui/bg2.jpg")
const DEFAULT_AVATAR := preload("res://assets/ui/tianyi_icon.png")
const ROUND_SHADER := preload("res://assets/ui/round_avatar.gdshader")
const PREF_KEYS: Array[String] = [
	"avatar_eye_follow", "avatar_report_touch", "avatar_show_unread_card", "avatar_bg_path",
	"local_chat_title", "local_agent_avatar_path", "avatar_fps", "avatar_pause_on_inactive",
]
const PICKER_POPUP_RATIO := 0.6
const CODE_ASSET_CLEAR_FAILED := "ASSET_CLEAR_FAILED"
const FALLBACK_BG_ASPECT := 0.56
const BACKGROUND_MAX_SIDE := 1440
const AVATAR_TARGET_SIDE := 256

var _assets: LocalAssetStore
var _get_framing: Callable
var _reset_framing: Callable
var _get_bg_aspect_ratio: Callable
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
var _crop_window: ImageCropWindow
var _crop_kind := "avatar"
var _texture_cache: Dictionary[String, Texture2D] = {}
var _pending_asset_resets: Array[String] = []
var _crop_assets: LocalAssetStore
var _crop_preferences: ClientPreferences


static func _asset_error_text(code: String) -> String:
	return {
		LocalAssetStore.CODE_IMAGE_TOO_LARGE: "图片超过 6 MiB，请换一张小一点的图片。",
		LocalAssetStore.CODE_IMAGE_FORMAT: "仅支持 PNG、JPG、WebP 格式的图片。",
		LocalAssetStore.CODE_IMAGE_DIMENSIONS: "图片尺寸过大，请换一张分辨率更小的图片。",
		LocalAssetStore.CODE_IMAGE_READ_FAILED: "这张图片无法读取，请换一张试试。",
		LocalAssetStore.CODE_INVALID_IMAGE: "图片内容无效，请换一张试试。",
		LocalAssetStore.CODE_INVALID_SLOT: "无法识别图片用途，请重新打开设置。",
		LocalAssetStore.CODE_ASSET_STORE_UNCONFIGURED: "图片存储暂不可用，请重新打开设置。",
		LocalAssetStore.CODE_IMAGE_WRITE_FAILED: "图片保存失败，请检查目录权限后重试。",
	}.get(code, "图片保存失败，请重试。")


func setup(
	preferences: ClientPreferences, local_assets: LocalAssetStore = null,
	get_framing: Callable = Callable(), reset_framing: Callable = Callable(),
	get_bg_aspect_ratio: Callable = Callable()
) -> void:
	_assets = local_assets
	_get_framing = get_framing
	_reset_framing = reset_framing
	_get_bg_aspect_ratio = get_bg_aspect_ratio
	_texture_cache.clear()
	_crop_assets = null
	_crop_preferences = null
	if is_instance_valid(_crop_window):
		_crop_window.hide()
	configure_preferences(preferences)
	if is_node_ready():
		refresh_framing()


func refresh_framing() -> void:
	if _framing_desc == null:
		return
	var state: Dictionary = _get_framing.call() if _get_framing.is_valid() else {}
	var zoom := float(state.get("zoom", AvatarFraming.DEFAULT_ZOOM))
	var offset: Vector2 = state.get("offset", Vector2.ZERO)
	var zoom_pct := roundi(zoom / AvatarFraming.DEFAULT_ZOOM * 100.0)
	_framing_desc.text = "当前缩放 %d%% · 偏移 (%.0f, %.0f)。在角色区可以右键拖动或用滚轮调整" % [
		zoom_pct, offset.x * 100.0, offset.y * 100.0]


func apply_theme_palette(palette: Dictionary, is_dark: bool) -> void:
	var deep: Color = _get_palette_color(palette, "deep")
	SettingsUiFactory.apply_dark_surfaces(self, is_dark, palette)
	_fps_seg.apply_palette(deep, is_dark)


func get_page_section() -> String:
	return "avatar"


func get_page_title() -> String:
	return "角色与 Live2D"


func get_preference_keys() -> Array[String]:
	return PREF_KEYS


func _build_ui() -> void:
	add_child(SettingsUiFactory.make_header("角色与 Live2D", "", SettingsUiFactory.BADGE_LOCAL, "角色的互动、显示内容和性能。"))
	_build_interaction_card()
	_build_bg_card()
	_build_local_display_card()
	_build_perf_card()
	_build_framing_card()


func _build_interaction_card() -> void:
	var card: SettingsUiFactory.CardParts = SettingsUiFactory.make_card("互动")
	add_child(card.card)
	_eye_toggle = ToggleSwitch.new()
	_eye_toggle.toggled.connect(func(is_on: bool) -> void: _set_draft("avatar_eye_follow", is_on))
	SettingsUiFactory.add_row(card.body, "眼神跟随鼠标", "", [_eye_toggle])
	_touch_toggle = ToggleSwitch.new()
	_touch_toggle.toggled.connect(func(is_on: bool) -> void: _set_draft("avatar_report_touch", is_on))
	SettingsUiFactory.add_row(card.body, "上报触摸互动", "关闭后点击角色仍有本地动作反馈，但不会再把触摸事件发送到服务器", [_touch_toggle])
	_unread_toggle = ToggleSwitch.new()
	_unread_toggle.toggled.connect(func(is_on: bool) -> void: _set_draft("avatar_show_unread_card", is_on))
	SettingsUiFactory.add_row(card.body, "角色上方的未读动态卡片", "想专心聊天时可以关闭", [_unread_toggle])


func _build_bg_card() -> void:
	var card: SettingsUiFactory.CardParts = SettingsUiFactory.make_card("角色区背景")
	add_child(card.card)
	_bg_thumb = TextureRect.new()
	_bg_thumb.custom_minimum_size = Vector2(68, 120)
	_bg_thumb.expand_mode = TextureRect.EXPAND_IGNORE_SIZE
	_bg_thumb.stretch_mode = TextureRect.STRETCH_KEEP_ASPECT_COVERED
	_bg_thumb.texture = DEFAULT_BG
	var pick := Button.new()
	pick.text = "选择本地图片"
	pick.custom_minimum_size = Vector2(0, 32)
	pick.theme_type_variation = &"SettingsButton"
	pick.pressed.connect(func() -> void: _bg_picker.popup_centered_ratio(PICKER_POPUP_RATIO))
	_bg_reset_btn = Button.new()
	_bg_reset_btn.text = "恢复默认"
	_bg_reset_btn.custom_minimum_size = Vector2(0, 32)
	_bg_reset_btn.theme_type_variation = &"SettingsButton"
	_bg_reset_btn.pressed.connect(_reset_bg)
	var row := SettingsUiFactory.add_row(
		card.body, "内置背景 · bg2.jpg", "支持 PNG / JPG / WebP，使用和头像相同的解码校验",
		[pick, _bg_reset_btn], _bg_thumb
	)
	_bg_title_label = SettingsUiFactory.find_title_label(row)


func _build_local_display_card() -> void:
	var card: SettingsUiFactory.CardParts = SettingsUiFactory.make_card("本地显示", false, "只改变本机显示，不修改服务端资料")
	add_child(card.card)
	_title_input = LineEdit.new()
	_title_input.placeholder_text = str(_get_default_value("local_chat_title"))
	_title_input.max_length = ClientPreferences.MAX_CHAT_TITLE_CHARS
	_title_input.custom_minimum_size = Vector2(210, 34)
	_title_input.theme_type_variation = &"SettingsLineEdit"
	_title_input.text_changed.connect(
		func(text: String) -> void: _set_draft("local_chat_title", text, false)
	)
	_title_input.text_submitted.connect(func(_text: String) -> void: commit_draft())
	_title_input.focus_exited.connect(commit_draft)
	SettingsUiFactory.add_row(card.body, "会话标题", "", [_title_input])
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
	pick.pressed.connect(func() -> void: _avatar_picker.popup_centered_ratio(PICKER_POPUP_RATIO))
	_avatar_reset_btn = Button.new()
	_avatar_reset_btn.text = "恢复默认"
	_avatar_reset_btn.custom_minimum_size = Vector2(0, 32)
	_avatar_reset_btn.theme_type_variation = &"SettingsButton"
	_avatar_reset_btn.pressed.connect(_reset_agent_avatar)
	SettingsUiFactory.add_row(card.body, "聊天气泡中的角色头像", "默认使用服务器提供的头像", [pick, _avatar_reset_btn], _avatar_preview)


func _build_perf_card() -> void:
	var card: SettingsUiFactory.CardParts = SettingsUiFactory.make_card("性能与省电")
	add_child(card.card)
	_fps_seg = SegmentedControl.new()
	_fps_seg.set_items(_make_options("avatar_fps", {}, " FPS"))
	_fps_seg.segment_selected.connect(func(v: Variant) -> void: _set_draft("avatar_fps", int(v)))
	SettingsUiFactory.add_row(card.body, "渲染帧率", "使用核显或笔记本电脑时，建议选 30 FPS", [_fps_seg])
	_pause_inactive_toggle = ToggleSwitch.new()
	_pause_inactive_toggle.toggled.connect(func(is_on: bool) -> void: _set_draft("avatar_pause_on_inactive", is_on))
	SettingsUiFactory.add_row(card.body, "最小化或失焦时暂停渲染", "降低 GPU 占用和发热", [_pause_inactive_toggle])


func _build_framing_card() -> void:
	var card: SettingsUiFactory.CardParts = SettingsUiFactory.make_card("")
	add_child(card.card)
	var reset := Button.new()
	reset.text = "重置位置"
	reset.custom_minimum_size = Vector2(88, 32)
	reset.theme_type_variation = &"SettingsButton"
	reset.pressed.connect(_on_reset_framing)
	var row := SettingsUiFactory.add_row(card.body, "角色位置与缩放", "在角色区可以拖动或用滚轮调整", [reset])
	_framing_desc = SettingsUiFactory.find_muted_label(row)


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


func _sync_controls() -> void:
	_eye_toggle.set_pressed_no_signal(bool(_get_draft_value("avatar_eye_follow")))
	_touch_toggle.set_pressed_no_signal(bool(_get_draft_value("avatar_report_touch")))
	_unread_toggle.set_pressed_no_signal(bool(_get_draft_value("avatar_show_unread_card")))
	_title_input.text = str(_get_draft_value("local_chat_title"))
	_fps_seg.set_selected_id(int(_get_draft_value("avatar_fps")))
	_pause_inactive_toggle.set_pressed_no_signal(bool(_get_draft_value("avatar_pause_on_inactive")))
	_sync_asset_previews()


func _sync_asset_previews() -> void:
	var bg_path := str(_get_draft_value("avatar_bg_path"))
	var bg_tex: Texture2D = _load_preview_texture(bg_path)
	_bg_thumb.texture = bg_tex if bg_tex != null else DEFAULT_BG
	if _bg_title_label != null:
		_bg_title_label.text = "自定义背景 · %s" % bg_path.get_file() if not bg_path.is_empty() else "内置背景 · bg2.jpg"
	_bg_reset_btn.disabled = bg_path.is_empty()
	var av_path := str(_get_draft_value("local_agent_avatar_path"))
	var av_tex: Texture2D = _load_preview_texture(av_path)
	_avatar_preview.texture = av_tex if av_tex != null else DEFAULT_AVATAR
	_avatar_reset_btn.disabled = av_path.is_empty()


func _on_bg_selected(path: String) -> void:
	_open_crop_window(path, "background")


func _on_avatar_selected(path: String) -> void:
	_open_crop_window(path, "avatar")


func _open_crop_window(path: String, kind: String) -> void:
	if _assets == null:
		return
	var opened: Dictionary = _assets.open_image(path)
	if not bool(opened.get("ok", false)):
		ErrorDialog.present(self, _asset_error_text(str(opened.get("code", ""))))
		return
	var image := opened.get("image") as Image
	if image == null or image.is_empty():
		ErrorDialog.present(self, _asset_error_text(LocalAssetStore.CODE_INVALID_IMAGE))
		return
	var aspect := 1.0
	var target := ImageFraming.output_size(1.0, AVATAR_TARGET_SIDE)
	var title := "设置聊天气泡中的角色头像"
	var description := "拖动图片选择头像区域，滚轮或滑杆缩放。"
	if kind == "background":
		aspect = _background_aspect()
		target = ImageFraming.output_size(aspect, BACKGROUND_MAX_SIDE)
		title = "设置角色区背景"
		description = "取景框会跟随当前角色面板比例；拖动图片选择要显示的区域。"
	_crop_kind = kind
	_crop_assets = _assets
	_crop_preferences = _prefs
	if not is_instance_valid(_crop_window):
		_crop_window = IMAGE_CROP_WINDOW_SCENE.instantiate() as ImageCropWindow
		_crop_window.saved.connect(_on_crop_saved)
		var host: Node = get_window()
		if host == null:
			host = self
		host.add_child(_crop_window)
	if not _crop_window.present(
		image,
		{
			"title": title,
			"description": description,
			"aspect": aspect,
			"target": target,
			"save_text": "保存头像" if kind == "avatar" else "保存背景",
		}
	):
		ErrorDialog.present(self, _asset_error_text(LocalAssetStore.CODE_IMAGE_READ_FAILED))


func _background_aspect() -> float:
	var value: Variant = _get_bg_aspect_ratio.call() if _get_bg_aspect_ratio.is_valid() else FALLBACK_BG_ASPECT
	var aspect := float(value)
	if not is_finite(aspect) or aspect <= 0.0:
		aspect = FALLBACK_BG_ASPECT
	return clampf(aspect, 0.25, 2.0)


func _on_crop_saved(image: Image) -> void:
	if _assets == null or _crop_assets != _assets or _crop_preferences != _prefs:
		return
	if image == null or image.is_empty():
		ErrorDialog.present(self, _asset_error_text(LocalAssetStore.CODE_INVALID_IMAGE))
		return
	var slot := LocalAssetStore.SLOT_LOCAL_AGENT_AVATAR if _crop_kind == "avatar" else LocalAssetStore.SLOT_AVATAR_BG
	var key := "local_agent_avatar_path" if _crop_kind == "avatar" else "avatar_bg_path"
	var res: Dictionary = _assets.save_cropped_image(slot, image)
	if not bool(res.get("ok", false)):
		ErrorDialog.present(self, _asset_error_text(str(res.get("code", ""))))
		return
	_set_draft(key, str(res.get("path", "")))
	_texture_cache.erase(str(res.get("path", "")))
	_pending_asset_resets.erase(slot)
	_sync_asset_previews()


func _reset_bg() -> void:
	_stage_asset_reset(LocalAssetStore.SLOT_AVATAR_BG, "avatar_bg_path")


func _reset_agent_avatar() -> void:
	_stage_asset_reset(LocalAssetStore.SLOT_LOCAL_AGENT_AVATAR, "local_agent_avatar_path")


func _on_reset_framing() -> void:
	if _reset_framing.is_valid():
		_reset_framing.call()
	refresh_framing()


func _after_build_ui() -> void:
	_build_dialogs()
	refresh_framing()


func _refresh_extra_state() -> void:
	_pending_asset_resets.clear()


func _has_additional_changes() -> bool:
	return not _pending_asset_resets.is_empty()


func _apply_saved_changes() -> Dictionary:
	for slot: String in _pending_asset_resets.duplicate():
		var error := _assets.clear_slot(slot) if _assets != null else ERR_UNCONFIGURED
		if error != OK:
			return {"ok": false, "code": CODE_ASSET_CLEAR_FAILED,
				"message": "默认设置已保存，但图片文件清理失败，请重试。"}
		_pending_asset_resets.erase(slot)
	_texture_cache.clear()
	return {"ok": true}


func _load_preview_texture(path: String) -> Texture2D:
	if _assets == null or path.is_empty():
		return null
	if not _texture_cache.has(path):
		_texture_cache[path] = _assets.load_texture(path)
	return _texture_cache.get(path)


func _stage_asset_reset(slot: String, key: String) -> void:
	if not _pending_asset_resets.has(slot):
		_pending_asset_resets.append(slot)
	_set_draft(key, "")
	_sync_asset_previews()
