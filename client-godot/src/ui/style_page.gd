extends Control
## 外观与主题设置页：实时预览、主题模式、界面风格与清透透明度、色彩预设、聊天背景壁纸、字体与排版、动效。

signal dirty_changed

const Builder = preload("res://src/ui/setting_row_builder.gd")
const SegmentedControl = preload("res://src/ui/segmented_control.gd")
const ColorSwatchGroup = preload("res://src/ui/color_swatch_group.gd")
const AppearancePreview = preload("res://src/ui/appearance_preview.gd")
const ToggleSwitch = preload("res://src/ui/toggle_switch.gd")
const ErrorDialog = preload("res://src/ui/error_dialog.gd")
const DropdownScene = preload("res://scenes/ui/components/unified_dropdown.tscn")
const UiMotion = preload("res://src/ui/ui_motion.gd")

const PREF_KEYS := [
	"theme_mode", "ui_style", "crystal_alpha", "icon_style",
	"accent_preset", "bubble_me_color", "bubble_role_color",
	"chat_wallpaper_enabled", "chat_wallpaper_path", "chat_wallpaper_blur", "chat_wallpaper_mask",
	"font_family", "chat_font_size", "chat_density", "image_thumb_max", "reduced_motion",
]

const ACCENT_PALETTES := {
	"tianyi": {"accent": Color("66ccff"), "hover": Color("4dc2ff"), "deep": Color("1278ad"), "soft": Color("e6f6ff")},
	"aling": {"accent": Color("ee0000"), "hover": Color("d40000"), "deep": Color("b30000"), "soft": Color("ffebeb")},
	"yanhe": {"accent": Color("00ffcc"), "hover": Color("00e0b4"), "deep": Color("008f73"), "soft": Color("e6fff9")},
	"longya": {"accent": Color("006666"), "hover": Color("005252"), "deep": Color("004d4d"), "soft": Color("e6f4f4")},
	"moke": {"accent": Color("0080ff"), "hover": Color("006ee6"), "deep": Color("0059b3"), "soft": Color("e6f2ff")},
	"qingxian": {"accent": Color("ffff00"), "hover": Color("e6d900"), "deep": Color("8f7a00"), "soft": Color("fffde6")},
}

var _ui_style: RefCounted
var _prefs: RefCounted
var _assets: RefCounted
var _ui_style_pending := {}
var _draft := {}
var _modern_built := false
var _preview: AppearancePreview
var _theme_seg: SegmentedControl
var _style_seg: SegmentedControl
var _alpha_row: Control
var _alpha_slider: HSlider
var _alpha_val: Label
var _icon_seg: SegmentedControl
var _accent_swatches: ColorSwatchGroup
var _me_swatches: ColorSwatchGroup
var _role_swatches: ColorSwatchGroup
var _wp_thumb: TextureRect
var _wp_toggle: ToggleSwitch
var _wp_reset_btn: Button
var _blur_row: Control
var _blur_slider: HSlider
var _blur_val: Label
var _mask_row: Control
var _mask_slider: HSlider
var _font_dropdown: Button
var _fs_seg: SegmentedControl
var _density_seg: SegmentedControl
var _thumb_seg: SegmentedControl
var _motion_toggle: ToggleSwitch
var _wp_picker: FileDialog


func _ready() -> void:
	_build_modern_ui()
	_initialize_ui_style()
	UiMotion.bind_interactive_cursors(self)


func set_ui_style(ui_style: RefCounted) -> void:
	_ui_style = ui_style
	if is_node_ready() and _ui_style != null:
		_initialize_ui_style()


func setup_personalization(preferences: RefCounted, local_assets: RefCounted = null) -> void:
	_prefs = preferences
	_assets = local_assets
	if is_node_ready():
		refresh_from_preferences()


func _build_modern_ui() -> void:
	if _modern_built:
		return
	_modern_built = true
	var col := get_node("Column") as VBoxContainer
	col.add_theme_constant_override("separation", 12)
	(col.get_node("Title") as Control).visible = false
	(col.get_node("StyleCard") as Control).visible = false
	var reset_btn := Button.new()
	reset_btn.text = "恢复本页默认"
	reset_btn.custom_minimum_size = Vector2(104, 30)
	reset_btn.theme_type_variation = &"SettingsButton"
	reset_btn.add_theme_font_size_override("font_size", 12)
	reset_btn.pressed.connect(_reset_appearance_defaults)
	col.add_child(Builder.make_header("外观与主题", "本机", "local", "修改会实时显示在下方预览中。", reset_btn))
	_preview = AppearancePreview.new()
	col.add_child(_preview)
	_build_theme_card(col)
	_build_color_card(col)
	_build_wallpaper_card(col)
	_build_typography_card(col)
	_build_motion_card(col)
	_wp_picker = FileDialog.new()
	_wp_picker.file_mode = FileDialog.FILE_MODE_OPEN_FILE
	_wp_picker.access = FileDialog.ACCESS_FILESYSTEM
	_wp_picker.use_native_dialog = true
	_wp_picker.filters = PackedStringArray(["*.png,*.jpg,*.jpeg,*.webp ; 图片文件"])
	_wp_picker.file_selected.connect(_on_wallpaper_selected)
	_wp_picker.canceled.connect(_wp_picker.hide)
	add_child(_wp_picker)


func _build_theme_card(col: VBoxContainer) -> void:
	var card := Builder.make_card("主题")
	col.add_child(card.card)
	_theme_seg = SegmentedControl.new()
	_theme_seg.set_items([{"id": "light", "label": "浅色"}, {"id": "dark", "label": "深色"}, {"id": "system", "label": "跟随系统"}])
	_theme_seg.selected.connect(func(v): _set_draft("theme_mode", str(v)))
	Builder.add_row(card.body, "主题模式", "夜间长时间聊天建议使用深色", [_theme_seg])
	_style_seg = SegmentedControl.new()
	_style_seg.name = "StyleSegmented"
	_style_seg.set_items([{"id": "flat", "label": "扁平"}, {"id": "crystal", "label": "清透"}])
	_style_seg.selected.connect(func(v): _on_style_mode_picked(str(v)))
	Builder.add_row(card.body, "界面风格", "", [_style_seg])
	_alpha_slider = _make_slider(40.0, 95.0, 72.0)
	_alpha_slider.value_changed.connect(func(v):
		_alpha_val.text = "%d%%" % roundi(v)
		_set_draft("crystal_alpha", snappedf(v / 100.0, 0.01)))
	_alpha_val = _make_val_label("72%")
	_alpha_row = Builder.add_row(card.body, "清透透明度", "仅在「清透」风格下可调", [_alpha_slider, _alpha_val])
	_icon_seg = SegmentedControl.new()
	_icon_seg.name = "IconSegmented"
	_icon_seg.set_items([{"id": "svg", "label": "线性 SVG"}, {"id": "emoji", "label": "Emoji"}])
	_icon_seg.selected.connect(func(v): _on_icon_mode_picked(str(v)))
	Builder.add_row(card.body, "图标风格", "", [_icon_seg])


func _build_color_card(col: VBoxContainer) -> void:
	var card := Builder.make_card("色彩")
	col.add_child(card.card)
	_accent_swatches = ColorSwatchGroup.new()
	_accent_swatches.set_swatches([
		{"id": "tianyi", "label": "66ccff", "color": "#66ccff"},
		{"id": "aling", "label": "ee0000", "color": "#ee0000"},
		{"id": "yanhe", "label": "00ffcc", "color": "#00ffcc"},
		{"id": "longya", "label": "006666", "color": "#006666"},
		{"id": "moke", "label": "0080ff", "color": "#0080ff"},
		{"id": "qingxian", "label": "ffff00", "color": "#ffff00"},
	])
	_accent_swatches.selected.connect(func(id): _set_draft("accent_preset", id))
	Builder.add_row(card.body, "强调色", "按钮、开关和选中状态的颜色", [_accent_swatches])
	_me_swatches = ColorSwatchGroup.new()
	_me_swatches.set_swatches([
		{"id": "#cbe9ff", "label": "天依浅蓝", "color": "#cbe9ff"},
		{"id": "#ffe1c2", "label": "暖杏", "color": "#ffe1c2"},
		{"id": "#d6f0df", "label": "薄荷绿", "color": "#d6f0df"},
		{"id": "#f9d9e4", "label": "浅樱粉", "color": "#f9d9e4"},
	])
	_me_swatches.selected.connect(func(id): _set_draft("bubble_me_color", id))
	Builder.add_row(card.body, "我的气泡", "", [_me_swatches])
	_role_swatches = ColorSwatchGroup.new()
	_role_swatches.set_swatches([
		{"id": "#f2f7fb", "label": "云雾蓝", "color": "#f2f7fb"},
		{"id": "#ffffff", "label": "纯白", "color": "#ffffff"},
		{"id": "#f5efe6", "label": "暖纸白", "color": "#f5efe6"},
		{"id": "#eef1f3", "label": "素灰", "color": "#eef1f3"},
	])
	_role_swatches.selected.connect(func(id): _set_draft("bubble_role_color", id))
	Builder.add_row(card.body, "天依的气泡", "", [_role_swatches])


func _build_wallpaper_card(col: VBoxContainer) -> void:
	var card := Builder.make_card("聊天背景")
	col.add_child(card.card)
	_wp_thumb = TextureRect.new()
	_wp_thumb.custom_minimum_size = Vector2(64, 42)
	_wp_thumb.expand_mode = TextureRect.EXPAND_IGNORE_SIZE
	_wp_thumb.stretch_mode = TextureRect.STRETCH_KEEP_ASPECT_COVERED
	var pick := Button.new()
	pick.text = "选择图片"
	pick.custom_minimum_size = Vector2(82, 32)
	pick.theme_type_variation = &"SettingsButton"
	pick.pressed.connect(func(): _wp_picker.popup_centered_ratio(0.6))
	_wp_reset_btn = Button.new()
	_wp_reset_btn.text = "恢复默认"
	_wp_reset_btn.custom_minimum_size = Vector2(76, 32)
	_wp_reset_btn.theme_type_variation = &"SettingsButton"
	_wp_reset_btn.pressed.connect(_reset_wallpaper)
	_wp_toggle = ToggleSwitch.new()
	_wp_toggle.toggled.connect(func(on): _set_draft("chat_wallpaper_enabled", on))
	Builder.add_row(card.body, "自定义壁纸", "使用本地图片作为聊天区背景，可随时恢复默认", [pick, _wp_reset_btn, _wp_toggle], _wp_thumb)
	_blur_slider = _make_slider(0.0, 20.0, 6.0)
	_blur_slider.value_changed.connect(func(v):
		_blur_val.text = "%d px" % roundi(v)
		_set_draft("chat_wallpaper_blur", roundi(v)))
	_blur_val = _make_val_label("6 px")
	_blur_row = Builder.add_row(card.body, "背景模糊", "", [_blur_slider, _blur_val])
	var dark_lbl := Label.new()
	dark_lbl.text = "暗"
	dark_lbl.add_theme_font_size_override("font_size", 11)
	_mask_slider = _make_slider(-60.0, 60.0, 35.0)
	_mask_slider.value_changed.connect(func(v): _set_draft("chat_wallpaper_mask", roundi(v)))
	var light_lbl := Label.new()
	light_lbl.text = "亮"
	light_lbl.add_theme_font_size_override("font_size", 11)
	_mask_row = Builder.add_row(card.body, "亮暗遮罩", "让气泡里的文字保持足够对比度", [dark_lbl, _mask_slider, light_lbl])


func _build_typography_card(col: VBoxContainer) -> void:
	var card := Builder.make_card("字体与排版")
	col.add_child(card.card)
	_font_dropdown = DropdownScene.instantiate() as Button
	_font_dropdown.custom_minimum_size = Vector2(210, 34)
	_font_dropdown.set_items([
		{"id": "default", "label": "系统默认（微软雅黑 UI）"},
		{"id": "yahei", "label": "微软雅黑"},
		{"id": "simhei", "label": "黑体"},
		{"id": "kaiti", "label": "楷体"},
		{"id": "fangsong", "label": "仿宋"},
		{"id": "consolas", "label": "等宽字体（Consolas）"},
	])
	_font_dropdown.activated.connect(func(id):
		_font_dropdown.set_selected_id(str(id))
		_set_draft("font_family", str(id)))
	Builder.add_row(card.body, "字体", "", [_font_dropdown])
	_fs_seg = SegmentedControl.new()
	_fs_seg.set_items([{"id": 13, "label": "小"}, {"id": 14, "label": "标准"}, {"id": 16, "label": "大"}])
	_fs_seg.selected.connect(func(v): _set_draft("chat_font_size", int(v)))
	Builder.add_row(card.body, "聊天字号", "", [_fs_seg])
	_density_seg = SegmentedControl.new()
	_density_seg.set_items([{"id": "compact", "label": "紧凑"}, {"id": "standard", "label": "标准"}, {"id": "spacious", "label": "舒展"}])
	_density_seg.selected.connect(func(v): _set_draft("chat_density", str(v)))
	Builder.add_row(card.body, "排版密度", "气泡之间的间距", [_density_seg])
	_thumb_seg = SegmentedControl.new()
	_thumb_seg.set_items([{"id": 180, "label": "180 px"}, {"id": 250, "label": "250 px"}, {"id": 320, "label": "320 px"}])
	_thumb_seg.selected.connect(func(v): _set_draft("image_thumb_max", int(v)))
	Builder.add_row(card.body, "图片缩略图上限", "聊天中图片预览的最大边长", [_thumb_seg])


func _build_motion_card(col: VBoxContainer) -> void:
	var card := Builder.make_card("")
	col.add_child(card.card)
	_motion_toggle = ToggleSwitch.new()
	_motion_toggle.toggled.connect(func(on): _on_reduced_motion_toggled(on))
	Builder.add_row(card.body, "减弱动态效果", "减少过渡动画和弹出效果", [_motion_toggle])


func _make_slider(min_v: float, max_v: float, val: float) -> HSlider:
	var slider := HSlider.new()
	slider.min_value = min_v
	slider.max_value = max_v
	slider.step = 1.0
	slider.value = val
	slider.custom_minimum_size = Vector2(168, 24)
	return slider


func _make_val_label(text: String) -> Label:
	var lbl := Label.new()
	lbl.text = text
	lbl.custom_minimum_size = Vector2(42, 0)
	lbl.add_theme_font_size_override("font_size", 12)
	return lbl


func _initialize_ui_style() -> void:
	if _ui_style == null:
		return
	if not has_node("%UiStylePresets") or not has_node("%IconStylePresets"):
		return
	_sync_ui_style_controls(_ui_style.ui_style, _ui_style.icon_style, _reduced_motion_value(), _default_preview_image_value())
	var style_selected := _on_ui_style_selected.bind("style")
	var icons_selected := _on_ui_style_selected.bind("icons")
	if not %UiStylePresets.activated.is_connected(style_selected):
		%UiStylePresets.activated.connect(style_selected)
	if not %IconStylePresets.activated.is_connected(icons_selected):
		%IconStylePresets.activated.connect(icons_selected)
	if has_node("%ReducedMotion") and not %ReducedMotion.toggled.is_connected(_on_reduced_motion_toggled):
		%ReducedMotion.toggled.connect(_on_reduced_motion_toggled)
	if has_node("%DefaultPreviewImage") and not %DefaultPreviewImage.toggled.is_connected(_on_default_preview_toggled):
		%DefaultPreviewImage.toggled.connect(_on_default_preview_toggled)
	refresh_from_preferences()


func refresh_from_preferences() -> void:
	_draft = _current_saved_appearance()
	_sync_modern_controls()


func _current_saved_appearance() -> Dictionary:
	var state := {
		"theme_mode": "light",
		"ui_style": _ui_style.ui_style if _ui_style != null else "flat",
		"crystal_alpha": 0.72,
		"icon_style": _ui_style.icon_style if _ui_style != null else "svg",
		"accent_preset": "tianyi",
		"bubble_me_color": "#cbe9ff",
		"bubble_role_color": "#f2f7fb",
		"chat_wallpaper_enabled": false,
		"chat_wallpaper_path": "",
		"chat_wallpaper_blur": 6,
		"chat_wallpaper_mask": 35,
		"font_family": "default",
		"chat_font_size": 14,
		"chat_density": "standard",
		"image_thumb_max": 250,
		"reduced_motion": _reduced_motion_value(),
	}
	if _prefs != null:
		for key in PREF_KEYS:
			state[key] = _prefs.get_value(key)
	return state


func _sync_modern_controls() -> void:
	if not _modern_built:
		return
	_theme_seg.set_selected_id(str(_draft.get("theme_mode", "light")))
	_style_seg.set_selected_id(str(_draft.get("ui_style", "flat")))
	var alpha_pct := roundi(float(_draft.get("crystal_alpha", 0.72)) * 100.0)
	_alpha_slider.set_value_no_signal(float(alpha_pct))
	_alpha_val.text = "%d%%" % alpha_pct
	_icon_seg.set_selected_id(str(_draft.get("icon_style", "svg")))
	_accent_swatches.set_selected_id(str(_draft.get("accent_preset", "tianyi")))
	_me_swatches.set_selected_id(str(_draft.get("bubble_me_color", "#cbe9ff")))
	_role_swatches.set_selected_id(str(_draft.get("bubble_role_color", "#f2f7fb")))
	_wp_toggle.set_pressed_no_signal(bool(_draft.get("chat_wallpaper_enabled", false)))
	var blur := int(_draft.get("chat_wallpaper_blur", 6))
	_blur_slider.set_value_no_signal(float(blur))
	_blur_val.text = "%d px" % blur
	_mask_slider.set_value_no_signal(float(int(_draft.get("chat_wallpaper_mask", 35))))
	_font_dropdown.set_selected_id(str(_draft.get("font_family", "default")))
	_fs_seg.set_selected_id(int(_draft.get("chat_font_size", 14)))
	_density_seg.set_selected_id(str(_draft.get("chat_density", "standard")))
	_thumb_seg.set_selected_id(int(_draft.get("image_thumb_max", 250)))
	_motion_toggle.set_pressed_no_signal(bool(_draft.get("reduced_motion", false)))
	_sync_wallpaper_texture()
	_sync_dependencies_and_preview()


func _sync_wallpaper_texture() -> void:
	var path := str(_draft.get("chat_wallpaper_path", ""))
	var tex: Texture2D = _assets.load_texture(path) if (_assets != null and not path.is_empty()) else null
	_preview.set_wallpaper_texture(tex)
	_wp_thumb.texture = tex if tex != null else _preview._default_gradient
	_wp_reset_btn.disabled = path.is_empty()


func _sync_dependencies_and_preview() -> void:
	var is_crystal := str(_draft.get("ui_style", "flat")) == "crystal"
	Builder.set_row_disabled(_alpha_row, not is_crystal)
	var wp_on := bool(_draft.get("chat_wallpaper_enabled", false))
	Builder.set_row_disabled(_blur_row, not wp_on)
	Builder.set_row_disabled(_mask_row, not wp_on)
	var palette: Dictionary = ACCENT_PALETTES.get(str(_draft.get("accent_preset", "tianyi")), ACCENT_PALETTES.tianyi)
	var mode := str(_draft.get("theme_mode", "light"))
	var preview_dark: bool = mode == "dark" or (mode == "system" and _ui_style != null and _ui_style.has_method("is_dark") and bool(_ui_style.is_dark()))
	_preview.update_preview(_draft, palette, preview_dark)


func _on_style_mode_picked(style: String) -> void:
	_draft["ui_style"] = style
	_ui_style_pending["style"] = style
	%UiStylePresets.set_selected_id(style)
	_sync_dependencies_and_preview()
	dirty_changed.emit()


func _on_icon_mode_picked(icons: String) -> void:
	_draft["icon_style"] = icons
	_ui_style_pending["icons"] = icons
	%IconStylePresets.set_selected_id(icons)
	dirty_changed.emit()


func _on_wallpaper_selected(path: String) -> void:
	if _assets == null:
		return
	var res: Dictionary = _assets.import_image("chat_wallpaper", path)
	if not bool(res.get("ok", false)):
		ErrorDialog.present(self, "壁纸图片无法读取或格式不支持（需 PNG/JPG/WebP 且小于 6 MiB）。")
		return
	_draft["chat_wallpaper_path"] = str(res.get("path", ""))
	_draft["chat_wallpaper_enabled"] = true
	_wp_toggle.set_pressed_no_signal(true)
	_sync_wallpaper_texture()
	_sync_dependencies_and_preview()
	dirty_changed.emit()


func _reset_wallpaper() -> void:
	_draft["chat_wallpaper_path"] = ""
	_draft["chat_wallpaper_enabled"] = false
	_wp_toggle.set_pressed_no_signal(false)
	_sync_wallpaper_texture()
	_sync_dependencies_and_preview()
	dirty_changed.emit()


func _reset_appearance_defaults() -> void:
	var defaults := {
		"theme_mode": "light", "ui_style": "flat", "crystal_alpha": 0.72, "icon_style": "svg",
		"accent_preset": "tianyi", "bubble_me_color": "#cbe9ff", "bubble_role_color": "#f2f7fb",
		"chat_wallpaper_enabled": false, "chat_wallpaper_path": "", "chat_wallpaper_blur": 6, "chat_wallpaper_mask": 35,
		"font_family": "default", "chat_font_size": 14, "chat_density": "standard", "image_thumb_max": 250, "reduced_motion": false,
	}
	_draft = defaults
	_ui_style_pending["style"] = "flat"
	_ui_style_pending["icons"] = "svg"
	_ui_style_pending["reduced_motion"] = false
	%UiStylePresets.set_selected_id("flat")
	%IconStylePresets.set_selected_id("svg")
	%ReducedMotion.set_pressed_no_signal(false)
	_sync_modern_controls()
	dirty_changed.emit()


func _set_draft(key: String, value: Variant) -> void:
	_draft[key] = value
	_sync_dependencies_and_preview()
	dirty_changed.emit()


func _reduced_motion_value() -> bool:
	return bool(_ui_style.reduced_motion) if _ui_style != null and "reduced_motion" in _ui_style else false


func _default_preview_image_value() -> bool:
	return bool(_ui_style.default_preview_image) if _ui_style != null and "default_preview_image" in _ui_style else true


func _sync_ui_style_controls(style: String, icons: String, reduce_motion: bool = false, preview_image: bool = true) -> void:
	var style_opts: Array = [{"id": "flat", "label": "扁平"}, {"id": "crystal", "label": "清透"}]
	var icon_opts: Array = [{"id": "svg", "label": "标准 SVG"}, {"id": "emoji", "label": "趣味 Emoji（实验性）"}]
	%UiStylePresets.set_items(style_opts)
	%IconStylePresets.set_items(icon_opts)
	%UiStylePresets.set_selected_id(style)
	%IconStylePresets.set_selected_id(icons)
	if has_node("%ReducedMotion"):
		%ReducedMotion.set_pressed_no_signal(reduce_motion)
	if has_node("%DefaultPreviewImage"):
		%DefaultPreviewImage.set_pressed_no_signal(preview_image)
	_ui_style_pending = {"style": style, "icons": icons, "reduced_motion": reduce_motion, "default_preview_image": preview_image}


func _on_ui_style_selected(id, field: String) -> void:
	if _ui_style == null:
		return
	_ui_style_pending[field] = id
	if field == "style":
		%UiStylePresets.set_selected_id(id)
		_draft["ui_style"] = str(id)
		if _modern_built:
			_style_seg.set_selected_id(str(id))
			_sync_dependencies_and_preview()
	else:
		%IconStylePresets.set_selected_id(id)
		_draft["icon_style"] = str(id)
		if _modern_built:
			_icon_seg.set_selected_id(str(id))
	dirty_changed.emit()


func _on_reduced_motion_toggled(pressed: bool) -> void:
	if _ui_style == null:
		return
	_ui_style_pending["reduced_motion"] = pressed
	_draft["reduced_motion"] = pressed
	if has_node("%ReducedMotion"):
		%ReducedMotion.set_pressed_no_signal(pressed)
	if _modern_built:
		_motion_toggle.set_pressed_no_signal(pressed)
	dirty_changed.emit()


func _on_default_preview_toggled(pressed: bool) -> void:
	if _ui_style == null:
		return
	_ui_style_pending["default_preview_image"] = pressed
	dirty_changed.emit()


func ui_style_dirty() -> bool:
	if _ui_style == null or _ui_style_pending.is_empty():
		return false
	if _ui_style_pending.get("style", "") != _ui_style.ui_style or _ui_style_pending.get("icons", "") != _ui_style.icon_style:
		return true
	if bool(_ui_style_pending.get("reduced_motion", false)) != _reduced_motion_value():
		return true
	if bool(_ui_style_pending.get("default_preview_image", true)) != _default_preview_image_value():
		return true
	return _extended_appearance_dirty()


func _extended_appearance_dirty() -> bool:
	if _prefs == null or _draft.is_empty():
		return false
	for key in PREF_KEYS:
		if _draft.get(key) != _prefs.get_value(key):
			return true
	return false


func discard_ui_style() -> void:
	if _ui_style == null:
		return
	_sync_ui_style_controls(_ui_style.ui_style, _ui_style.icon_style, _reduced_motion_value(), _default_preview_image_value())
	refresh_from_preferences()
	dirty_changed.emit()


func save_ui_style() -> Dictionary:
	if _ui_style == null or not ui_style_dirty():
		return {"ok": true, "results": []}
	var error: Error = _ui_style.save_preferences(
		_ui_style_pending.style,
		_ui_style_pending.icons,
		_ui_style_pending.get("reduced_motion", false),
		_ui_style_pending.get("default_preview_image", true)
	)
	if error == OK and _prefs != null and _extended_appearance_dirty():
		error = _prefs.save_values(_draft)
		if error == OK and _ui_style.has_method("sync_from_preferences"):
			_ui_style.sync_from_preferences(_prefs)
	var result := {"section": "ui", "id": "外观与主题", "ok": error == OK, "code": "OK" if error == OK else "本地保存失败"}
	if error != OK:
		result.message = "风格保存失败，本次仍生效，重启后恢复上次设置。"
	else:
		dirty_changed.emit()
	return {"ok": error == OK, "results": [result]}


func apply_theme_palette(palette: Dictionary, dark: bool) -> void:
	if not _modern_built:
		return
	var deep: Color = palette.get("deep", Color("1278ad"))
	Builder.apply_dark_surfaces(self, dark)
	for seg in [_theme_seg, _style_seg, _icon_seg, _fs_seg, _density_seg, _thumb_seg]:
		seg.apply_palette(deep, dark)
	for sw in [_accent_swatches, _me_swatches, _role_swatches]:
		sw.set_dark(dark)
	_sync_dependencies_and_preview()
