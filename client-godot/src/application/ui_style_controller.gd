extends RefCounted
## Stateful theme and appearance controller; mutates the shared app theme resource in place.
const WindowSystem = preload("res://src/platform/window_system.gd")
const ClientLog = preload("res://src/logging/client_log.gd")
signal style_changed
signal appearance_transition_starting(expand_new: bool, origin_viewport: Viewport, origin_pos: Vector2)

const Tokens = preload("res://src/ui/design_tokens.gd")
const Preferences = preload("res://src/application/client_preferences.gd")
const ToggleSwitch = preload("res://src/ui/toggle_switch.gd")
const THEME_PATH := "res://theme/app_theme.tres"
const AppTheme: Theme = preload(THEME_PATH)
const THEME_AFFECTING_KEYS: Array[String] = [
	"ui_style", "theme_mode", "crystal_alpha", "accent_preset",
	"font_family", "chat_font_size", "chat_density", "image_thumb_max",
	"chat_wallpaper_enabled", "chat_wallpaper_path", "chat_wallpaper_blur", "chat_wallpaper_mask",
	"reduced_motion", "default_preview_image",
]
static var _defaults: Dictionary[String, Variant] = Preferences.get_defaults()

class ThemeSignalGuard:
	var theme: Theme
	var restored := false

	func _init(target: Theme) -> void:
		theme = target
		theme.set_block_signals(true)

	func restore() -> void:
		if restored:
			return
		restored = true
		if is_instance_valid(theme):
			theme.set_block_signals(false)

	func _notification(what: int) -> void:
		if what == NOTIFICATION_PREDELETE and not restored:
			restored = true
			if is_instance_valid(theme):
				theme.set_block_signals(false)

const CRYSTAL_TIME_CHIP := Tokens.TIME_CHIP_CRYSTAL

const SPACE_XS := Tokens.SPACE_XS
const SPACE_SM := Tokens.SPACE_SM
const SPACE_MD := Tokens.SPACE_MD
const SPACE_LG := Tokens.SPACE_LG
const SPACE_XL := Tokens.SPACE_XL
const SPACE_XXL := Tokens.SPACE_XXL


## 状态横幅的公共种类命名空间；字符串值也供 DesignTokens 的既有色板索引使用。
class StatusKind:
	const MUTED := "muted"
	const INFO := "info"
	const SUCCESS := "success"
	const WARNING := "warning"
	const ERROR := "error"
	const PROGRESS := "progress"


var ui_style := "flat"
var reduced_motion := false
var default_preview_image := true
var _icon_registry: Array[Dictionary] = []
var _theme: Theme = AppTheme
static var _original_theme: Theme = AppTheme.duplicate(true)
var _preferences: Preferences
var _logger: ClientLog
var _window_system: WindowSystem
var _extended_values: Dictionary[String, Variant] = _defaults.duplicate(true)
var _pending_origin_vp: WeakRef = null
var _pending_origin_pos := Vector2(-1.0, -1.0)
var _has_pending_origin := false
var _applied_font_family := ""
var _applied_chat_font_size := -1
static var _system_font_cache: Dictionary = {}


func set_logger(logger: ClientLog) -> void:
	_logger = logger


func configure(preferences: Preferences) -> void:
	_preferences = preferences
	if _preferences == null:
		return
	_read_preferences(_preferences)
	_apply_theme()
	_preferences.values_changed.connect(_on_preferences_changed)


func _save_preferences(updates: Dictionary[String, Variant]) -> Error:
	if _preferences == null:
		return ERR_UNCONFIGURED
	for key: String in updates:
		if updates[key] != _preferences.get_value(key):
			return _preferences.save_values(updates)
	return OK


func is_crystal() -> bool:
	return ui_style == "crystal"


func prefers_reduced_motion() -> bool:
	return reduced_motion


func should_default_preview_image() -> bool:
	return default_preview_image


func set_transition_origin(origin_viewport: Viewport, origin_pos: Vector2) -> void:
	_pending_origin_vp = weakref(origin_viewport) if origin_viewport != null else null
	_pending_origin_pos = origin_pos
	_has_pending_origin = true


func _consume_transition_origin() -> Dictionary:
	var vp: Viewport = null
	if _pending_origin_vp != null:
		var candidate: Variant = _pending_origin_vp.get_ref()
		if candidate is Viewport and is_instance_valid(candidate):
			vp = candidate as Viewport
	var pos := _pending_origin_pos if _has_pending_origin else Vector2(-1.0, -1.0)
	_pending_origin_vp = null
	_pending_origin_pos = Vector2(-1.0, -1.0)
	_has_pending_origin = false
	return {"viewport": vp, "pos": pos}


func _appearance_signature() -> Dictionary:
	return {"dark": is_dark(), "accent": get_active_theme_id()}


func _notify_appearance_transition(previous: Dictionary) -> void:
	var next := _appearance_signature()
	if next == previous:
		_consume_transition_origin()
		return
	var origin := _consume_transition_origin()
	var expand_new := true
	if bool(next.get("dark", false)) != bool(previous.get("dark", false)):
		expand_new = bool(next.get("dark", false))
	appearance_transition_starting.emit(expand_new, origin.viewport, origin.pos)


func set_window_system(ws: WindowSystem) -> void:
	var previous := _appearance_signature()
	_window_system = ws
	var next := _appearance_signature()
	_notify_appearance_transition(previous)
	if next != previous:
		_apply_theme()
		style_changed.emit()


func set_preferences(prefs: Preferences) -> void:
	if prefs == _preferences:
		return
	if _preferences != null and _preferences.values_changed.is_connected(_on_preferences_changed):
		_preferences.values_changed.disconnect(_on_preferences_changed)
	_preferences = prefs
	if _preferences != null:
		_preferences.values_changed.connect(_on_preferences_changed)
		sync_from_preferences(_preferences)


func sync_from_preferences(prefs: Preferences) -> void:
	if prefs == null:
		return
	var previous := _appearance_signature()
	_read_preferences(prefs)
	_notify_appearance_transition(previous)
	_apply_theme()
	style_changed.emit()


func _read_preferences(prefs: Preferences) -> void:
	_extended_values = prefs.get_all()
	ui_style = str(prefs.get_value("ui_style") if prefs.get_value("ui_style") != null else "flat")
	reduced_motion = bool(prefs.get_value("reduced_motion"))
	default_preview_image = bool(prefs.get_value("default_preview_image"))


func _on_preferences_changed(keys: Array[String]) -> void:
	for key: String in keys:
		if THEME_AFFECTING_KEYS.has(key):
			sync_from_preferences(_preferences)
			return


func is_dark() -> bool:
	if get_theme_mode() == "system":
		return _window_system != null and _window_system.is_dark_mode()
	return get_theme_mode() == "dark"


func get_theme_mode() -> String:
	return str(_extended_values.get("theme_mode", "light"))


func get_crystal_alpha() -> float:
	return float(_extended_values.get("crystal_alpha", 0.72))


func get_accent_preset() -> String:
	return str(_extended_values.get("accent_preset", "tianyi"))


func get_active_theme_id() -> String:
	return Preferences.THEME_NIGHT_ACCENT if is_dark() else get_accent_preset()


func get_accent_palette() -> Dictionary[String, Color]:
	if is_dark():
		return Preferences.get_night_accent_palette()
	return Preferences.get_accent_palette(get_accent_preset())


func is_yellow_accent() -> bool:
	return not is_dark() and get_accent_preset() == "qingxian"


## 登录页彩蛋：等概率随机切换七套主题之一，排除当前生效主题，保证点一次必变。
func randomize_accent_theme(origin_viewport: Viewport, origin_pos: Vector2) -> bool:
	if _preferences == null:
		return false
	var candidates: Array[String] = []
	for preset: Variant in Preferences.OPTIONS.get("accent_preset", []):
		candidates.append(str(preset))
	candidates.append(Preferences.THEME_NIGHT_ACCENT)
	candidates.erase(get_active_theme_id())
	if candidates.is_empty():
		return false
	var picked := candidates[randi() % candidates.size()]
	var updates: Dictionary[String, Variant] = {}
	if picked == Preferences.THEME_NIGHT_ACCENT:
		updates["theme_mode"] = Preferences.THEME_DARK
	else:
		updates["accent_preset"] = picked
		updates["theme_mode"] = Preferences.THEME_LIGHT
	set_transition_origin(origin_viewport, origin_pos)
	var error := _save_preferences(updates)
	if error != OK:
		_consume_transition_origin()
		_log_accent_switch_failure(error)
		return false
	# 取值未变化时不会发出 values_changed，转场原点需要在这里丢弃。
	if _has_pending_origin:
		_consume_transition_origin()
		return false
	return true


func _log_accent_switch_failure(error: Error) -> void:
	if _logger == null:
		return
	_logger.record_as("business", "appearance_accent", {
		"action": "random_switch", "outcome": "failure", "code": "SAVE_FAILED",
		"phase": "failed", "level": "WARN",
		"detail": "random accent save failed: %s" % error_string(error)})


static func compute_sidebar_palette(palette: Dictionary, dark: bool) -> Dictionary[String, Color]:
	var accent: Color = palette.get("accent", Tokens.ACCENT)
	var deep: Color = palette.get("deep", Tokens.ACCENT_DEEP)
	var surface_base := Tokens.NIGHT_SURFACE if dark else Color("e8f2f8")
	var border_base := Tokens.NIGHT_BORDER if dark else Color("dbe7f0")
	var search_base := Tokens.NIGHT_RAISED if dark else Tokens.SURFACE_WHITE
	var result: Dictionary[String, Color] = {
		"surface": surface_base.lerp(accent, 0.04 if dark else 0.08),
		"border": border_base.lerp(accent, 0.18),
		"hover": Color(accent.r, accent.g, accent.b, 0.12 if dark else 0.09),
		"selected": Color(accent.r, accent.g, accent.b, 0.18 if dark else 0.14),
		"selected_border": Color(accent.r, accent.g, accent.b, 0.55),
		"selected_block": Color(accent.r, accent.g, accent.b, 0.20 if dark else 0.16),
		"selected_block_border": Color(accent.r, accent.g, accent.b, 0.48),
		"selected_ink": accent if dark else deep,
		"normal_ink": Tokens.CONTROL_INK_DARK if dark else Color("3f5563"),
		"title_ink": Tokens.SETTINGS_INK_DARK if dark else Color("3f5563"),
		"muted_ink": Tokens.SETTINGS_MUTED_DARK if dark else Tokens.SETTINGS_MUTED,
		"search_surface": search_base.lerp(accent, 0.05 if dark else 0.03),
		"search_border": (Tokens.NIGHT_BORDER if dark else Color("dbe7f0")).lerp(accent, 0.22),
		"search_focus": Color(accent.r, accent.g, accent.b, 0.65),
		"toggle_hover": Color(accent.r, accent.g, accent.b, 0.14 if dark else 0.10),
	}
	return result


static func get_contrast_ink(color: Color) -> Color:
	return Color("0b1a24") if color.get_luminance() > 0.45 else Color.WHITE


func get_sidebar_palette() -> Dictionary[String, Color]:
	return compute_sidebar_palette(get_accent_palette(), is_dark())


func get_font_family() -> String:
	return str(_extended_values.get("font_family", "default"))


func get_chat_font_size() -> int:
	return int(_extended_values.get("chat_font_size", 14))


func get_chat_density() -> String:
	return str(_extended_values.get("chat_density", "standard"))


func get_image_thumb_max() -> float:
	return float(_extended_values.get("image_thumb_max", 250))


func get_wallpaper_config() -> Dictionary:
	return {"enabled": _extended_values.get("chat_wallpaper_enabled", false),
		"path": _extended_values.get("chat_wallpaper_path", ""),
		"blur": _extended_values.get("chat_wallpaper_blur", 6),
		"mask": _extended_values.get("chat_wallpaper_mask", 35)}


func _crystal_opacity(legacy: float) -> float:
	return legacy if _preferences == null else get_crystal_alpha()


func apply_view(view: Node, icons: Dictionary = {}) -> void:
	for key: String in icons:
		var target := view.get_node_or_null("%" + key) as Button
		if target != null:
			register_icon(target, icons[key])


func register_icon(button: Button, icon_name: String) -> void:
	var alive: Array[Dictionary] = []
	for entry in _icon_registry:
		var target: Button = entry.button.get_ref() as Button
		if target != null and target != button:
			alive.append(entry)
	alive.append({"button": weakref(button), "name": icon_name})
	_icon_registry = alive
	_apply_icon(button, icon_name)


func _refresh_icons() -> void:
	var alive: Array[Dictionary] = []
	for entry in _icon_registry:
		var button: Button = entry.button.get_ref() as Button
		if button == null:
			continue
		_apply_icon(button, str(entry.name))
		alive.append(entry)
	_icon_registry = alive


func _apply_icon(button: Button, icon_name: String) -> void:
	button.icon = load(Tokens.build_icon_path(icon_name, is_dark())) as Texture2D
	button.expand_icon = false
	button.add_theme_constant_override("icon_max_width", Tokens.ICON_SIZE)
	button.add_theme_color_override("icon_disabled_color", Color(0.43, 0.51, 0.55, 0.68))


static func get_status_palette(kind: String) -> Dictionary[String, Color]:
	return Tokens.get_status_palette(kind)


static func apply_banner_box(stylebox: StyleBoxFlat, kind: String, crystal: bool = false) -> void:
	if stylebox == null:
		return
	var palette: Dictionary[String, Color] = get_status_palette(kind)
	var bg: Color = palette.get("bg", Tokens.SURFACE_WHITE)
	bg.a = 0.92 if crystal else 1.0
	stylebox.bg_color = bg
	stylebox.border_color = palette.get("border", Tokens.BORDER_FLAT)
	stylebox.set_border_width_all(1)
	stylebox.set_corner_radius_all(Tokens.get_surface_radius(crystal))
	stylebox.content_margin_left = SPACE_MD
	stylebox.content_margin_right = SPACE_MD
	stylebox.content_margin_top = SPACE_SM
	stylebox.content_margin_bottom = SPACE_SM


func apply_banner_palette(stylebox: StyleBoxFlat, kind: String) -> void:
	if stylebox == null:
		return
	var palette: Dictionary[String, Color] = get_status_palette(kind)
	apply_banner_box(stylebox, kind, is_crystal())
	if is_dark():
		var surface: Color = Tokens.NIGHT_RAISED.lerp(palette.get("border", Tokens.NIGHT_BORDER), 0.08)
		surface.a = _crystal_opacity(1.0) if is_crystal() else 1.0
		stylebox.bg_color = surface
		stylebox.border_color = Color(0, 0, 0, 0)
		stylebox.set_border_width_all(0)
	elif is_yellow_accent():
		stylebox.bg_color = _surface_color(palette.get("bg", Tokens.SURFACE_WHITE))
		var semantic := kind in [StatusKind.SUCCESS, StatusKind.WARNING, StatusKind.ERROR]
		stylebox.border_color = palette.get("border", Tokens.BORDER_FLAT) if semantic else get_accent_palette().get("deep", Tokens.ACCENT_DEEP)
		stylebox.set_border_width_all(1)
	else:
		stylebox.bg_color = _surface_color(palette.get("bg", Tokens.SURFACE_WHITE))
		stylebox.border_color = _appearance_color(palette.get("border", Tokens.BORDER_FLAT), false)
		stylebox.set_border_width_all(1)


func get_status_text_color(kind: String) -> Color:
	var text: Color = get_status_palette(kind).get("text", Tokens.SETTINGS_INK)
	if is_dark():
		return text.lightened(0.52)
	return _appearance_color(text, true)


static func compute_bubble_visual(
	own: bool, palette: Dictionary, dark: bool, yellow_outline: bool = false
) -> Dictionary[String, Variant]:
	if dark:
		return {
			"bg": Tokens.NIGHT_BUBBLE_OWN if own else Tokens.NIGHT_BUBBLE_OTHER,
			"border": Color(0, 0, 0, 0),
			"border_width": 0,
		}
	var accent: Color = palette.get("accent", Tokens.ACCENT)
	var background := accent.lerp(Tokens.SURFACE_WHITE, 0.78 if own else 0.94)
	background.a = 1.0
	var border := Color(accent.r, accent.g, accent.b, 0.55 if own else 0.22)
	if yellow_outline:
		border = palette.get("deep", Tokens.ACCENT_DEEP)
	return {"bg": background, "border": border, "border_width": 1}


func get_bubble_visual(own: bool) -> Dictionary[String, Variant]:
	return compute_bubble_visual(own, get_accent_palette(), is_dark(), is_yellow_accent())


func get_bubble_color(own: bool, base: Color) -> Color:
	var visual := get_bubble_visual(own)
	var color: Color = visual.get("bg", base)
	if is_crystal():
		color.a = _crystal_opacity(color.a)
	return color


func get_time_chip_color(base: Color) -> Color:
	var color: Color = Tokens.TIME_CHIP_CRYSTAL if is_crystal() else base
	color = _appearance_color(color, false)
	if is_crystal():
		color.a = _crystal_opacity(color.a)
	return color


func apply_bubble_style(stylebox: StyleBoxFlat, own: bool) -> void:
	stylebox.set_corner_radius_all(Tokens.get_surface_radius(is_crystal()))
	var visual := get_bubble_visual(own)
	stylebox.border_color = visual.get("border", Color(0, 0, 0, 0))
	stylebox.set_border_width_all(int(visual.get("border_width", 1)))
	var color := stylebox.bg_color
	color.a = minf(color.a, _crystal_opacity(0.94)) if is_crystal() else 1.0
	stylebox.bg_color = color
	if is_crystal() and not is_dark():
		stylebox.shadow_color = Tokens.SHADOW_BUBBLE
		stylebox.shadow_size = 8
		stylebox.shadow_offset = Vector2(0, 3)
	else:
		_clear_shadow(stylebox)


func apply_surface_style(stylebox: StyleBoxFlat) -> void:
	stylebox.set_corner_radius_all(Tokens.get_surface_radius(is_crystal()))
	if is_dark():
		var color := Tokens.NIGHT_SURFACE
		color.a = _crystal_opacity(1.0) if is_crystal() else 1.0
		stylebox.bg_color = color
		stylebox.border_color = Color(0, 0, 0, 0)
		stylebox.set_border_width_all(0)
	else:
		stylebox.set_border_width_all(1)
		if is_yellow_accent():
			stylebox.border_color = get_accent_palette().get("deep", Tokens.ACCENT_DEEP)
		else:
			stylebox.border_color = Tokens.BORDER_CRYSTAL if is_crystal() else Tokens.BORDER_FLAT
		var color := stylebox.bg_color
		color.a = _crystal_opacity(0.92) if is_crystal() else 1.0
		stylebox.bg_color = _appearance_color(color, false)
	_apply_shadow(stylebox)


func apply_post_style(stylebox: StyleBoxFlat, selected: bool) -> void:
	stylebox.set_corner_radius_all(8 if is_crystal() else 6)
	if is_dark():
		stylebox.border_color = Color(0, 0, 0, 0)
		stylebox.set_border_width_all(0)
	elif is_yellow_accent():
		stylebox.border_color = get_accent_palette().get("deep", Tokens.ACCENT_DEEP) if selected else Color(1, 1, 1, 0)
		stylebox.set_border_width_all(1 if selected else 0)
	else:
		stylebox.set_border_width_all(1)
		if selected:
			stylebox.border_color = Tokens.BORDER_CRYSTAL_SELECTED if is_crystal() else Color("8dd4fa")
		else:
			stylebox.border_color = Tokens.BORDER_CRYSTAL_POST if is_crystal() else Color(1, 1, 1, 0)
	_clear_shadow(stylebox)


func apply_input_style(stylebox: StyleBoxFlat) -> void:
	stylebox.set_corner_radius_all(Tokens.get_surface_radius(is_crystal()))
	if is_dark():
		var color := Tokens.NIGHT_RAISED
		color.a = _crystal_opacity(1.0) if is_crystal() else 1.0
		stylebox.bg_color = color
		stylebox.border_color = Color(0, 0, 0, 0)
		stylebox.set_border_width_all(0)
	else:
		stylebox.set_border_width_all(1)
		stylebox.border_color = (
			get_accent_palette().get("deep", Tokens.ACCENT_DEEP)
			if is_yellow_accent()
			else (Tokens.BORDER_CRYSTAL_INPUT if is_crystal() else Tokens.BORDER_FLAT)
		)
		var color := stylebox.bg_color
		color.a = _crystal_opacity(0.90) if is_crystal() else 1.0
		stylebox.bg_color = _appearance_color(color, false)
	stylebox.shadow_color = Tokens.SHADOW_CARD if is_crystal() else Tokens.SHADOW_CLEAR
	stylebox.shadow_size = 3 if is_crystal() else 0
	stylebox.shadow_offset = Vector2(0, 1) if is_crystal() else Vector2.ZERO


func get_toast_text_color(_kind: String) -> Color:
	return Tokens.SETTINGS_INK_DARK if is_dark() else Tokens.SETTINGS_INK


func apply_toast_style(stylebox: StyleBoxFlat, kind: String) -> void:
	if stylebox == null:
		return
	stylebox.content_margin_left = SPACE_LG
	stylebox.content_margin_right = SPACE_LG
	stylebox.content_margin_top = SPACE_SM
	stylebox.content_margin_bottom = SPACE_SM
	var palette := Tokens.get_toast_palette(kind)
	var semantic_border: Color = palette.get("border", Tokens.ACCENT_DEEP)
	stylebox.set_corner_radius_all(Tokens.get_surface_radius(is_crystal()))
	if is_dark():
		var background := Tokens.NIGHT_RAISED.lerp(semantic_border, 0.10)
		background.a = _crystal_opacity(1.0) if is_crystal() else 1.0
		stylebox.bg_color = background
		stylebox.border_color = Color(0, 0, 0, 0)
		stylebox.set_border_width_all(0)
	else:
		var background: Color = palette.get("bg", Color.WHITE)
		if is_crystal():
			var opacity := _crystal_opacity(0.94)
			background.a = maxf(opacity, 0.72) if opacity < 0.55 else opacity
		else:
			background.a = 1.0
		stylebox.bg_color = _surface_color(background)
		if is_yellow_accent():
			var keep_semantic := kind in [StatusKind.SUCCESS, StatusKind.WARNING, StatusKind.ERROR]
			stylebox.border_color = semantic_border if keep_semantic else get_accent_palette().get("deep", Tokens.ACCENT_DEEP)
		else:
			stylebox.border_color = _appearance_color(semantic_border, false)
		stylebox.set_border_width_all(1)


func apply_action_style(stylebox: StyleBoxFlat, state: String) -> void:
	stylebox.set_corner_radius_all(Tokens.get_surface_radius(is_crystal()))
	if state != "focus":
		var color := stylebox.bg_color
		color.a = minf(color.a, _crystal_opacity(0.94)) if is_crystal() else 1.0
		stylebox.bg_color = color
	if is_crystal() and state in ["normal", "hover", "pressed"]:
		Tokens.apply_action_shadow(stylebox)
	else:
		_clear_shadow(stylebox)


func apply_primary_button(button: Button, palette: Dictionary = {}) -> void:
	if button == null:
		return
	var colors := palette if not palette.is_empty() else get_accent_palette()
	var accent: Color = colors.get("accent", Tokens.ACCENT)
	var hover: Color = colors.get("hover", Tokens.ACCENT_HOVER)
	var pressed: Color = colors.get("deep", Tokens.ACCENT_DEEP)
	var fills := {"normal": accent, "hover": hover, "pressed": pressed, "hover_pressed": pressed}
	for state: String in fills:
		var box := button.get_theme_stylebox(state).duplicate() as StyleBoxFlat
		if box == null:
			continue
		box.bg_color = fills[state]
		if is_yellow_accent():
			box.border_color = get_accent_palette().get("deep", Tokens.ACCENT_DEEP)
			box.set_border_width_all(1)
		else:
			box.border_color = Color(0, 0, 0, 0)
			box.set_border_width_all(0)
		button.add_theme_stylebox_override(state, box)
	var ink := get_contrast_ink(accent)
	for color_name: String in [
		"font_color", "font_focus_color", "font_hover_color", "font_pressed_color", "font_hover_pressed_color"
	]:
		button.add_theme_color_override(color_name, ink)
	for color_name: String in [
		"icon_normal_color", "icon_focus_color", "icon_hover_color",
		"icon_pressed_color", "icon_hover_pressed_color"
	]:
		button.add_theme_color_override(color_name, ink)


func apply_navigation_rail_style(stylebox: StyleBoxFlat) -> void:
	if stylebox == null:
		return
	var palette := get_sidebar_palette()
	var surface: Color = palette.get("surface", Tokens.NAV_RAIL_BG_FLAT)
	if is_crystal():
		surface.a = _crystal_opacity(0.72)
	stylebox.bg_color = surface
	stylebox.border_color = palette.get("border", Tokens.NAV_RAIL_BORDER_FLAT)


func get_backdrop_gradient_colors() -> PackedColorArray:
	if is_dark():
		return PackedColorArray([Color("17212b"), Color("1d2b38")])
	if is_crystal():
		return PackedColorArray([Tokens.BACKDROP_START_CRYSTAL, Tokens.BACKDROP_END_CRYSTAL])
	return PackedColorArray([Tokens.BACKDROP_START_FLAT, Tokens.BACKDROP_END_FLAT])


func apply_chat_card_style(stylebox: StyleBoxFlat) -> void:
	if stylebox == null:
		return
	apply_surface_style(stylebox)
	if is_dark():
		var color := Tokens.NIGHT_CHAT
		color.a = _crystal_opacity(0.94) if is_crystal() else 1.0
		stylebox.bg_color = color
	else:
		stylebox.bg_color = Tokens.CHAT_SURFACE_CRYSTAL if is_crystal() else Tokens.SURFACE_WHITE
		stylebox.bg_color = _surface_color(stylebox.bg_color)
	if not is_crystal():
		_clear_shadow(stylebox)


func apply_composer_style(stylebox: StyleBoxFlat) -> void:
	if stylebox == null:
		return
	stylebox.bg_color = Color(0, 0, 0, 0)
	stylebox.set_border_width_all(0)


func apply_composer_box_style(stylebox: StyleBoxFlat) -> void:
	if stylebox == null:
		return
	if is_dark():
		var color := Tokens.NIGHT_RAISED
		color.a = _crystal_opacity(0.96) if is_crystal() else 1.0
		stylebox.bg_color = color
		stylebox.set_border_width_all(0)
		stylebox.border_color = Color(0, 0, 0, 0)
	else:
		stylebox.bg_color = Tokens.CHAT_COMPOSER_CRYSTAL if is_crystal() else Color("f7fbfe")
		stylebox.bg_color = _surface_color(stylebox.bg_color)
		stylebox.set_border_width_all(1)
		stylebox.border_color = (
			get_accent_palette().get("deep", Tokens.ACCENT_DEEP)
			if is_yellow_accent()
			else (Tokens.BORDER_CRYSTAL_INPUT if is_crystal() else Tokens.BORDER_FLAT)
		)
	stylebox.set_corner_radius_all(Tokens.get_surface_radius(is_crystal()))
	_clear_shadow(stylebox)


func _apply_theme() -> void:
	var signal_guard := ThemeSignalGuard.new(_theme)
	_restore_theme_colors()
	_apply_panel_themes()
	_apply_nested_input_styles()
	_apply_dropdown_styles()
	_apply_action_styles()
	_apply_chat_icon_styles()
	_apply_extended_theme()
	_apply_navigation_styles()
	var accent_palette := get_accent_palette()
	ToggleSwitch.set_theme_accent(
		accent_palette.get("accent", Tokens.ACCENT),
		accent_palette.get("hover", Tokens.ACCENT_HOVER),
		is_dark()
	)
	signal_guard.restore()
	_theme.emit_changed()
	_refresh_icons()


func _restore_theme_colors() -> void:
	for kind in _original_theme.get_type_list():
		for name in _original_theme.get_color_list(kind):
			_theme.set_color(name, kind, _original_theme.get_color(name, kind))
		for name in _original_theme.get_stylebox_list(kind):
			var original := _original_theme.get_stylebox(name, kind) as StyleBoxFlat
			var current := _stylebox_or_null(name, kind)
			if original != null and current != null:
				current.bg_color = original.bg_color
				current.border_color = original.border_color
				_copy_border_width(current, original)


static func _copy_border_width(target: StyleBoxFlat, source: StyleBoxFlat) -> void:
	target.border_width_left = source.border_width_left
	target.border_width_top = source.border_width_top
	target.border_width_right = source.border_width_right
	target.border_width_bottom = source.border_width_bottom


func _apply_extended_theme() -> void:
	var visited: Array[int] = []
	for kind in _theme.get_type_list():
		for name in _theme.get_color_list(kind):
			_theme.set_color(name, kind, _appearance_color(_theme.get_color(name, kind), true))
		for name in _theme.get_stylebox_list(kind):
			var box := _stylebox_or_null(name, kind)
			if box == null or visited.has(box.get_instance_id()):
				continue
			visited.append(box.get_instance_id())
			box.bg_color = _surface_color(box.bg_color)
			if _has_visible_border(box):
				box.border_color = _appearance_color(box.border_color, false)
	_apply_font_preferences()


static func _has_visible_border(box: StyleBoxFlat) -> bool:
	return (
		box.border_width_left > 0
		or box.border_width_top > 0
		or box.border_width_right > 0
		or box.border_width_bottom > 0
	)


func _surface_color(color: Color) -> Color:
	color = _appearance_color(color, false)
	if is_crystal() and color.a > 0.0:
		color.a = _crystal_opacity(color.a)
	return color


func _appearance_color(color: Color, text: bool) -> Color:
	var result := color
	var active_theme := get_active_theme_id()
	if (
		active_theme not in ["tianyi", Preferences.THEME_NIGHT_ACCENT]
		and color.h > 0.48
		and color.h < 0.65
	):
		result = Color.from_hsv(get_accent_palette().get("accent", Tokens.ACCENT).h, color.s, color.v, color.a)
	if is_dark():
		result = _dark_color(result, text)
	return result


func _dark_color(color: Color, text: bool) -> Color:
	if text and color.get_luminance() < 0.5:
		return Color(0.84, 0.89, 0.93, color.a)
	if not text and color.get_luminance() > 0.5:
		var shade := Color("202e3b").lerp(Color("334a5d"), 1.0 - color.get_luminance())
		shade.a = color.a
		return shade
	return color


func _apply_font_preferences() -> void:
	var family := get_font_family()
	if family != _applied_font_family:
		_applied_font_family = family
		var font: Font = _original_theme.default_font
		var families := {"yahei": "Microsoft YaHei", "simhei": "SimHei", "kaiti": "KaiTi",
			"fangsong": "FangSong", "consolas": "Consolas"}
		if families.has(family):
			if not _system_font_cache.has(family):
				var system_font := SystemFont.new()
				system_font.font_names = PackedStringArray([families[family]])
				_system_font_cache[family] = system_font
			font = _system_font_cache[family]
		_theme.default_font = font
	var font_size := get_chat_font_size()
	if font_size != _applied_chat_font_size:
		_applied_chat_font_size = font_size
		for kind in ["ChatMessageText", "MessageText"]:
			_theme.set_font_size("normal_font_size", kind, font_size)
			_theme.set_font_size("font_size", kind, font_size)


func _apply_navigation_styles() -> void:
	var palette := get_sidebar_palette()
	var hover: Color = palette.get("hover", Tokens.NAV_HOVER_RGB)
	var pressed: Color = palette.get("selected_block", Tokens.NAV_PRESSED_RGB)
	if is_crystal():
		hover.a = minf(hover.a, _crystal_opacity(0.72))
		pressed.a = minf(pressed.a, _crystal_opacity(0.72))
	var colors := {"normal": Color(0, 0, 0, 0), "hover": hover, "pressed": pressed, "hover_pressed": pressed}
	for state in colors:
		var navigation := _theme.get_stylebox(state, "NavigationButton") as StyleBoxFlat
		if navigation == null:
			continue
		navigation.content_margin_left = 6.0
		navigation.content_margin_right = 6.0
		navigation.content_margin_top = SPACE_SM
		navigation.content_margin_bottom = SPACE_SM
		navigation.set_corner_radius_all(Tokens.get_surface_radius(is_crystal()))
		navigation.bg_color = colors[state]
		var is_active: bool = state in ["pressed", "hover_pressed"]
		navigation.set_border_width_all(1 if is_active else 0)
		if is_active:
			navigation.border_color = palette.get("selected_block_border", Tokens.ACCENT)
	var focus := _stylebox_or_null("focus", "NavigationButton")
	if focus != null:
		focus.set_corner_radius_all(Tokens.get_surface_radius(is_crystal()))
		focus.border_color = palette.get("selected_ink", Tokens.ACCENT_DEEP)
	_theme.set_font_size("font_size", "NavigationButton", 12)
	_theme.set_constant("h_separation", "NavigationButton", 8)
	var normal_ink: Color = palette.get("normal_ink", Tokens.CONTROL_INK)
	var selected_ink: Color = palette.get("selected_ink", Tokens.ACCENT_DEEP)
	_theme.set_color("font_color", "NavigationButton", normal_ink)
	_theme.set_color("font_focus_color", "NavigationButton", selected_ink)
	_theme.set_color("font_hover_color", "NavigationButton", selected_ink)
	_theme.set_color("font_pressed_color", "NavigationButton", selected_ink)
	_theme.set_color("font_hover_pressed_color", "NavigationButton", selected_ink)
	_theme.set_color("icon_normal_color", "NavigationButton", normal_ink)
	_theme.set_color("icon_hover_color", "NavigationButton", selected_ink)
	_theme.set_color("icon_pressed_color", "NavigationButton", selected_ink)
	_theme.set_color("icon_hover_pressed_color", "NavigationButton", selected_ink)
	_theme.set_color("icon_focus_color", "NavigationButton", selected_ink)


func _apply_panel_themes() -> void:
	_apply_surface_group("panel", ["AppSurface", "PanelContainer", "DropdownPopup", "PopupPanel", "PopupMenu", "ModelCard", "SettingsCard", "DynamicsSurface", "DynamicsDetailSurface"])
	_apply_dialog_surfaces()
	_apply_chat_surface()
	_apply_window_shell_surface()
	_apply_banner_surface()
	_apply_toast_surface()
	_apply_surface_padding()
	_apply_terminal_surface()
	_apply_post_group()


func _apply_window_shell_surface() -> void:
	var shell := _stylebox_or_null("panel", "WindowShellSurface")
	if shell == null:
		return
	shell.set_corner_radius_all(0)
	shell.set_border_width_all(0)
	_clear_shadow(shell)
	if is_dark():
		shell.bg_color = Tokens.NIGHT_CANVAS
	else:
		shell.bg_color = Tokens.WINDOW_BG_CRYSTAL if is_crystal() else Tokens.WINDOW_BG_FLAT


func _apply_banner_surface() -> void:
	var banner := _stylebox_or_null("panel", "StatusBannerSurface")
	if banner != null:
		apply_banner_palette(banner, StatusKind.MUTED)


func _apply_terminal_surface() -> void:
	var terminal := _stylebox_or_null("normal", "TerminalSurface")
	if terminal == null:
		return
	terminal.set_corner_radius_all(Tokens.get_surface_radius(is_crystal()))
	terminal.set_border_width_all(1)
	terminal.border_color = Color(0.145098, 0.215686, 0.27451, 1)
	terminal.bg_color = Color(0.06666667, 0.09803922, 0.13725491, 1.0)
	_clear_shadow(terminal)


func _apply_dialog_surfaces() -> void:
	for kind in ["DialogSurface", "LoginDialog"]:
		var panel := _stylebox_or_null("panel", kind)
		if panel == null:
			continue
		apply_surface_style(panel)
		if not is_dark():
			panel.bg_color = Color(1, 1, 1, 1)
		if kind == "LoginDialog":
			_clear_shadow(panel)
	_apply_modal_surface()


func _apply_modal_surface() -> void:
	var panel := _stylebox_or_null("panel", "SettingsDialogSurface")
	if panel == null:
		return
	apply_surface_style(panel)
	panel.bg_color = Tokens.NIGHT_SURFACE if is_dark() else Tokens.SURFACE_WHITE
	panel.set_border_width_all(1 if is_yellow_accent() else 0)
	if is_yellow_accent():
		panel.border_color = get_accent_palette().get("deep", Tokens.ACCENT_DEEP)
	panel.set_corner_radius_all(Tokens.get_surface_radius(is_crystal()))
	panel.content_margin_left = SPACE_XL
	panel.content_margin_right = SPACE_XL
	panel.content_margin_top = SPACE_XL
	panel.content_margin_bottom = SPACE_XL
	panel.shadow_color = Tokens.SHADOW_DIALOG
	panel.shadow_size = Tokens.MODAL_SHADOW_SIZE
	panel.shadow_offset = Tokens.MODAL_SHADOW_OFFSET


func _apply_toast_surface() -> void:
	var toast := _stylebox_or_null("panel", "SettingsToast")
	if toast != null:
		apply_toast_style(toast, "info")


func _apply_surface_padding() -> void:
	for kind in ["AppSurface", "PanelContainer", "ModelCard", "SettingsCard"]:
		_set_panel_padding(kind, SPACE_LG, SPACE_LG)
	_set_panel_padding("DialogSurface", SPACE_XL, SPACE_XL)
	_set_panel_padding("SettingsDialogSurface", SPACE_XL, SPACE_XL)


func _set_panel_padding(kind: String, horizontal: float, vertical: float) -> void:
	var panel := _stylebox_or_null("panel", kind)
	if panel == null:
		return
	panel.content_margin_left = horizontal
	panel.content_margin_right = horizontal
	panel.content_margin_top = vertical
	panel.content_margin_bottom = vertical


func _apply_surface_group(property: String, kinds: Array) -> void:
	for kind in kinds:
		var panel := _stylebox_or_null(property, kind)
		if panel != null:
			apply_surface_style(panel)


func _apply_nested_input_styles() -> void:
	var radius := Tokens.get_nested_radius(is_crystal())
	var accent: Color = get_accent_palette().get("accent", Tokens.ACCENT)
	var deep: Color = get_accent_palette().get("deep", Tokens.ACCENT_DEEP)
	for kind in ["SettingsLineEdit", "SettingsTextEdit"]:
		for state in ["normal", "read_only", "focus"]:
			var box := _stylebox_or_null(state, kind)
			if box == null:
				continue
			box.set_corner_radius_all(radius)
			if is_dark():
				box.bg_color = Tokens.NIGHT_RAISED if state != "read_only" else Tokens.NIGHT_SURFACE
				if state == "focus":
					box.border_color = accent
					box.set_border_width_all(2)
				else:
					box.border_color = Color(0, 0, 0, 0)
					box.set_border_width_all(0)
			elif is_yellow_accent():
				box.border_color = deep
				box.set_border_width_all(2 if state == "focus" else 1)


func _apply_dropdown_styles() -> void:
	var trigger_radius := Tokens.get_surface_radius(is_crystal())
	var accent: Color = get_accent_palette().get("accent", Tokens.ACCENT)
	var deep: Color = get_accent_palette().get("deep", Tokens.ACCENT_DEEP)
	for state in ["normal", "hover", "pressed", "disabled", "focus"]:
		var trigger := _stylebox_or_null(state, "DropdownTrigger")
		if trigger == null:
			continue
		_apply_dropdown_trigger(state, trigger, trigger_radius, accent, deep)
	_apply_dropdown_popup(trigger_radius, deep)
	var item_radius := Tokens.get_dropdown_item_radius(is_crystal())
	for kind in ["DropdownItem", "DropdownItemSelected"]:
		for state in ["normal", "hover", "pressed", "disabled", "focus"]:
			var item := _stylebox_or_null(state, kind)
			if item == null:
				continue
			_apply_dropdown_item(kind, state, item, item_radius, deep)


func _apply_dropdown_trigger(
	state: String, trigger: StyleBoxFlat, radius: int, accent: Color, deep: Color
) -> void:
	trigger.set_corner_radius_all(radius)
	if is_dark():
		trigger.bg_color = {
			"normal": Tokens.NIGHT_RAISED,
			"hover": Color("32363a"),
			"pressed": Color("3a3e42"),
			"disabled": Tokens.NIGHT_SURFACE,
			"focus": Color(0, 0, 0, 0),
		}.get(state, Tokens.NIGHT_RAISED)
		if state == "focus":
			trigger.border_color = accent
			trigger.set_border_width_all(2)
		else:
			trigger.border_color = Color(0, 0, 0, 0)
			trigger.set_border_width_all(0)
	elif is_yellow_accent():
		trigger.border_color = deep
		trigger.set_border_width_all(2 if state == "focus" else 1)


func _apply_dropdown_popup(radius: int, deep: Color) -> void:
	var popup := _stylebox_or_null("panel", "DropdownPopup")
	if popup == null:
		return
	if is_dark():
		popup.bg_color = Tokens.NIGHT_RAISED
		popup.border_color = Color(0, 0, 0, 0)
		popup.set_border_width_all(0)
	else:
		popup.bg_color = Tokens.SURFACE_WHITE
		popup.border_color = deep if is_yellow_accent() else (
			Tokens.BORDER_CRYSTAL if is_crystal() else Tokens.BORDER_DROPDOWN_FLAT
		)
		popup.set_border_width_all(1)
	popup.set_corner_radius_all(radius)
	Tokens.apply_popup_shadow(popup, is_crystal())


func _apply_dropdown_item(
	kind: String, state: String, item: StyleBoxFlat, radius: int, deep: Color
) -> void:
	item.set_corner_radius_all(radius)
	var selected: bool = kind == "DropdownItemSelected"
	if is_dark():
		item.bg_color = {
			"normal": Color(0, 0, 0, 0),
			"hover": Color("32363a"),
			"pressed": Color("3a3e42"),
			"disabled": Color(0, 0, 0, 0),
			"focus": Color(0, 0, 0, 0),
		}.get(state, Color(0, 0, 0, 0))
		if selected:
			item.bg_color = Color("36393d")
		item.border_color = Color(0, 0, 0, 0)
		item.set_border_width_all(0)
	elif is_yellow_accent():
		item.border_color = deep
		item.set_border_width_all(1 if selected else 0)


func _apply_action_styles() -> void:
	var accent: Color = get_accent_palette().get("accent", Tokens.ACCENT)
	var deep: Color = get_accent_palette().get("deep", Tokens.ACCENT_DEEP)
	for variant in ["PrimaryButton", "SettingsButton", "SettingsPrimaryButton", "SettingsDangerButton", "ChatPillButton"]:
		for state in ["normal", "hover", "pressed", "disabled", "focus"]:
			var style := _stylebox_or_null(state, variant)
			if style == null:
				continue
			apply_action_style(style, state)
			if is_dark():
				if state == "focus":
					style.border_color = accent
					style.set_border_width_all(2)
				else:
					style.border_color = Color(0, 0, 0, 0)
					style.set_border_width_all(0)
			elif is_yellow_accent() and variant != "SettingsDangerButton":
				style.border_color = deep
				style.set_border_width_all(2 if state == "focus" else 1)
	var link_radius := Tokens.RADIUS_DROPDOWN_CRYSTAL if is_crystal() else Tokens.RADIUS_DROPDOWN_FLAT
	for state in ["normal", "hover", "pressed", "disabled"]:
		var link := _stylebox_or_null(state, "InlineLinkButton")
		if link != null:
			link.set_corner_radius_all(link_radius)


func _apply_chat_icon_styles() -> void:
	if not _theme.has_stylebox("hover", "ChatIconButton"):
		return
	var radius := Tokens.get_surface_radius(is_crystal())
	for state in ["normal", "hover", "pressed", "disabled", "focus"]:
		var style := _stylebox_or_null(state, "ChatIconButton")
		if style == null:
			continue
		style.set_corner_radius_all(radius)
		style.content_margin_left = 0
		style.content_margin_top = 0
		style.content_margin_right = 0
		style.content_margin_bottom = 0
		if state in ["hover", "pressed", "focus"]:
			var color := style.bg_color
			color.a = (0.84 if state == "pressed" else 0.72) if is_crystal() else 1.0
			style.bg_color = color
		if is_crystal() and state in ["hover", "pressed"]:
			style.shadow_color = Tokens.SHADOW_ICON
			style.shadow_size = 3
			style.shadow_offset = Vector2(0, 1)
		else:
			_clear_shadow(style)


func _apply_chat_surface() -> void:
	var chat := _stylebox_or_null("panel", "ChatSurface")
	if chat == null:
		return
	chat.set_corner_radius_all(12 if is_crystal() else 10)
	if is_dark():
		var color := Tokens.NIGHT_CHAT
		color.a = _crystal_opacity(0.94) if is_crystal() else 1.0
		chat.bg_color = color
		chat.border_color = Color(0, 0, 0, 0)
		chat.set_border_width_all(0)
	else:
		chat.set_border_width_all(1)
		chat.border_color = (
			get_accent_palette().get("deep", Tokens.ACCENT_DEEP)
			if is_yellow_accent()
			else (Tokens.BORDER_CRYSTAL if is_crystal() else Tokens.BORDER_FLAT)
		)
		var color := chat.bg_color
		color.a = 0.92 if is_crystal() else 1.0
		chat.bg_color = color
	_clear_shadow(chat)


func _apply_post_group() -> void:
	for kind in ["normal", "hover", "pressed", "selected", "focus"]:
		var post := _stylebox_or_null(kind, "DynamicsPost")
		if post != null:
			apply_post_style(post, kind == "selected")


func _apply_shadow(stylebox: StyleBoxFlat) -> void:
	if is_crystal():
		stylebox.shadow_color = Tokens.SHADOW_CARD
		stylebox.shadow_size = 12
		stylebox.shadow_offset = Vector2(0, 4)
	else:
		_clear_shadow(stylebox)


func _clear_shadow(stylebox: StyleBoxFlat) -> void:
	stylebox.shadow_color = Tokens.SHADOW_CLEAR
	stylebox.shadow_size = 0
	stylebox.shadow_offset = Vector2.ZERO


func _stylebox_or_null(state: String, kind: String) -> StyleBoxFlat:
	if not _theme.has_stylebox(state, kind):
		return null
	return _theme.get_stylebox(state, kind) as StyleBoxFlat
