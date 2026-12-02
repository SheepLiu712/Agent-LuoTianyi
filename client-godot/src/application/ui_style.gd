extends RefCounted
## Central theme & appearance state engine backed by DesignTokens.
signal style_changed
signal before_dark_mode_changed(to_dark: bool, origin_viewport: Viewport, origin_pos: Vector2)
signal before_theme_transition(expand_new: bool, origin_viewport: Viewport, origin_pos: Vector2)

const Tokens = preload("res://src/ui/design_tokens.gd")
const Preferences = preload("res://src/application/client_preferences.gd")
const SECTION := "ui"
const THEME_PATH := "res://theme/app_theme.tres"

const CRYSTAL_OWN_BUBBLE := Tokens.BUBBLE_OWN_CRYSTAL
const CRYSTAL_OTHER_BUBBLE := Tokens.BUBBLE_OTHER_CRYSTAL
const CRYSTAL_TIME_CHIP := Tokens.TIME_CHIP_CRYSTAL

const SPACE_XS := Tokens.SPACE_XS
const SPACE_SM := Tokens.SPACE_SM
const SPACE_MD := Tokens.SPACE_MD
const SPACE_LG := Tokens.SPACE_LG
const SPACE_XL := Tokens.SPACE_XL
const SPACE_XXL := Tokens.SPACE_XXL

const TOAST_COLORS := Tokens.TOAST_COLORS
const STATUS_PALETTES := Tokens.STATUS_PALETTES

var ui_style := "flat"
var icon_style := "svg"
var reduced_motion := false
var default_preview_image := true
var _store: Resource
var _logger: RefCounted
var _icon_registry: Array[Dictionary] = []
var _theme: Theme = preload(THEME_PATH)
static var _original_theme: Theme = preload(THEME_PATH).duplicate(true)
var _preferences: RefCounted
var _window_system: Resource
var _extended_values: Dictionary = Preferences.defaults()
var _pending_origin_vp: WeakRef = null
var _pending_origin_pos := Vector2(-1.0, -1.0)
var _has_pending_origin := false
var _applied_font_family := ""
var _applied_chat_font_size := -1
static var _system_font_cache: Dictionary = {}


func set_logger(logger: RefCounted) -> void:
	_logger = logger


func configure(store: Resource) -> void:
	_store = store
	var prefs := Preferences.new()
	prefs.set_logger(_logger)
	prefs.configure(store)
	_read_preferences(prefs)
	_apply_theme()


func save_preferences(style: String, icons: String, reduce_motion: Variant = null, preview_image: Variant = null) -> Error:
	if style not in ["flat", "crystal"] or icons not in ["svg", "emoji"]:
		return ERR_INVALID_PARAMETER
	var next_reduced: bool = reduced_motion if reduce_motion == null else bool(reduce_motion)
	var next_preview: bool = default_preview_image if preview_image == null else bool(preview_image)
	if _preferences_unchanged(style, icons, next_reduced, next_preview):
		return OK
	if _preferences != null:
		return _preferences.save_values({"ui_style": style, "icon_style": icons,
			"reduced_motion": next_reduced, "default_preview_image": next_preview})
	if _store == null:
		return ERR_UNCONFIGURED
	var motion_changed := next_reduced != reduced_motion
	var preview_changed := next_preview != default_preview_image
	var snapshot := _snapshot_store(motion_changed, preview_changed)
	var theme_changed := ui_style != style
	var icons_changed := icon_style != icons
	_write_store_preferences(style, icons, next_reduced, motion_changed, next_preview, preview_changed)
	var error: Error = _store.save_settings()
	if error != OK:
		_restore_store_preferences(snapshot)
		return error
	ui_style = style
	icon_style = icons
	reduced_motion = next_reduced
	default_preview_image = next_preview
	if theme_changed:
		_apply_theme()
	if icons_changed:
		_refresh_icons()
	style_changed.emit()
	return OK


func _preferences_unchanged(style: String, icons: String, next_reduced: bool, next_preview: bool) -> bool:
	return style == ui_style and icons == icon_style and next_reduced == reduced_motion and next_preview == default_preview_image


func _snapshot_store(include_motion: bool, include_preview: bool) -> Dictionary:
	var snap := {
		"style": _store.get_value(SECTION, "style", "flat"),
		"icons": _store.get_value(SECTION, "icons", "svg"),
	}
	if include_motion:
		snap["reduced_motion"] = _store.get_value(SECTION, "reduced_motion", false)
	if include_preview:
		snap["default_preview_image"] = _store.get_value(SECTION, "default_preview_image", true)
	return snap


func _write_store_preferences(style: String, icons: String, next_reduced: bool, include_motion: bool, next_preview: bool, include_preview: bool) -> void:
	_store.set_value(SECTION, "style", style)
	_store.set_value(SECTION, "icons", icons)
	if include_motion:
		_store.set_value(SECTION, "reduced_motion", next_reduced)
	if include_preview:
		_store.set_value(SECTION, "default_preview_image", next_preview)


func _restore_store_preferences(snapshot: Dictionary) -> void:
	for key in snapshot:
		_store.set_value(SECTION, key, snapshot[key])


func is_crystal() -> bool:
	return ui_style == "crystal"


func uses_emoji() -> bool:
	return icon_style == "emoji"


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


func _notify_before_theme_transition(prev_dark: bool) -> void:
	var next_dark := is_dark()
	var origin := _consume_transition_origin()
	if next_dark != prev_dark:
		before_dark_mode_changed.emit(next_dark, origin.viewport, origin.pos)
		before_theme_transition.emit(next_dark, origin.viewport, origin.pos)


func set_window_system(ws: Resource) -> void:
	var prev_dark := is_dark()
	_window_system = ws
	_notify_before_theme_transition(prev_dark)
	_apply_theme()
	style_changed.emit()


func set_preferences(prefs: RefCounted) -> void:
	if _preferences != null and _preferences.changed.is_connected(_on_preferences_changed):
		_preferences.changed.disconnect(_on_preferences_changed)
	_preferences = prefs
	if _preferences != null:
		_preferences.changed.connect(_on_preferences_changed)
		sync_from_preferences(_preferences)


func sync_from_preferences(prefs: RefCounted) -> void:
	if prefs == null:
		return
	var prev_dark := is_dark()
	var prev_icon_style := icon_style
	_read_preferences(prefs)
	_notify_before_theme_transition(prev_dark)
	_apply_theme()
	if icon_style != prev_icon_style:
		_refresh_icons()
	style_changed.emit()


func _read_preferences(prefs: RefCounted) -> void:
	_extended_values = prefs.get_all()
	ui_style = str(prefs.get_value("ui_style"))
	icon_style = str(prefs.get_value("icon_style"))
	reduced_motion = bool(prefs.get_value("reduced_motion"))
	default_preview_image = bool(prefs.get_value("default_preview_image"))


func _on_preferences_changed(_keys: Array[String]) -> void:
	sync_from_preferences(_preferences)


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


func accent_palette() -> Dictionary:
	return Preferences.accent_palette(get_accent_preset())


func get_bubble_me_color() -> Color:
	return Color(str(_extended_values.get("bubble_me_color", "#cbe9ff")))


func get_bubble_role_color() -> Color:
	return Color(str(_extended_values.get("bubble_role_color", "#f2f7fb")))


func get_font_family() -> String:
	return str(_extended_values.get("font_family", "default"))


func get_chat_font_size() -> int:
	return int(_extended_values.get("chat_font_size", 14))


func get_chat_density() -> String:
	return str(_extended_values.get("chat_density", "standard"))


func get_chat_spacing() -> int:
	return int({"compact": 6, "standard": 12, "spacious": 20}.get(get_chat_density(), 12))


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
	for key in icons:
		register_icon(view.get_node("%" + key), icons[key])


func register_icon(button: Button, icon_name: String) -> void:
	var alive: Array[Dictionary] = []
	for entry in _icon_registry:
		var target = entry.button.get_ref()
		if target != null and target != button:
			alive.append(entry)
	alive.append({"button": weakref(button), "name": icon_name})
	_icon_registry = alive
	_apply_icon(button, icon_name)


func _refresh_icons() -> void:
	var alive: Array[Dictionary] = []
	for entry in _icon_registry:
		var button = entry.button.get_ref()
		if button == null:
			continue
		_apply_icon(button, entry.name)
		alive.append(entry)
	_icon_registry = alive


func _apply_icon(button: Button, icon_name: String) -> void:
	button.icon = load(Tokens.icon_path(icon_name, uses_emoji()))
	button.expand_icon = false
	button.add_theme_constant_override("icon_max_width", Tokens.ICON_SIZE)
	button.add_theme_color_override("icon_disabled_color", Color(0.43, 0.51, 0.55, 0.68))


static func status_palette(kind: String) -> Dictionary:
	return Tokens.STATUS_PALETTES.get(kind, Tokens.STATUS_PALETTES.muted)


static func apply_banner_box(stylebox: StyleBoxFlat, kind: String, crystal: bool = false) -> void:
	if stylebox == null:
		return
	var palette := status_palette(kind)
	var bg: Color = palette.bg
	bg.a = 0.92 if crystal else 1.0
	stylebox.bg_color = bg
	stylebox.border_color = palette.border
	stylebox.set_border_width_all(1)
	stylebox.set_corner_radius_all(Tokens.surface_radius(crystal))
	stylebox.content_margin_left = SPACE_MD
	stylebox.content_margin_right = SPACE_MD
	stylebox.content_margin_top = SPACE_SM
	stylebox.content_margin_bottom = SPACE_SM


func bubble_color(own: bool, base: Color) -> Color:
	var color := base
	var key := "bubble_me_color" if own else "bubble_role_color"
	if _extended_values.get(key) != Preferences.defaults()[key]:
		color = get_bubble_me_color() if own else get_bubble_role_color()
	elif is_crystal():
		color = Tokens.BUBBLE_OWN_CRYSTAL if own else Tokens.BUBBLE_OTHER_CRYSTAL
	color = _appearance_color(color, false)
	if is_crystal():
		color.a = _crystal_opacity(color.a)
	return color


func time_chip_color(base: Color) -> Color:
	var color: Color = Tokens.TIME_CHIP_CRYSTAL if is_crystal() else base
	color = _appearance_color(color, false)
	if is_crystal():
		color.a = _crystal_opacity(color.a)
	return color


func apply_bubble_style(stylebox: StyleBoxFlat) -> void:
	stylebox.set_corner_radius_all(Tokens.surface_radius(is_crystal()))
	stylebox.set_border_width_all(1)
	stylebox.border_color = Tokens.BORDER_CRYSTAL_SOFT if is_crystal() else Tokens.BORDER_FLAT
	var color := stylebox.bg_color
	color.a = minf(color.a, _crystal_opacity(0.94)) if is_crystal() else 1.0
	stylebox.bg_color = color
	if is_crystal():
		stylebox.shadow_color = Tokens.SHADOW_BUBBLE
		stylebox.shadow_size = 8
		stylebox.shadow_offset = Vector2(0, 3)
	else:
		_clear_shadow(stylebox)


func apply_surface_style(stylebox: StyleBoxFlat) -> void:
	stylebox.set_corner_radius_all(Tokens.surface_radius(is_crystal()))
	stylebox.set_border_width_all(1)
	stylebox.border_color = Tokens.BORDER_CRYSTAL if is_crystal() else Tokens.BORDER_FLAT
	var color := stylebox.bg_color
	color.a = _crystal_opacity(0.92) if is_crystal() else 1.0
	stylebox.bg_color = _appearance_color(color, false)
	_apply_shadow(stylebox)


func apply_post_style(stylebox: StyleBoxFlat, selected: bool) -> void:
	stylebox.set_corner_radius_all(8 if is_crystal() else 6)
	stylebox.set_border_width_all(1)
	if selected:
		stylebox.border_color = Tokens.BORDER_CRYSTAL_SELECTED if is_crystal() else Color("8dd4fa")
	else:
		stylebox.border_color = Tokens.BORDER_CRYSTAL_POST if is_crystal() else Color(1, 1, 1, 0)
	_clear_shadow(stylebox)


func apply_input_style(stylebox: StyleBoxFlat) -> void:
	stylebox.set_corner_radius_all(Tokens.surface_radius(is_crystal()))
	stylebox.set_border_width_all(1)
	stylebox.border_color = Tokens.BORDER_CRYSTAL_INPUT if is_crystal() else Tokens.BORDER_FLAT
	var color := stylebox.bg_color
	color.a = _crystal_opacity(0.90) if is_crystal() else 1.0
	stylebox.bg_color = _appearance_color(color, false)
	stylebox.shadow_color = Tokens.SHADOW_CARD if is_crystal() else Tokens.SHADOW_CLEAR
	stylebox.shadow_size = 3 if is_crystal() else 0
	stylebox.shadow_offset = Vector2(0, 1) if is_crystal() else Vector2.ZERO


func apply_toast_style(stylebox: StyleBoxFlat, kind: String) -> void:
	if stylebox == null:
		return
	apply_surface_style(stylebox)
	stylebox.content_margin_left = SPACE_LG
	stylebox.content_margin_right = SPACE_LG
	stylebox.content_margin_top = SPACE_SM
	stylebox.content_margin_bottom = SPACE_SM
	var palette: Dictionary = Tokens.TOAST_COLORS.get(kind, Tokens.TOAST_COLORS.info)
	var background: Color = palette.get("bg", Color.WHITE)
	background.a = _crystal_opacity(0.94) if is_crystal() else 1.0
	stylebox.bg_color = background
	stylebox.border_color = palette.get("border", Tokens.ACCENT_DEEP)
	stylebox.set_border_width_all(1)


func apply_action_style(stylebox: StyleBoxFlat, state: String) -> void:
	stylebox.set_corner_radius_all(Tokens.surface_radius(is_crystal()))
	if state != "focus":
		var color := stylebox.bg_color
		color.a = minf(color.a, _crystal_opacity(0.94)) if is_crystal() else 1.0
		stylebox.bg_color = color
	if is_crystal() and state in ["normal", "hover", "pressed"]:
		stylebox.shadow_color = Tokens.SHADOW_ACTION
		stylebox.shadow_size = 6
		stylebox.shadow_offset = Vector2(0, 2)
	else:
		_clear_shadow(stylebox)


func apply_navigation_rail_style(stylebox: StyleBoxFlat) -> void:
	if stylebox == null:
		return
	stylebox.bg_color = Tokens.NAV_RAIL_BG_CRYSTAL if is_crystal() else Tokens.NAV_RAIL_BG_FLAT
	stylebox.bg_color = _surface_color(stylebox.bg_color)
	stylebox.border_color = Tokens.NAV_RAIL_BORDER_CRYSTAL if is_crystal() else Tokens.NAV_RAIL_BORDER_FLAT


func backdrop_gradient_colors() -> PackedColorArray:
	if is_dark():
		return PackedColorArray([Color("17212b"), Color("1d2b38")])
	if is_crystal():
		return PackedColorArray([Tokens.BACKDROP_START_CRYSTAL, Tokens.BACKDROP_END_CRYSTAL])
	return PackedColorArray([Tokens.BACKDROP_START_FLAT, Tokens.BACKDROP_END_FLAT])


func apply_chat_card_style(stylebox: StyleBoxFlat) -> void:
	if stylebox == null:
		return
	apply_surface_style(stylebox)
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
	stylebox.bg_color = Tokens.CHAT_COMPOSER_CRYSTAL if is_crystal() else Color("f7fbfe")
	stylebox.bg_color = _surface_color(stylebox.bg_color)
	stylebox.set_border_width_all(1)
	stylebox.border_color = Tokens.BORDER_CRYSTAL_INPUT if is_crystal() else Tokens.BORDER_FLAT
	stylebox.set_corner_radius_all(Tokens.surface_radius(is_crystal()))
	_clear_shadow(stylebox)


func _apply_theme() -> void:
	_theme.set_block_signals(true)
	_restore_theme_colors()
	_apply_navigation_styles()
	_apply_panel_themes()
	_apply_nested_input_styles()
	_apply_dropdown_styles()
	_apply_action_styles()
	_apply_chat_icon_styles()
	_apply_extended_theme()
	_theme.set_block_signals(false)
	_theme.emit_changed()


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
			box.border_color = _appearance_color(box.border_color, false)
	_apply_font_preferences()


func _surface_color(color: Color) -> Color:
	color = _appearance_color(color, false)
	if is_crystal() and color.a > 0.0:
		color.a = _crystal_opacity(color.a)
	return color


func _appearance_color(color: Color, text: bool) -> Color:
	var result := color
	if get_accent_preset() != "tianyi" and color.h > 0.48 and color.h < 0.65:
		result = Color.from_hsv(accent_palette().accent.h, color.s, color.v, color.a)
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
	var hover := Tokens.NAV_HOVER_RGB
	hover.a = 0.72 if is_crystal() else 1.0
	var pressed := Tokens.NAV_PRESSED_RGB
	pressed.a = 0.88 if is_crystal() else 1.0
	var colors := {"normal": Color(0, 0, 0, 0), "hover": hover, "pressed": pressed, "hover_pressed": pressed}
	for state in colors:
		var navigation := _theme.get_stylebox(state, "NavigationButton") as StyleBoxFlat
		if navigation == null:
			continue
		navigation.content_margin_left = 6.0
		navigation.content_margin_right = 6.0
		navigation.content_margin_top = SPACE_SM
		navigation.content_margin_bottom = SPACE_SM
		navigation.set_corner_radius_all(Tokens.surface_radius(is_crystal()))
		navigation.bg_color = colors[state]
	var focus := _stylebox_or_null("focus", "NavigationButton")
	if focus != null:
		focus.set_corner_radius_all(Tokens.surface_radius(is_crystal()))
	_theme.set_font_size("font_size", "NavigationButton", 12)
	_theme.set_constant("h_separation", "NavigationButton", 8)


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
	shell.bg_color = Tokens.WINDOW_BG_CRYSTAL if is_crystal() else Tokens.WINDOW_BG_FLAT


func _apply_banner_surface() -> void:
	var banner := _stylebox_or_null("panel", "StatusBannerSurface")
	if banner != null:
		apply_banner_box(banner, "muted", is_crystal())


func _apply_terminal_surface() -> void:
	var terminal := _stylebox_or_null("normal", "TerminalSurface")
	if terminal == null:
		return
	terminal.set_corner_radius_all(Tokens.surface_radius(is_crystal()))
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
		panel.bg_color = Color(1, 1, 1, 1)
		if kind == "LoginDialog":
			_clear_shadow(panel)
	_apply_modal_surface()


func _apply_modal_surface() -> void:
	var panel := _stylebox_or_null("panel", "SettingsDialogSurface")
	if panel == null:
		return
	apply_surface_style(panel)
	panel.bg_color = Color(1, 1, 1, 1)
	panel.set_border_width_all(0)
	panel.content_margin_left = SPACE_XL
	panel.content_margin_right = SPACE_XL
	panel.content_margin_top = SPACE_XL
	panel.content_margin_bottom = SPACE_XL
	panel.shadow_color = Tokens.SHADOW_DIALOG
	panel.shadow_size = 14
	panel.shadow_offset = Vector2(0, 6)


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
	var radius := Tokens.nested_radius(is_crystal())
	for kind in ["SettingsLineEdit", "SettingsTextEdit"]:
		for state in ["normal", "read_only", "focus"]:
			var box := _stylebox_or_null(state, kind)
			if box != null:
				box.set_corner_radius_all(radius)


func _apply_dropdown_styles() -> void:
	var trigger_radius := Tokens.surface_radius(is_crystal())
	for state in ["normal", "hover", "pressed", "disabled", "focus"]:
		var trigger := _stylebox_or_null(state, "DropdownTrigger")
		if trigger != null:
			trigger.set_corner_radius_all(trigger_radius)
	var popup := _stylebox_or_null("panel", "DropdownPopup")
	if popup != null:
		popup.bg_color = Tokens.SURFACE_WHITE
		popup.set_corner_radius_all(trigger_radius)
		popup.border_color = Tokens.BORDER_CRYSTAL if is_crystal() else Tokens.BORDER_DROPDOWN_FLAT
		popup.shadow_color = Tokens.SHADOW_DIALOG
		popup.shadow_size = 12 if is_crystal() else 8
		popup.shadow_offset = Vector2(0, 4) if is_crystal() else Vector2(0, 3)
	var item_radius := Tokens.dropdown_item_radius(is_crystal())
	for kind in ["DropdownItem", "DropdownItemSelected"]:
		for state in ["normal", "hover", "pressed", "disabled", "focus"]:
			var item := _stylebox_or_null(state, kind)
			if item != null:
				item.set_corner_radius_all(item_radius)


func _apply_action_styles() -> void:
	for variant in ["PrimaryButton", "SettingsButton", "SettingsPrimaryButton", "SettingsDangerButton", "ChatPillButton"]:
		for state in ["normal", "hover", "pressed", "disabled", "focus"]:
			var style := _stylebox_or_null(state, variant)
			if style != null:
				apply_action_style(style, state)
	var link_radius := Tokens.RADIUS_DROPDOWN_CRYSTAL if is_crystal() else Tokens.RADIUS_DROPDOWN_FLAT
	for state in ["normal", "hover", "pressed", "disabled"]:
		var link := _stylebox_or_null(state, "InlineLinkButton")
		if link != null:
			link.set_corner_radius_all(link_radius)


func _apply_chat_icon_styles() -> void:
	if not _theme.has_stylebox("hover", "ChatIconButton"):
		return
	var radius := Tokens.surface_radius(is_crystal())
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
	chat.set_border_width_all(1)
	chat.border_color = Tokens.BORDER_CRYSTAL if is_crystal() else Tokens.BORDER_FLAT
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
