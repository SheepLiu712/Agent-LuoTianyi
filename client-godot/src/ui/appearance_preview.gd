extends PanelContainer
## Real-time live chat preview card inside the Appearance & Theme page (.pv in mockup).

const USER_ICON := preload("res://assets/ui/user_icon.png")
const BLUR_SHADER := preload("res://assets/ui/wallpaper_blur.gdshader")
const Tokens = preload("res://src/ui/design_tokens.gd")
const UiStyleController = preload("res://src/application/ui_style_controller.gd")
const AppearanceTheme = preload("res://src/ui/appearance_theme.gd")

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
const WALLPAPER_BRIGHTNESS_DARK := 0.55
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
const WALLPAPER_GRADIENT_START := Color("dff1ff")
const WALLPAPER_GRADIENT_MIDDLE := Color("ffeef6")
const WALLPAPER_GRADIENT_END := Color("d7efff")

static var _font_cache: Dictionary[String, Font] = {}

var _frame_style: StyleBoxFlat
var _head_style: StyleBoxFlat
var _time_style: StyleBoxFlat
var _me_style: StyleBoxFlat
var _role_style: StyleBoxFlat
var _tag_style: StyleBoxFlat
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
var _wallpaper_texture: Texture2D
var _user_avatar_texture: Texture2D
var _user_avatar_rect: TextureRect
var _has_pending_preview := false
var _pending_settings: Dictionary = {}
var _pending_palette: Dictionary = {}
var _pending_is_dark := false


func _ready() -> void:
	_bind_scene_nodes()
	_sync_textures()
	if _has_pending_preview:
		_apply_preview(_pending_settings, _pending_palette, _pending_is_dark)


func _bind_scene_nodes() -> void:
	_bg_rect = %WallpaperRect
	_head_title = %HeadTitle
	_head_status = %HeadStatus
	_tag_label = %TagLabel
	_body_col = %BodyColumn
	_time_label = %TimeLabel
	_me_label = %MeLabel
	_role_label = %RoleLabel
	_user_avatar_rect = %UserAvatar
	if _default_gradient == null:
		_default_gradient = _bg_rect.texture as GradientTexture2D
	if _default_gradient == null:
		_default_gradient = _make_wallpaper_gradient()
	_frame_style = _own_panel_style(self)
	_head_style = _own_panel_style(%HeaderPanel)
	_tag_style = _own_panel_style(%TagPanel)
	_time_style = _own_panel_style(%TimePanel)
	_me_style = _own_panel_style(%MeBubble)
	_role_style = _own_panel_style(%RoleBubble)
	_bg_mat = _own_wallpaper_material(_bg_rect)


static func _own_panel_style(panel: PanelContainer) -> StyleBoxFlat:
	var existing := panel.get_theme_stylebox("panel") as StyleBoxFlat
	var style := existing.duplicate() as StyleBoxFlat if existing != null else StyleBoxFlat.new()
	panel.add_theme_stylebox_override("panel", style)
	return style


static func _own_wallpaper_material(rect: TextureRect) -> ShaderMaterial:
	var existing := rect.material as ShaderMaterial
	var mat := existing.duplicate() as ShaderMaterial if existing != null else ShaderMaterial.new()
	if mat.shader == null:
		mat.shader = BLUR_SHADER
	rect.material = mat
	return mat


static func _make_wallpaper_gradient() -> GradientTexture2D:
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


func _sync_textures() -> void:
	if _bg_rect != null:
		_bg_rect.texture = _wallpaper_texture if _wallpaper_texture != null else _default_gradient
	if _user_avatar_rect != null:
		_user_avatar_rect.texture = _user_avatar_texture if _user_avatar_texture != null else USER_ICON


func set_wallpaper_texture(tex: Texture2D) -> void:
	_wallpaper_texture = tex
	if _bg_rect != null:
		_bg_rect.texture = tex if tex != null else _default_gradient


func set_user_avatar(tex: Texture2D) -> void:
	_user_avatar_texture = tex
	if _user_avatar_rect != null:
		_user_avatar_rect.texture = tex if tex != null else USER_ICON


func get_wallpaper_display_texture() -> Texture2D:
	if _bg_rect != null:
		return _bg_rect.texture
	if _wallpaper_texture != null:
		return _wallpaper_texture
	if _default_gradient == null:
		_default_gradient = _make_wallpaper_gradient()
	return _default_gradient


func update_preview(settings: Dictionary, accent_palette: Dictionary, is_dark: bool) -> void:
	_has_pending_preview = true
	_pending_settings = settings.duplicate(true)
	_pending_palette = accent_palette.duplicate(true)
	_pending_is_dark = is_dark
	if is_node_ready():
		_apply_preview(settings, accent_palette, is_dark)


func _apply_preview(settings: Dictionary, accent_palette: Dictionary, is_dark: bool) -> void:
	var is_crystal := str(settings.get("ui_style", "flat")) == UI_STYLE_CRYSTAL
	var yellow_outline := not is_dark and AppearanceTheme.outlined_accent(str(settings.get("accent_preset", "")))
	var alpha := clampf(
		float(settings.get("crystal_alpha", CRYSTAL_ALPHA_DEFAULT)),
		CRYSTAL_ALPHA_MIN,
		CRYSTAL_ALPHA_MAX,
	)
	var accent_deep: Color = accent_palette.get("deep", Tokens.ACCENT_DEEP)
	var accent: Color = accent_palette.get("accent", Tokens.ACCENT)
	var accent_soft: Color = accent_palette.get("soft", Tokens.ACCENT_SOFT)
	_apply_frame(accent, accent_deep, is_dark, yellow_outline, alpha if is_crystal else 1.0)
	_apply_header(alpha if is_crystal else HEAD_ALPHA_FLAT, accent_deep, accent_soft, is_dark)
	_apply_bubbles(accent, accent_deep, is_dark, yellow_outline)
	_apply_wallpaper(settings, is_dark)
	_apply_typography(settings)


func _apply_frame(accent: Color, accent_deep: Color, is_dark: bool, yellow_outline: bool, alpha: float) -> void:
	var surface := Tokens.NIGHT_CHAT if is_dark else AppearanceTheme.mix_surface(Tokens.SURFACE_WHITE, accent, "window")
	surface.a = alpha
	_frame_style.bg_color = surface
	if is_dark:
		_frame_style.border_color = Color(0, 0, 0, 0)
		_frame_style.set_border_width_all(0)
	else:
		_frame_style.border_color = accent_deep if yellow_outline else Tokens.BORDER_FLAT
		_frame_style.set_border_width_all(1)


func _apply_header(head_alpha: float, accent_deep: Color, accent_soft: Color, is_dark: bool) -> void:
	var head_rgb := Tokens.NIGHT_SURFACE if is_dark else Color.WHITE
	_head_style.bg_color = Color(head_rgb.r, head_rgb.g, head_rgb.b, head_alpha)
	_head_style.border_color = Tokens.NIGHT_DIVIDER if is_dark else Color(0, 0, 0, 0.06)
	_head_title.add_theme_color_override("font_color", Tokens.SETTINGS_INK_DARK if is_dark else Tokens.SETTINGS_INK)
	_head_status.add_theme_color_override(
		"font_color", Tokens.SETTINGS_MUTED_DARK if is_dark else Tokens.SETTINGS_MUTED
	)
	_tag_style.bg_color = Color(accent_deep.r, accent_deep.g, accent_deep.b, 0.25) if is_dark else accent_soft
	_tag_label.add_theme_color_override("font_color", Color("a8ddff") if is_dark else accent_deep)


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
	_time_label.add_theme_color_override(
		"font_color", Tokens.SETTINGS_MUTED_DARK if is_dark else Tokens.SETTINGS_MUTED
	)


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
