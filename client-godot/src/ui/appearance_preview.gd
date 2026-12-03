extends PanelContainer
## Real-time live chat preview card inside the Appearance & Theme page (.pv in mockup).

const TIANYI_ICON := preload("res://assets/ui/tianyi_icon.png")
const USER_ICON := preload("res://assets/ui/user_icon.png")
const BLUR_SHADER := preload("res://assets/ui/wallpaper_blur.gdshader")
const ROUND_SHADER := preload("res://assets/ui/round_avatar.gdshader")
const Tokens = preload("res://src/ui/design_tokens.gd")
const UiStyleController = preload("res://src/application/ui_style_controller.gd")

const UI_STYLE_CRYSTAL := "crystal"
const CHAT_DENSITY_COMPACT := "compact"
const CHAT_DENSITY_SPACIOUS := "spacious"
const DEFAULT_FONT_FAMILY := "default"
const CRYSTAL_ALPHA_MIN := 0.4
const CRYSTAL_ALPHA_MAX := 0.95
const CRYSTAL_ALPHA_DEFAULT := 0.72
const HEAD_ALPHA_FLAT := 0.82
const WALLPAPER_BLUR_MIN := 0.0
const WALLPAPER_BLUR_MAX := 20.0
const WALLPAPER_MASK_MIN := -60
const WALLPAPER_MASK_MAX := 60
const WALLPAPER_BRIGHTNESS_DARK := 0.52
const PERCENT_SCALE := 100.0
const DENSITY_GAP_COMPACT := 6
const DENSITY_GAP_STANDARD := 10
const DENSITY_GAP_SPACIOUS := 16
const FONT_FAMILY_STACKS: Dictionary = {
	"yahei": ["Microsoft YaHei UI", "Microsoft YaHei", "sans-serif"],
	"simhei": ["SimHei", "Microsoft YaHei UI", "sans-serif"],
	"kaiti": ["KaiTi", "STKaiti", "serif"],
	"fangsong": ["FangSong", "STFangsong", "serif"],
	"consolas": ["Cascadia Mono", "Consolas", "Microsoft YaHei UI", "monospace"],
}
const FRAME_BG_DARK := Color("18232c")
const ROLE_BG_DARK := Color("25333e")
const ROLE_BORDER_DARK := Color("33434f")
const SUCCESS_DOT := Color("228b54")
const WALLPAPER_GRADIENT_START := Color("dff1ff")
const WALLPAPER_GRADIENT_MIDDLE := Color("ffeef6")
const WALLPAPER_GRADIENT_END := Color("d7efff")

static var _font_cache: Dictionary[String, Font] = {}

var _frame_style := StyleBoxFlat.new()
var _head_style := StyleBoxFlat.new()
var _time_style := StyleBoxFlat.new()
var _me_style := StyleBoxFlat.new()
var _role_style := StyleBoxFlat.new()
var _tag_style := StyleBoxFlat.new()
var _bg_rect: TextureRect
var _bg_mat: ShaderMaterial
var _head_title: Label
var _head_status: Label
var _tag_label: Label
var _body_col: VBoxContainer
var _time_label: Label
var _me_label: Label
var _role_label: Label
var _default_gradient: GradientTexture2D
var _user_avatar_texture: Texture2D
var _user_avatar_rect: TextureRect


func _init() -> void:
	custom_minimum_size = Vector2(0, 196)
	size_flags_horizontal = Control.SIZE_EXPAND_FILL
	clip_contents = true
	_init_styles()
	_build_tree()


func _init_styles() -> void:
	_frame_style.bg_color = Color.WHITE
	_frame_style.set_border_width_all(1)
	_frame_style.border_color = Color("dbe7f0")
	_frame_style.set_corner_radius_all(10)
	_frame_style.set_content_margin_all(0)
	add_theme_stylebox_override("panel", _frame_style)
	_head_style.bg_color = Color(1, 1, 1, 0.78)
	_head_style.border_width_bottom = 1
	_head_style.border_color = Color(0, 0, 0, 0.06)
	_head_style.content_margin_left = 14.0
	_head_style.content_margin_right = 14.0
	_head_style.content_margin_top = 8.0
	_head_style.content_margin_bottom = 8.0
	_time_style.set_corner_radius_all(10)
	_time_style.content_margin_left = 9.0
	_time_style.content_margin_right = 9.0
	_time_style.content_margin_top = 2.0
	_time_style.content_margin_bottom = 2.0
	_me_style.corner_radius_top_left = 10
	_me_style.corner_radius_top_right = 3
	_me_style.corner_radius_bottom_left = 10
	_me_style.corner_radius_bottom_right = 10
	_me_style.content_margin_left = 12.0
	_me_style.content_margin_right = 12.0
	_me_style.content_margin_top = 6.0
	_me_style.content_margin_bottom = 6.0
	_role_style.corner_radius_top_left = 3
	_role_style.corner_radius_top_right = 10
	_role_style.corner_radius_bottom_left = 10
	_role_style.corner_radius_bottom_right = 10
	_role_style.set_border_width_all(1)
	_role_style.content_margin_left = 12.0
	_role_style.content_margin_right = 12.0
	_role_style.content_margin_top = 6.0
	_role_style.content_margin_bottom = 6.0
	_tag_style.set_corner_radius_all(5)
	_tag_style.content_margin_left = 7.0
	_tag_style.content_margin_right = 7.0
	_tag_style.content_margin_top = 2.0
	_tag_style.content_margin_bottom = 2.0


func _build_tree() -> void:
	var stack := Control.new()
	stack.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	stack.size_flags_vertical = Control.SIZE_EXPAND_FILL
	stack.clip_contents = true
	add_child(stack)
	_default_gradient = _make_wallpaper_gradient()
	_bg_mat = ShaderMaterial.new()
	_bg_mat.shader = BLUR_SHADER
	_bg_rect = TextureRect.new()
	_bg_rect.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	_bg_rect.expand_mode = TextureRect.EXPAND_IGNORE_SIZE
	_bg_rect.stretch_mode = TextureRect.STRETCH_KEEP_ASPECT_COVERED
	_bg_rect.texture = _default_gradient
	_bg_rect.material = _bg_mat
	_bg_rect.visible = false
	stack.add_child(_bg_rect)
	var content := VBoxContainer.new()
	content.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	content.add_theme_constant_override("separation", 0)
	stack.add_child(content)
	content.add_child(_build_header())
	content.add_child(_build_messages())


func _make_wallpaper_gradient() -> GradientTexture2D:
	var grad := Gradient.new()
	grad.colors = PackedColorArray([
		WALLPAPER_GRADIENT_START,
		WALLPAPER_GRADIENT_MIDDLE,
		WALLPAPER_GRADIENT_END,
	])
	grad.offsets = PackedFloat32Array([0.0, 0.55, 1.0])
	var tex := GradientTexture2D.new()
	tex.gradient = grad
	tex.width = 256
	tex.height = 128
	tex.fill_from = Vector2(0.0, 0.0)
	tex.fill_to = Vector2(1.0, 1.0)
	return tex


func _build_header() -> PanelContainer:
	var head_panel := PanelContainer.new()
	head_panel.custom_minimum_size = Vector2(0, 42)
	head_panel.add_theme_stylebox_override("panel", _head_style)
	var row := HBoxContainer.new()
	row.add_theme_constant_override("separation", 8)
	head_panel.add_child(row)
	row.add_child(_make_avatar(TIANYI_ICON))
	_head_title = Label.new()
	_head_title.text = "和天依聊聊"
	_head_title.add_theme_font_size_override("font_size", 13)
	row.add_child(_head_title)
	var dot := Panel.new()
	dot.custom_minimum_size = Vector2(7, 7)
	dot.size_flags_vertical = Control.SIZE_SHRINK_CENTER
	var dbox := StyleBoxFlat.new()
	dbox.bg_color = SUCCESS_DOT
	dbox.set_corner_radius_all(4)
	dot.add_theme_stylebox_override("panel", dbox)
	row.add_child(dot)
	_head_status = Label.new()
	_head_status.text = "在线"
	_head_status.add_theme_font_size_override("font_size", 11)
	row.add_child(_head_status)
	var spacer := Control.new()
	spacer.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	row.add_child(spacer)
	var tag := PanelContainer.new()
	tag.size_flags_vertical = Control.SIZE_SHRINK_CENTER
	tag.add_theme_stylebox_override("panel", _tag_style)
	_tag_label = Label.new()
	_tag_label.text = "实时预览"
	_tag_label.add_theme_font_size_override("font_size", 11)
	tag.add_child(_tag_label)
	row.add_child(tag)
	return head_panel


func _build_messages() -> MarginContainer:
	var pad := MarginContainer.new()
	pad.size_flags_vertical = Control.SIZE_EXPAND_FILL
	pad.add_theme_constant_override("margin_left", 16)
	pad.add_theme_constant_override("margin_right", 16)
	pad.add_theme_constant_override("margin_top", 10)
	pad.add_theme_constant_override("margin_bottom", 10)
	_body_col = VBoxContainer.new()
	_body_col.add_theme_constant_override("separation", 10)
	pad.add_child(_body_col)
	var time_wrap := CenterContainer.new()
	var time_panel := PanelContainer.new()
	time_panel.add_theme_stylebox_override("panel", _time_style)
	_time_label = Label.new()
	_time_label.text = "今天 09:19"
	_time_label.add_theme_font_size_override("font_size", 11)
	time_panel.add_child(_time_label)
	time_wrap.add_child(time_panel)
	_body_col.add_child(time_wrap)
	_body_col.add_child(_make_msg_row(true, "今天忙了一整天，终于可以休息一下了。"))
	_body_col.add_child(_make_msg_row(false, "辛苦啦，先让自己休息一下吧。我在这里陪着你～"))
	return pad


func _make_msg_row(own: bool, text: String) -> HBoxContainer:
	var row := HBoxContainer.new()
	row.alignment = BoxContainer.ALIGNMENT_END if own else BoxContainer.ALIGNMENT_BEGIN
	row.add_theme_constant_override("separation", 8)
	var bubble := PanelContainer.new()
	bubble.add_theme_stylebox_override("panel", _me_style if own else _role_style)
	var lbl := Label.new()
	lbl.text = text
	lbl.add_theme_font_size_override("font_size", 14)
	bubble.add_child(lbl)
	if own:
		_me_label = lbl
		row.add_child(bubble)
		_user_avatar_rect = _make_avatar(_user_avatar_texture if _user_avatar_texture != null else USER_ICON)
		row.add_child(_user_avatar_rect)
	else:
		_role_label = lbl
		row.add_child(_make_avatar(TIANYI_ICON))
		row.add_child(bubble)
	return row


func _make_avatar(tex: Texture2D) -> TextureRect:
	var rect := TextureRect.new()
	rect.texture = tex
	rect.custom_minimum_size = Vector2(26, 26)
	rect.size_flags_vertical = Control.SIZE_SHRINK_CENTER
	rect.expand_mode = TextureRect.EXPAND_IGNORE_SIZE
	rect.stretch_mode = TextureRect.STRETCH_KEEP_ASPECT_COVERED
	var mat := ShaderMaterial.new()
	mat.shader = ROUND_SHADER
	rect.material = mat
	return rect


func set_wallpaper_texture(tex: Texture2D) -> void:
	_bg_rect.texture = tex if tex != null else _default_gradient


func set_user_avatar(tex: Texture2D) -> void:
	_user_avatar_texture = tex
	if _user_avatar_rect != null:
		_user_avatar_rect.texture = tex if tex != null else USER_ICON


func get_wallpaper_display_texture() -> Texture2D:
	return _bg_rect.texture


func update_preview(settings: Dictionary, accent_palette: Dictionary, is_dark: bool) -> void:
	var is_crystal := str(settings.get("ui_style", "flat")) == UI_STYLE_CRYSTAL
	var yellow_outline := not is_dark and str(settings.get("accent_preset", "")) == "qingxian"
	var alpha := clampf(
		float(settings.get("crystal_alpha", CRYSTAL_ALPHA_DEFAULT)),
		CRYSTAL_ALPHA_MIN,
		CRYSTAL_ALPHA_MAX,
	)
	var accent_deep: Color = accent_palette.get("deep", Tokens.ACCENT_DEEP)
	var accent: Color = accent_palette.get("accent", Tokens.ACCENT)
	var accent_soft: Color = accent_palette.get("soft", Tokens.ACCENT_SOFT)
	_frame_style.bg_color = Tokens.NIGHT_CHAT if is_dark else Tokens.SURFACE_WHITE
	_frame_style.border_color = (
		Color(0, 0, 0, 0) if is_dark else (accent_deep if yellow_outline else Tokens.BORDER_FLAT)
	)
	_frame_style.set_border_width_all(0 if is_dark else 1)
	var head_alpha := alpha if is_crystal else HEAD_ALPHA_FLAT
	_head_style.bg_color = Color(Tokens.NIGHT_SURFACE.r, Tokens.NIGHT_SURFACE.g, Tokens.NIGHT_SURFACE.b, head_alpha) if is_dark else Color(1.0, 1.0, 1.0, head_alpha)
	_head_style.border_color = Tokens.NIGHT_DIVIDER if is_dark else Color(0, 0, 0, 0.06)
	_head_title.add_theme_color_override("font_color", Tokens.SETTINGS_INK_DARK if is_dark else Tokens.SETTINGS_INK)
	_head_status.add_theme_color_override("font_color", Tokens.SETTINGS_MUTED_DARK if is_dark else Tokens.SETTINGS_MUTED)
	_tag_style.bg_color = Color(accent_deep.r, accent_deep.g, accent_deep.b, 0.25) if is_dark else accent_soft
	_tag_label.add_theme_color_override("font_color", Color("a8ddff") if is_dark else accent_deep)
	_apply_bubbles(accent, accent_deep, is_dark, yellow_outline)
	_apply_wallpaper(settings, is_dark)
	_apply_typography(settings)


func _apply_bubbles(accent: Color, accent_deep: Color, is_dark: bool, yellow_outline: bool) -> void:
	var palette := {"accent": accent, "deep": accent_deep}
	var me := UiStyleController.compute_bubble_visual(true, palette, is_dark, yellow_outline)
	var role := UiStyleController.compute_bubble_visual(false, palette, is_dark, yellow_outline)
	_me_style.bg_color = me.get("bg", accent)
	_me_style.border_color = me.get("border", Color(0, 0, 0, 0))
	_me_style.set_border_width_all(int(me.get("border_width", 1)))
	_role_style.bg_color = role.get("bg", Tokens.SURFACE_WHITE)
	_role_style.border_color = role.get("border", Color(0, 0, 0, 0))
	_role_style.set_border_width_all(int(role.get("border_width", 1)))
	_me_label.add_theme_color_override("font_color", Tokens.SURFACE_WHITE if is_dark else Tokens.SETTINGS_INK)
	_role_label.add_theme_color_override("font_color", Tokens.SETTINGS_INK_DARK if is_dark else Tokens.SETTINGS_INK)
	_time_style.bg_color = Tokens.NIGHT_TIME_CHIP if is_dark else Color(0.925, 0.949, 0.965, 0.9)
	_time_label.add_theme_color_override("font_color", Tokens.SETTINGS_MUTED_DARK if is_dark else Tokens.SETTINGS_MUTED)


func _apply_wallpaper(settings: Dictionary, is_dark: bool) -> void:
	var is_wallpaper_enabled := bool(settings.get("chat_wallpaper_enabled", false))
	_bg_rect.visible = is_wallpaper_enabled
	if not is_wallpaper_enabled:
		return
	var blur := clampf(
		float(settings.get("chat_wallpaper_blur", 6)),
		WALLPAPER_BLUR_MIN,
		WALLPAPER_BLUR_MAX,
	)
	var mask_val := clampi(
		int(settings.get("chat_wallpaper_mask", 35)),
		WALLPAPER_MASK_MIN,
		WALLPAPER_MASK_MAX,
	)
	var mask_col := Color(1, 1, 1, float(mask_val) / PERCENT_SCALE) if mask_val >= 0 else (
		Color(0, 0, 0, float(-mask_val) / PERCENT_SCALE)
	)
	_bg_mat.set_shader_parameter("blur_radius", blur)
	_bg_mat.set_shader_parameter("mask_color", mask_col)
	_bg_mat.set_shader_parameter("brightness", WALLPAPER_BRIGHTNESS_DARK if is_dark else 1.0)


func _apply_typography(settings: Dictionary) -> void:
	var font_size := int(settings.get("chat_font_size", 14))
	var density := str(settings.get("chat_density", "standard"))
	var gap := DENSITY_GAP_COMPACT if density == CHAT_DENSITY_COMPACT else (
		DENSITY_GAP_SPACIOUS if density == CHAT_DENSITY_SPACIOUS else DENSITY_GAP_STANDARD
	)
	_body_col.add_theme_constant_override("separation", gap)
	_me_label.add_theme_font_size_override("font_size", font_size)
	_role_label.add_theme_font_size_override("font_size", font_size)
	var font := font_for_family(str(settings.get("font_family", DEFAULT_FONT_FAMILY)))
	var labels: Array[Label] = [_head_title, _me_label, _role_label]
	for label: Label in labels:
		if font != null:
			label.add_theme_font_override("font", font)
		else:
			label.remove_theme_font_override("font")


static func font_for_family(family: String) -> Font:
	if _font_cache.has(family):
		return _font_cache.get(family)
	var font_names := PackedStringArray(FONT_FAMILY_STACKS.get(family, []))
	if font_names.is_empty():
		return null
	var sf := SystemFont.new()
	sf.font_names = font_names
	_font_cache[family] = sf
	return sf
