extends RefCounted
## Resource-backed appearance data and color math.

const Config: AppearanceConfig = preload("res://theme/appearance_config.tres")
const PaletteRegistry = preload("res://src/ui/palette_registry.gd")
const DEFAULT_PRESET := "tianyi"

static var _registry: PaletteRegistry


static func registry() -> PaletteRegistry:
	if _registry == null:
		_registry = PaletteRegistry.new()
		_registry.load_builtins(Config)
	return _registry


static func register_palette(id: String, raw_data: Variant, display_name: String = "") -> Dictionary:
	return registry().register_palette(id, raw_data, display_name)


static func unregister_palette(id: String) -> bool:
	return registry().unregister_palette(id)


static func has_palette(id: String) -> bool:
	return registry().has_palette(id)


static func list_palette_ids(include_night: bool = false) -> PackedStringArray:
	return registry().list_palette_ids(include_night)


static func get_revision() -> int:
	return registry().get_revision()


static func load_custom_palettes(path: String = PaletteRegistry.CUSTOM_FILE) -> Dictionary:
	return registry().load_custom_file(path)


static func save_custom_palettes(path: String = PaletteRegistry.CUSTOM_FILE) -> Error:
	return registry().save_custom_file(path)


static func palette(preset: String) -> Dictionary[String, Color]:
	return registry().get_palette(preset)


static func role_color(role: String, dark: bool, palette_value: Dictionary = {}) -> Color:
	if role == "accent":
		return palette_value.get("accent", Color.TRANSPARENT)
	if role == "accent_ink":
		return palette_value.get("normal_ink", palette_ink(palette_value.get("accent", Color.TRANSPARENT)))
	if role == "accent_link":
		return palette_value.get("text_accent", palette_value.get("deep", Color.TRANSPARENT))
	if role == "accent_soft":
		return palette_value.get("selection_bg", palette_value.get("soft", Color.TRANSPARENT))
	if palette_value.has(role) and role in ["text_accent", "normal_ink", "selection_bg", "selection_ink"]:
		return palette_value[role]
	var roles: Dictionary = Config.dark_roles if dark else Config.light_roles
	return roles.get(role, roles.get("text", Color.TRANSPARENT))


static func role_for_slot(type_name: String, slot: String) -> String:
	var key := type_name + "." + slot
	return str(Config.slot_overrides.get(key, Config.slot_roles.get(slot, "")))


static func mix_surface(base: Color, accent: Color, category: String) -> Color:
	return base.lerp(accent, float(Config.surface_mix.get(category, 0.0)))


static func relative_luminance(color: Color) -> float:
	return color.srgb_to_linear().get_luminance()


static func contrast_ratio(first: Color, second: Color) -> float:
	var first_luma := relative_luminance(first)
	var second_luma := relative_luminance(second)
	var brighter := maxf(first_luma, second_luma)
	var darker := minf(first_luma, second_luma)
	return (brighter + 0.05) / (darker + 0.05)


static func contrast_ink(background: Color, dark_ink: Color, light_ink: Color) -> Color:
	var dark_ratio := contrast_ratio(background, dark_ink)
	var light_ratio := contrast_ratio(background, light_ink)
	var best := dark_ink if dark_ratio >= light_ratio else light_ink
	if maxf(dark_ratio, light_ratio) < 4.5 and contrast_ratio(background, Color.BLACK) > maxf(dark_ratio, light_ratio):
		best = Color.BLACK
	return best


static func ensure_contrast(foreground: Color, background: Color, min_ratio: float = 4.5) -> Color:
	if contrast_ratio(foreground, background) >= min_ratio:
		return foreground
	var target := Color.BLACK if relative_luminance(background) >= 0.179 else Color.WHITE
	target.a = foreground.a
	if contrast_ratio(target, background) < min_ratio:
		return contrast_ink(background, Color.BLACK, Color.WHITE)
	var low := 0.0
	var high := 1.0
	for iteration: int in range(24):
		var middle := (low + high) * 0.5
		if contrast_ratio(foreground.lerp(target, middle), background) >= min_ratio:
			high = middle
		else:
			low = middle
	return foreground.lerp(target, high)


static func needs_outline(color: Color, surface: Color, min_ratio: float = 3.0) -> bool:
	return contrast_ratio(color, surface) < min_ratio


static func resolve_palette(preset: String, dark: bool) -> Dictionary:
	var colors := palette(preset)
	var result: Dictionary = {}
	result.merge(colors)
	var roles: Dictionary = Config.dark_roles if dark else Config.light_roles
	var surface: Color = roles["surface"]
	var sidebar_base: Color = surface if dark else roles["surface_tint"]
	var sidebar := mix_surface(sidebar_base, colors["accent"], "sidebar")
	var text_color: Color = colors["accent"] if dark else colors["deep"]
	text_color = ensure_contrast(text_color, surface, 4.5)
	result["text_accent"] = ensure_contrast(text_color, sidebar, 4.5)
	result["normal_ink"] = palette_ink(colors["accent"])
	result["hover_ink"] = palette_ink(colors["hover"])
	result["pressed_ink"] = palette_ink(colors["deep"])
	result["focus_ring"] = ensure_contrast(colors["accent"], surface, 3.0)
	var selection_bg: Color = surface.lerp(colors["soft"], 0.25) if dark else colors["soft"]
	result["selection_bg"] = selection_bg
	result["selection_ink"] = contrast_ink(selection_bg, Config.light_roles["text"], Color.WHITE)
	result["needs_outline"] = needs_outline(colors["accent"], surface, 3.0)
	return result


static func palette_ink(background: Color) -> Color:
	var dark_ink: Color = Config.light_roles.get("text", Color.TRANSPARENT)
	var light_ink: Color = Config.light_roles.get("surface", Color.TRANSPARENT)
	return contrast_ink(background, dark_ink, light_ink)


static func outlined_accent(preset: String) -> bool:
	return needs_outline(palette(preset)["accent"], Config.light_roles["surface"], 3.0)


static func is_outlined_accent_color(color: Color) -> bool:
	return color.is_equal_approx(Config.outlined_accent_color)


static func has_role(role: String, dark: bool) -> bool:
	var roles: Dictionary = Config.dark_roles if dark else Config.light_roles
	return roles.has(role)
