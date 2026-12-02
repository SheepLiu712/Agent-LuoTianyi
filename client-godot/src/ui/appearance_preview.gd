extends PanelContainer
## Real-time live chat preview card inside the Appearance & Theme page (.pv in mockup).

const TIANYI_ICON := preload("res://assets/ui/tianyi_icon.png")
const USER_ICON := preload("res://assets/ui/user_icon.png")
const BLUR_SHADER := preload("res://assets/ui/wallpaper_blur.gdshader")
const ROUND_SHADER := preload("res://assets/ui/round_avatar.gdshader")

var _frame_style := StyleBoxFlat.new()
var _head_style := StyleBoxFlat.new()
var _time_style := StyleBoxFlat.new()
var _me_style := StyleBoxFlat.new()
var _role_style := StyleBoxFlat.new()
var _tag_style := StyleBoxFlat.new()
var _bg_rect: TextureRect
var _bg_fallback: TextureRect
var _bg_mat: ShaderMaterial
var _head_panel: PanelContainer
var _head_title: Label
var _head_status: Label
var _tag_label: Label
var _body_col: VBoxContainer
var _time_label: Label
var _me_label: Label
var _role_label: Label
var _custom_texture: Texture2D
var _default_gradient: GradientTexture2D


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
	grad.colors = PackedColorArray([Color("dff1ff"), Color("ffeef6"), Color("d7efff")])
	grad.offsets = PackedFloat32Array([0.0, 0.55, 1.0])
	var tex := GradientTexture2D.new()
	tex.gradient = grad
	tex.width = 256
	tex.height = 128
	tex.fill_from = Vector2(0.0, 0.0)
	tex.fill_to = Vector2(1.0, 1.0)
	return tex


func _build_header() -> PanelContainer:
	_head_panel = PanelContainer.new()
	_head_panel.custom_minimum_size = Vector2(0, 42)
	_head_panel.add_theme_stylebox_override("panel", _head_style)
	var row := HBoxContainer.new()
	row.add_theme_constant_override("separation", 8)
	_head_panel.add_child(row)
	row.add_child(_make_avatar(TIANYI_ICON))
	_head_title = Label.new()
	_head_title.text = "和天依聊聊"
	_head_title.add_theme_font_size_override("font_size", 13)
	row.add_child(_head_title)
	var dot := Panel.new()
	dot.custom_minimum_size = Vector2(7, 7)
	dot.size_flags_vertical = Control.SIZE_SHRINK_CENTER
	var dbox := StyleBoxFlat.new()
	dbox.bg_color = Color("228b54")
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
	return _head_panel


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
		row.add_child(_make_avatar(USER_ICON))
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
	_custom_texture = tex
	_bg_rect.texture = tex if tex != null else _default_gradient


func update_preview(state: Dictionary, palette: Dictionary, dark: bool) -> void:
	var crystal := str(state.get("ui_style", "flat")) == "crystal"
	var alpha := clampf(float(state.get("crystal_alpha", 0.72)), 0.4, 0.95)
	var accent_deep: Color = palette.get("deep", Color("1278ad"))
	var accent_soft: Color = palette.get("soft", Color("e6f6ff"))
	_frame_style.bg_color = Color("18232c") if dark else Color.WHITE
	_frame_style.border_color = Color("314250") if dark else Color("dbe7f0")
	var head_a := alpha if crystal else 0.82
	_head_style.bg_color = Color(0.094, 0.137, 0.173, head_a) if dark else Color(1.0, 1.0, 1.0, head_a)
	_head_style.border_color = Color(1, 1, 1, 0.08) if dark else Color(0, 0, 0, 0.06)
	_head_title.add_theme_color_override("font_color", Color("e3edf3") if dark else Color("1f3340"))
	_head_status.add_theme_color_override("font_color", Color("9fb2bf") if dark else Color("526470"))
	_tag_style.bg_color = Color(accent_deep.r, accent_deep.g, accent_deep.b, 0.25) if dark else accent_soft
	_tag_label.add_theme_color_override("font_color", Color("a8ddff") if dark else accent_deep)
	_apply_bubbles(state, accent_deep, dark)
	_apply_wallpaper(state, dark)
	_apply_typography(state)


func _apply_bubbles(state: Dictionary, accent_deep: Color, dark: bool) -> void:
	var me_c := Color(str(state.get("bubble_me_color", "#cbe9ff")))
	var role_c := Color(str(state.get("bubble_role_color", "#f2f7fb")))
	_me_style.bg_color = accent_deep if dark else me_c
	_role_style.bg_color = Color("25333e") if dark else role_c
	_role_style.border_color = Color("33434f") if dark else Color("e1ebf2")
	_me_label.add_theme_color_override("font_color", Color.WHITE if dark else Color("1f3340"))
	_role_label.add_theme_color_override("font_color", Color("e3edf3") if dark else Color("1f3340"))
	_time_style.bg_color = Color(1, 1, 1, 0.08) if dark else Color(0.925, 0.949, 0.965, 0.9)
	_time_label.add_theme_color_override("font_color", Color("9fb2bf") if dark else Color("526470"))


func _apply_wallpaper(state: Dictionary, dark: bool) -> void:
	var enabled := bool(state.get("chat_wallpaper_enabled", false))
	_bg_rect.visible = enabled
	if not enabled:
		return
	var blur := clampf(float(state.get("chat_wallpaper_blur", 6)), 0.0, 20.0)
	var mask_val := clampi(int(state.get("chat_wallpaper_mask", 35)), -60, 60)
	var mask_col := Color(1, 1, 1, float(mask_val) / 100.0) if mask_val >= 0 else Color(0, 0, 0, float(-mask_val) / 100.0)
	_bg_mat.set_shader_parameter("blur_radius", blur)
	_bg_mat.set_shader_parameter("mask_color", mask_col)
	_bg_mat.set_shader_parameter("brightness", 0.52 if dark else 1.0)


func _apply_typography(state: Dictionary) -> void:
	var fs := int(state.get("chat_font_size", 14))
	var density := str(state.get("chat_density", "standard"))
	var gap := 6 if density == "compact" else (16 if density == "spacious" else 10)
	_body_col.add_theme_constant_override("separation", gap)
	_me_label.add_theme_font_size_override("font_size", fs)
	_role_label.add_theme_font_size_override("font_size", fs)
	var font := _font_for_family(str(state.get("font_family", "default")))
	for lbl in [_head_title, _me_label, _role_label]:
		if font != null:
			lbl.add_theme_font_override("font", font)
		else:
			lbl.remove_theme_font_override("font")


static var _font_cache: Dictionary = {}


static func _font_for_family(family: String) -> Font:
	if _font_cache.has(family):
		return _font_cache[family]
	var map := {
		"yahei": PackedStringArray(["Microsoft YaHei UI", "Microsoft YaHei", "sans-serif"]),
		"simhei": PackedStringArray(["SimHei", "Microsoft YaHei UI", "sans-serif"]),
		"kaiti": PackedStringArray(["KaiTi", "STKaiti", "serif"]),
		"fangsong": PackedStringArray(["FangSong", "STFangsong", "serif"]),
		"consolas": PackedStringArray(["Cascadia Mono", "Consolas", "Microsoft YaHei UI", "monospace"]),
	}
	if not map.has(family):
		return null
	var sf := SystemFont.new()
	sf.font_names = map[family]
	_font_cache[family] = sf
	return sf
