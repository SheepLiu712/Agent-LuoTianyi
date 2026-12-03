extends "res://src/ui/settings_page_base.gd"
## 外观与主题设置页：复用本机设置草稿，预览主题、色彩、壁纸、字体与动效。

const LocalAssetStore = preload("res://src/storage/local_asset_store.gd")
const WindowSystem = preload("res://src/platform/window_system.gd")
const SegmentedControl = preload("res://src/ui/segmented_control.gd")
const ColorSwatchGroup = preload("res://src/ui/color_swatch_group.gd")
const AppearancePreview = preload("res://src/ui/appearance_preview.gd")
const ToggleSwitch = preload("res://src/ui/toggle_switch.gd")
const UnifiedDropdown = preload("res://src/ui/unified_dropdown.gd")
const ErrorDialog = preload("res://src/ui/error_dialog.gd")
const ImageAttachment = preload("res://src/media/image_attachment.gd")
const ClientLog = preload("res://src/logging/client_log.gd")
const Tokens = preload("res://src/ui/design_tokens.gd")
const DROPDOWN_SCENE = preload("res://scenes/ui/components/unified_dropdown.tscn")
const PREFERENCE_SECTION := "appearance"
const THEME_LIGHT := "light"
const THEME_SYSTEM := "system"
const THEME_DARK := "dark"
const STYLE_CRYSTAL := "crystal"
const WALLPAPER_SLOT := "chat_wallpaper"
const PERCENT_SCALE := 100.0
const SLIDER_SIZE := Vector2(168, 24)
const VALUE_LABEL_WIDTH := 42.0
const RESET_BUTTON_SIZE := Vector2(104, 30)
const WALLPAPER_THUMB_SIZE := Vector2(64, 42)
const PICK_BUTTON_SIZE := Vector2(82, 32)
const RESET_WALLPAPER_SIZE := Vector2(76, 32)
const FONT_DROPDOWN_SIZE := Vector2(210, 34)
const PICKER_RATIO := 0.6


class PreferenceKey:
	const THEME_MODE := "theme_mode"
	const UI_STYLE := "ui_style"
	const CRYSTAL_ALPHA := "crystal_alpha"
	const ACCENT_PRESET := "accent_preset"
	const CHAT_WALLPAPER_ENABLED := "chat_wallpaper_enabled"
	const CHAT_WALLPAPER_PATH := "chat_wallpaper_path"
	const CHAT_WALLPAPER_BLUR := "chat_wallpaper_blur"
	const CHAT_WALLPAPER_MASK := "chat_wallpaper_mask"
	const FONT_FAMILY := "font_family"
	const CHAT_FONT_SIZE := "chat_font_size"
	const CHAT_DENSITY := "chat_density"
	const IMAGE_THUMB_MAX := "image_thumb_max"
	const REDUCED_MOTION := "reduced_motion"


const OPTION_LABELS := {
	PreferenceKey.THEME_MODE: {"light": "日间", "dark": "夜间", "system": "跟随系统"},
	PreferenceKey.UI_STYLE: {"flat": "扁平", "crystal": "清透"},
	PreferenceKey.FONT_FAMILY:
	{
		"default": "系统默认（微软雅黑 UI）",
		"yahei": "微软雅黑",
		"simhei": "黑体",
		"kaiti": "楷体",
		"fangsong": "仿宋",
		"consolas": "等宽字体（Consolas）",
	},
	PreferenceKey.CHAT_FONT_SIZE: {"13": "小", "14": "标准", "16": "大"},
	PreferenceKey.CHAT_DENSITY:
	{
		ClientPreferences.CHAT_DENSITY_COMPACT: "紧凑",
		ClientPreferences.CHAT_DENSITY_STANDARD: "标准",
		ClientPreferences.CHAT_DENSITY_SPACIOUS: "舒展",
	},
}

var _assets: LocalAssetStore
var _window_system: WindowSystem
var _is_dragging_slider := false
var _preview: AppearancePreview
var _user_avatar_texture: Texture2D
var _theme_seg: SegmentedControl
var _style_seg: SegmentedControl
var _alpha_row: Control
var _alpha_slider: HSlider
var _alpha_value: Label
var _accent_swatches: ColorSwatchGroup
var _wallpaper_thumb: TextureRect
var _wallpaper_toggle: ToggleSwitch
var _wallpaper_reset: Button
var _blur_row: Control
var _blur_slider: HSlider
var _blur_value: Label
var _mask_row: Control
var _mask_slider: HSlider
var _font_dropdown: UnifiedDropdown
var _font_size_seg: SegmentedControl
var _density_seg: SegmentedControl
var _thumb_seg: SegmentedControl
var _motion_toggle: ToggleSwitch
var _wallpaper_picker: FileDialog


func setup_appearance(
	preferences: ClientPreferences, local_assets: LocalAssetStore = null, window_system: WindowSystem = null
) -> void:
	_assets = local_assets
	_window_system = window_system
	configure_preferences(preferences)


func set_ui_style(style: UiStyleController) -> void:
	if _ui_style != null and _ui_style.style_changed.is_connected(_on_external_style_changed):
		_ui_style.style_changed.disconnect(_on_external_style_changed)
	super.set_ui_style(style)
	if _ui_style != null:
		_ui_style.style_changed.connect(_on_external_style_changed)


func _on_external_style_changed() -> void:
	if _has_built_ui and not _is_committing and not is_dirty():
		refresh_from_preferences()


func get_page_section() -> String:
	return PREFERENCE_SECTION


func get_page_title() -> String:
	return "外观与主题"


func get_preference_keys() -> Array[String]:
	var keys: Array[String] = []
	var section: Dictionary = ClientPreferences.SECTIONS.get(PREFERENCE_SECTION, {})
	keys.assign(section.keys())
	return keys


func is_appearance_dirty() -> bool:
	return is_dirty()


func discard_appearance() -> void:
	discard_changes()


func save_appearance() -> Dictionary:
	return save_changes()


func apply_theme_palette(palette: Dictionary, is_dark: bool) -> void:
	super.apply_theme_palette(palette, is_dark)
	if not _has_built_ui:
		return
	var deep: Color = palette.get("deep", Tokens.ACCENT_DEEP)
	for segment: SegmentedControl in [_theme_seg, _style_seg, _font_size_seg, _density_seg, _thumb_seg]:
		segment.apply_palette(deep, is_dark)
	_accent_swatches.set_dark(is_dark)
	_sync_dependencies_and_preview()


func set_user_avatar(texture: Texture2D) -> void:
	_user_avatar_texture = texture
	if _preview != null:
		_preview.set_user_avatar(texture)


func _build_ui() -> void:
	var reset_button := Button.new()
	reset_button.text = "恢复本页默认"
	reset_button.custom_minimum_size = RESET_BUTTON_SIZE
	reset_button.theme_type_variation = &"SettingsButton"
	reset_button.add_theme_font_size_override("font_size", Tokens.FONT_SETTINGS_HELP)
	reset_button.pressed.connect(_on_reset_defaults_pressed)
	add_child(
		SettingsUiFactory.make_header(
			get_page_title(), "", SettingsUiFactory.BADGE_LOCAL, "修改会实时显示在下方预览中。", reset_button
		)
	)
	_preview = AppearancePreview.new()
	_preview.set_user_avatar(_user_avatar_texture)
	add_child(_preview)
	_build_theme_card()
	_build_color_card()
	_build_wallpaper_card()
	_build_typography_card()
	_build_motion_card()
	_wallpaper_picker = FileDialog.new()
	_wallpaper_picker.file_mode = FileDialog.FILE_MODE_OPEN_FILE
	_wallpaper_picker.access = FileDialog.ACCESS_FILESYSTEM
	_wallpaper_picker.use_native_dialog = true
	_wallpaper_picker.filters = PackedStringArray(["*.png,*.jpg,*.jpeg,*.webp ; 图片文件"])
	_wallpaper_picker.file_selected.connect(_on_wallpaper_file_selected)
	add_child(_wallpaper_picker)


func _build_theme_card() -> void:
	var card: SettingsUiFactory.CardParts = SettingsUiFactory.make_card("主题")
	add_child(card.card)
	_theme_seg = _make_segment(PreferenceKey.THEME_MODE)
	SettingsUiFactory.add_row(card.body, "主题模式", "", [_theme_seg])
	_style_seg = _make_segment(PreferenceKey.UI_STYLE)
	SettingsUiFactory.add_row(card.body, "界面风格", "", [_style_seg])
	_alpha_slider = _make_slider(PreferenceKey.CRYSTAL_ALPHA, PERCENT_SCALE)
	_alpha_value = _make_value_label()
	_alpha_row = SettingsUiFactory.add_row(card.body, "清透透明度", "仅在「清透」风格下可调", [_alpha_slider, _alpha_value])


func _build_color_card() -> void:
	var card: SettingsUiFactory.CardParts = SettingsUiFactory.make_card("色彩")
	add_child(card.card)
	_accent_swatches = _make_accent_swatches()
	SettingsUiFactory.add_row(card.body, "强调色", "", [_accent_swatches])


func _build_wallpaper_card() -> void:
	var card: SettingsUiFactory.CardParts = SettingsUiFactory.make_card("聊天背景")
	add_child(card.card)
	_wallpaper_thumb = TextureRect.new()
	_wallpaper_thumb.custom_minimum_size = WALLPAPER_THUMB_SIZE
	_wallpaper_thumb.expand_mode = TextureRect.EXPAND_IGNORE_SIZE
	_wallpaper_thumb.stretch_mode = TextureRect.STRETCH_KEEP_ASPECT_COVERED
	var pick_button := Button.new()
	pick_button.text = "选择图片"
	pick_button.custom_minimum_size = PICK_BUTTON_SIZE
	pick_button.theme_type_variation = &"SettingsButton"
	pick_button.pressed.connect(_on_choose_wallpaper_pressed)
	_wallpaper_reset = Button.new()
	_wallpaper_reset.text = "恢复默认"
	_wallpaper_reset.custom_minimum_size = RESET_WALLPAPER_SIZE
	_wallpaper_reset.theme_type_variation = &"SettingsButton"
	_wallpaper_reset.pressed.connect(_on_reset_wallpaper_pressed)
	_wallpaper_toggle = ToggleSwitch.new()
	_wallpaper_toggle.toggled.connect(
		func(is_on: bool) -> void: _on_preference_selected(is_on, PreferenceKey.CHAT_WALLPAPER_ENABLED)
	)
	SettingsUiFactory.add_row(
		card.body,
		"自定义壁纸",
		"使用本地图片作为聊天区背景，可随时恢复默认",
		[pick_button, _wallpaper_reset, _wallpaper_toggle],
		_wallpaper_thumb
	)
	_blur_slider = _make_slider(PreferenceKey.CHAT_WALLPAPER_BLUR)
	_blur_value = _make_value_label()
	_blur_row = SettingsUiFactory.add_row(card.body, "背景模糊", "", [_blur_slider, _blur_value])
	var dark_label := Label.new()
	dark_label.text = "暗"
	dark_label.add_theme_font_size_override("font_size", Tokens.FONT_SETTINGS_BADGE)
	_mask_slider = _make_slider(PreferenceKey.CHAT_WALLPAPER_MASK)
	var light_label := Label.new()
	light_label.text = "亮"
	light_label.add_theme_font_size_override("font_size", Tokens.FONT_SETTINGS_BADGE)
	_mask_row = SettingsUiFactory.add_row(card.body, "亮暗遮罩", "让气泡里的文字保持足够对比度", [dark_label, _mask_slider, light_label])


func _build_typography_card() -> void:
	var card: SettingsUiFactory.CardParts = SettingsUiFactory.make_card("字体与排版")
	add_child(card.card)
	_font_dropdown = DROPDOWN_SCENE.instantiate() as UnifiedDropdown
	_font_dropdown.custom_minimum_size = FONT_DROPDOWN_SIZE
	var error := _font_dropdown.set_items(
		_make_options(PreferenceKey.FONT_FAMILY, OPTION_LABELS.get(PreferenceKey.FONT_FAMILY, {}))
	)
	if error != OK:
		_font_dropdown.disabled = true
		push_error("外观设置字体选项无效：%s" % error_string(error))
	_font_dropdown.activated.connect(func(id: String) -> void: _on_preference_selected(id, PreferenceKey.FONT_FAMILY))
	SettingsUiFactory.add_row(card.body, "字体", "", [_font_dropdown])
	_font_size_seg = _make_segment(PreferenceKey.CHAT_FONT_SIZE)
	SettingsUiFactory.add_row(card.body, "聊天字号", "", [_font_size_seg])
	_density_seg = _make_segment(PreferenceKey.CHAT_DENSITY)
	SettingsUiFactory.add_row(card.body, "排版密度", "气泡之间的间距", [_density_seg])
	_thumb_seg = _make_segment(PreferenceKey.IMAGE_THUMB_MAX, " px")
	SettingsUiFactory.add_row(card.body, "图片缩略图上限", "聊天中图片预览的最大边长", [_thumb_seg])


func _build_motion_card() -> void:
	var card: SettingsUiFactory.CardParts = SettingsUiFactory.make_card("")
	add_child(card.card)
	_motion_toggle = ToggleSwitch.new()
	_motion_toggle.toggled.connect(
		func(is_on: bool) -> void: _on_preference_selected(is_on, PreferenceKey.REDUCED_MOTION)
	)
	SettingsUiFactory.add_row(card.body, "减弱动态效果", "减少过渡动画和弹出效果", [_motion_toggle])


func _make_segment(key: String, suffix: String = "") -> SegmentedControl:
	var segment := SegmentedControl.new()
	segment.set_items(_make_options(key, OPTION_LABELS.get(key, {}), suffix))
	segment.segment_selected.connect(_on_preference_selected.bind(key))
	return segment


func _make_accent_swatches() -> ColorSwatchGroup:
	var items: Array[Dictionary] = []
	for preset: Variant in ClientPreferences.OPTIONS.get(PreferenceKey.ACCENT_PRESET, []):
		var id := str(preset)
		var color := ClientPreferences.get_accent_swatch_color(id)
		items.append({
			"id": id,
			"label": "#" + color.to_html(false).to_upper(),
			"color": "#" + color.to_html(false),
		})
	var night_id := ClientPreferences.THEME_NIGHT_ACCENT
	var night_color := ClientPreferences.NIGHT_ACCENT_SWATCH
	items.append({
		"id": night_id,
		"label": "#" + night_color.to_html(false).to_upper(),
		"color": "#" + night_color.to_html(false),
	})
	var swatches := ColorSwatchGroup.new()
	swatches.set_swatches(items)
	swatches.swatch_selected.connect(_on_accent_selected)
	swatches.swatch_pressed.connect(_on_accent_swatch_pressed)
	return swatches


func _make_slider(key: String, scale: float = 1.0) -> HSlider:
	var slider := HSlider.new()
	var limits: Array = ClientPreferences.RANGES.get(key, [])
	slider.min_value = float(limits[0]) * scale
	slider.max_value = float(limits[1]) * scale
	slider.step = 1.0
	slider.value = float(_get_default_value(key)) * scale
	slider.custom_minimum_size = SLIDER_SIZE
	slider.value_changed.connect(_on_slider_value_changed.bind(key, scale))
	slider.drag_started.connect(_on_slider_drag_started)
	slider.drag_ended.connect(_on_slider_drag_ended)
	return slider


func _make_value_label() -> Label:
	var label := Label.new()
	label.custom_minimum_size = Vector2(VALUE_LABEL_WIDTH, 0)
	label.add_theme_font_size_override("font_size", Tokens.FONT_SETTINGS_HELP)
	return label


func _sync_controls() -> void:
	_theme_seg.set_selected_id(str(_get_draft_value(PreferenceKey.THEME_MODE)))
	_style_seg.set_selected_id(str(_get_draft_value(PreferenceKey.UI_STYLE)))
	_alpha_slider.set_value_no_signal(float(_get_draft_value(PreferenceKey.CRYSTAL_ALPHA)) * PERCENT_SCALE)
	_accent_swatches.set_selected_id(_get_active_draft_theme_id())
	_wallpaper_toggle.set_pressed_no_signal(bool(_get_draft_value(PreferenceKey.CHAT_WALLPAPER_ENABLED)))
	_blur_slider.set_value_no_signal(float(_get_draft_value(PreferenceKey.CHAT_WALLPAPER_BLUR)))
	_mask_slider.set_value_no_signal(float(_get_draft_value(PreferenceKey.CHAT_WALLPAPER_MASK)))
	_font_dropdown.set_selected_id(str(_get_draft_value(PreferenceKey.FONT_FAMILY)))
	_font_size_seg.set_selected_id(int(_get_draft_value(PreferenceKey.CHAT_FONT_SIZE)))
	_density_seg.set_selected_id(str(_get_draft_value(PreferenceKey.CHAT_DENSITY)))
	_thumb_seg.set_selected_id(int(_get_draft_value(PreferenceKey.IMAGE_THUMB_MAX)))
	_motion_toggle.set_pressed_no_signal(bool(_get_draft_value(PreferenceKey.REDUCED_MOTION)))
	_sync_slider_labels()
	_sync_wallpaper_texture()
	_sync_dependencies_and_preview()


func _sync_slider_labels() -> void:
	_alpha_value.text = "%d%%" % roundi(float(_get_draft_value(PreferenceKey.CRYSTAL_ALPHA)) * PERCENT_SCALE)
	_blur_value.text = "%d px" % int(_get_draft_value(PreferenceKey.CHAT_WALLPAPER_BLUR))


func _sync_wallpaper_texture() -> void:
	if _wallpaper_thumb == null:
		return
	var path := str(_get_draft_value(PreferenceKey.CHAT_WALLPAPER_PATH))
	var texture: Texture2D = _assets.load_texture(path) if _assets != null and not path.is_empty() else null
	_preview.set_wallpaper_texture(texture)
	_wallpaper_thumb.texture = _preview.get_wallpaper_display_texture()
	_wallpaper_reset.disabled = path.is_empty()


func _sync_dependencies_and_preview() -> void:
	SettingsUiFactory.set_row_disabled(_alpha_row, str(_get_draft_value(PreferenceKey.UI_STYLE)) != STYLE_CRYSTAL)
	var is_wallpaper_enabled := bool(_get_draft_value(PreferenceKey.CHAT_WALLPAPER_ENABLED))
	SettingsUiFactory.set_row_disabled(_blur_row, not is_wallpaper_enabled)
	SettingsUiFactory.set_row_disabled(_mask_row, not is_wallpaper_enabled)
	var is_preview_dark := _is_draft_dark()
	var palette := (
		ClientPreferences.get_night_accent_palette()
		if is_preview_dark
		else ClientPreferences.get_accent_palette(str(_get_draft_value(PreferenceKey.ACCENT_PRESET)))
	)
	_accent_swatches.set_selected_id(_get_active_draft_theme_id())
	_preview.update_preview(_draft, palette, is_preview_dark)


# value 只接受 ClientPreferences 对应键定义的 String / bool / int / float 值。
func _on_preference_selected(value: Variant, key: String) -> void:
	if key == PreferenceKey.THEME_MODE:
		_on_theme_mode_selected(str(value))
		return
	_set_draft(key, value)
	if _has_built_ui and not _is_syncing_controls:
		_sync_dependencies_and_preview()


func _is_draft_dark() -> bool:
	var mode := str(_get_draft_value(PreferenceKey.THEME_MODE))
	if mode == THEME_DARK:
		return true
	return mode == THEME_SYSTEM and _window_system != null and _window_system.is_dark_mode()


func _get_active_draft_theme_id() -> String:
	if _is_draft_dark():
		return ClientPreferences.THEME_NIGHT_ACCENT
	return str(_get_draft_value(PreferenceKey.ACCENT_PRESET))


func _on_theme_mode_selected(mode: String) -> void:
	if _ui_style != null and _theme_seg != null:
		_ui_style.set_transition_origin(get_viewport(), _theme_seg.get_global_rect().get_center())
	_set_draft(PreferenceKey.THEME_MODE, mode)
	if _has_built_ui and not _is_syncing_controls:
		_sync_dependencies_and_preview()


func _on_accent_swatch_pressed(_id: String, global_center: Vector2) -> void:
	if _ui_style != null:
		_ui_style.set_transition_origin(get_viewport(), global_center)


func _on_accent_selected(id: String) -> void:
	var updates: Dictionary = {}
	if id == ClientPreferences.THEME_NIGHT_ACCENT:
		updates[PreferenceKey.THEME_MODE] = THEME_DARK
	else:
		updates[PreferenceKey.ACCENT_PRESET] = id
		updates[PreferenceKey.THEME_MODE] = THEME_LIGHT
	_set_drafts(updates)
	if _has_built_ui and not _is_syncing_controls:
		_sync_dependencies_and_preview()


func _on_slider_value_changed(value: float, key: String, scale: float) -> void:
	if _is_syncing_controls or _prefs == null:
		return
	var normalized: Variant = roundi(value) if scale == 1.0 else snappedf(value / scale, 1.0 / scale)
	_draft[key] = normalized
	_sync_slider_labels()
	if not _is_dragging_slider:
		_sync_dependencies_and_preview()
		commit_draft()


func _on_slider_drag_started() -> void:
	_is_dragging_slider = true


func _on_slider_drag_ended(has_value_changed: bool) -> void:
	_is_dragging_slider = false
	if has_value_changed:
		_sync_dependencies_and_preview()
		commit_draft()


func _on_choose_wallpaper_pressed() -> void:
	_wallpaper_picker.popup_centered_ratio(PICKER_RATIO)


func _on_wallpaper_file_selected(path: String) -> void:
	if _assets == null:
		return
	var result := _assets.import_image(WALLPAPER_SLOT, path)
	if not bool(result.get("ok", false)):
		var limit := ClientLog.format_storage_bytes(ImageAttachment.MAX_BYTES)
		ErrorDialog.present(self, "壁纸图片无法读取或格式不支持（需 PNG/JPG/WebP 且不超过 %s）。" % limit)
		return
	_draft[PreferenceKey.CHAT_WALLPAPER_PATH] = str(result.get("path", ""))
	_draft[PreferenceKey.CHAT_WALLPAPER_ENABLED] = true
	_sync_controls()
	commit_draft()


func _on_reset_wallpaper_pressed() -> void:
	_draft[PreferenceKey.CHAT_WALLPAPER_PATH] = _get_default_value(PreferenceKey.CHAT_WALLPAPER_PATH)
	_draft[PreferenceKey.CHAT_WALLPAPER_ENABLED] = _get_default_value(PreferenceKey.CHAT_WALLPAPER_ENABLED)
	_sync_controls()
	commit_draft()


func _on_reset_defaults_pressed() -> void:
	for key: String in get_preference_keys():
		_draft[key] = _get_default_value(key)
	_sync_controls()
	commit_draft()
