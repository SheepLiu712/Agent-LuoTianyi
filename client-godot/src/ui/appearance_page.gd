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
const PREFERENCE_SECTION := "appearance"
const THEME_LIGHT := "light"
const THEME_SYSTEM := "system"
const THEME_DARK := "dark"
const STYLE_CRYSTAL := "crystal"
const WALLPAPER_SLOT := "chat_wallpaper"
const PERCENT_SCALE := 100.0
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
	_bind_nodes()
	_populate_options()
	_connect_signals()


func _bind_nodes() -> void:
	_preview = %Preview as AppearancePreview
	_theme_seg = %ThemeModeSegmented as SegmentedControl
	_style_seg = %UiStyleSegmented as SegmentedControl
	_alpha_row = %CrystalAlphaRow
	_alpha_slider = %CrystalAlphaSlider
	_alpha_value = %CrystalAlphaValue
	_accent_swatches = %AccentSwatches as ColorSwatchGroup
	_wallpaper_thumb = %WallpaperThumb
	_wallpaper_reset = %ResetWallpaperButton
	_wallpaper_toggle = %WallpaperToggle as ToggleSwitch
	_blur_row = %WallpaperBlurRow
	_blur_slider = %WallpaperBlurSlider
	_blur_value = %WallpaperBlurValue
	_mask_row = %WallpaperMaskRow
	_mask_slider = %WallpaperMaskSlider
	_font_dropdown = %FontDropdown as UnifiedDropdown
	_font_size_seg = %FontSizeSegmented as SegmentedControl
	_density_seg = %DensitySegmented as SegmentedControl
	_thumb_seg = %ThumbnailSegmented as SegmentedControl
	_motion_toggle = %ReducedMotionToggle as ToggleSwitch
	_wallpaper_picker = %WallpaperPicker


func _populate_options() -> void:
	_preview.set_user_avatar(_user_avatar_texture)
	_bind_segment(_theme_seg, PreferenceKey.THEME_MODE)
	_bind_segment(_style_seg, PreferenceKey.UI_STYLE)
	_bind_segment(_font_size_seg, PreferenceKey.CHAT_FONT_SIZE)
	_bind_segment(_density_seg, PreferenceKey.CHAT_DENSITY)
	_bind_segment(_thumb_seg, PreferenceKey.IMAGE_THUMB_MAX, " px")
	_accent_swatches.set_swatches(_build_accent_swatch_items())
	_populate_font_dropdown()


func _populate_font_dropdown() -> void:
	var error := _font_dropdown.set_items(
		_make_options(PreferenceKey.FONT_FAMILY, OPTION_LABELS.get(PreferenceKey.FONT_FAMILY, {}))
	)
	if error != OK:
		_font_dropdown.disabled = true
		push_error("外观设置字体选项无效：%s" % error_string(error))


func _connect_signals() -> void:
	%HeaderResetButton.pressed.connect(_on_reset_defaults_pressed)
	_bind_slider(_alpha_slider, PreferenceKey.CRYSTAL_ALPHA, PERCENT_SCALE)
	_accent_swatches.swatch_selected.connect(_on_accent_selected)
	_accent_swatches.swatch_pressed.connect(_on_accent_swatch_pressed)
	%ChooseWallpaperButton.pressed.connect(_on_choose_wallpaper_pressed)
	_wallpaper_reset.pressed.connect(_on_reset_wallpaper_pressed)
	_wallpaper_toggle.toggled.connect(
		func(is_on: bool) -> void: _on_preference_selected(is_on, PreferenceKey.CHAT_WALLPAPER_ENABLED)
	)
	_bind_slider(_blur_slider, PreferenceKey.CHAT_WALLPAPER_BLUR)
	_bind_slider(_mask_slider, PreferenceKey.CHAT_WALLPAPER_MASK)
	_font_dropdown.activated.connect(func(id: String) -> void: _on_preference_selected(id, PreferenceKey.FONT_FAMILY))
	_motion_toggle.toggled.connect(
		func(is_on: bool) -> void: _on_preference_selected(is_on, PreferenceKey.REDUCED_MOTION)
	)
	_wallpaper_picker.file_selected.connect(_on_wallpaper_file_selected)


func _bind_segment(segment: SegmentedControl, key: String, suffix: String = "") -> void:
	segment.set_items(_make_options(key, OPTION_LABELS.get(key, {}), suffix))
	segment.segment_selected.connect(_on_preference_selected.bind(key))


func _build_accent_swatch_items() -> Array[Dictionary]:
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
	return items


func _bind_slider(slider: HSlider, key: String, scale: float = 1.0) -> void:
	var limits: Array = ClientPreferences.RANGES.get(key, [])
	slider.min_value = float(limits[0]) * scale
	slider.max_value = float(limits[1]) * scale
	slider.step = 1.0
	slider.set_value_no_signal(float(_get_default_value(key)) * scale)
	slider.value_changed.connect(_on_slider_value_changed.bind(key, scale))
	slider.drag_started.connect(_on_slider_drag_started)
	slider.drag_ended.connect(_on_slider_drag_ended)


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
	_clear_origin_if_unchanged()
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
	_clear_origin_if_unchanged()
	if _has_built_ui and not _is_syncing_controls:
		_sync_dependencies_and_preview()


func _clear_origin_if_unchanged() -> void:
	if _ui_style != null and not is_dirty():
		_ui_style.clear_transition_origin()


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
