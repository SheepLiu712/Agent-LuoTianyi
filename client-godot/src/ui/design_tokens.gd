extends RefCounted
## 统一 UI Token、语义色访问器与共用 StyleBox 规则；登录与常规表面的颜色/圆角差异显式传入。

const SPACE_XS := 4.0
const SPACE_SM := 8.0
const SPACE_MD := 12.0
const SPACE_LG := 16.0
const SPACE_XL := 24.0
const SPACE_XXL := 40.0

const RADIUS_FLAT := 8
const RADIUS_CRYSTAL := 12
const RADIUS_DROPDOWN_FLAT := 6
const RADIUS_DROPDOWN_CRYSTAL := 8
const RADIUS_NESTED_FLAT := 6
const RADIUS_NESTED_CRYSTAL := 8
const RADIUS_LOGIN_FLAT := 16
const RADIUS_LOGIN_CRYSTAL := 20

const ICON_SIZE := 20

# Brand & Ink
const ACCENT := Color("66ccff")
const ACCENT_HOVER := Color("52beff")
const ACCENT_DEEP := Color(0.07058824, 0.47058824, 0.67843137, 1.0)
const ACCENT_SOFT := Color("e6f6ff")

const INK_DISABLED := Color("6d7f8a")

# Surfaces & Borders
const WINDOW_BG_FLAT := Color("f2f8fc")
const WINDOW_BG_CRYSTAL := Color(0.922, 0.961, 0.992, 1.0)
const SURFACE_WHITE := Color(1.0, 1.0, 1.0, 1.0)

# Night surfaces follow a neutral QQ-like elevation ramp instead of tinting
# every light surface into the same blue-gray.
const NIGHT_CANVAS := Color("101214")
const NIGHT_CHAT := Color("17191B")
const NIGHT_SURFACE := Color("1E2124")
const NIGHT_RAISED := Color("2A2D30")
const NIGHT_BUBBLE_OTHER := Color("2B2B2B")
const NIGHT_BUBBLE_OWN := Color("363636")
const NIGHT_TIME_CHIP := Color("232323")
const NIGHT_DIVIDER := Color("2E3134")
const NIGHT_BORDER := Color("34373A")
const NIGHT_TOGGLE_TRACK := Color("3A3D40")

const BORDER_FLAT := Color("dbe7f0")
const BORDER_DROPDOWN_FLAT := Color(0.776, 0.827, 0.867, 1.0)
const BORDER_CRYSTAL := Color(0.72, 0.88, 1.0, 0.58)
const BORDER_CRYSTAL_SOFT := Color(0.72, 0.88, 1.0, 0.45)
const BORDER_CRYSTAL_POST := Color(0.72, 0.88, 1.0, 0.50)
const BORDER_CRYSTAL_INPUT := Color(0.72, 0.88, 1.0, 0.62)
const BORDER_CRYSTAL_SELECTED := Color(0.4, 0.8, 1.0, 0.9)

# Chat Surfaces & Workspace Chrome
const NAV_RAIL_BG_FLAT := Color("e8f2f8")
const NAV_RAIL_BG_CRYSTAL := Color(0.940, 0.975, 1.0, 0.65)
const NAV_RAIL_BORDER_FLAT := Color("dbe7f0")
const NAV_RAIL_BORDER_CRYSTAL := Color(1.0, 1.0, 1.0, 0.70)
const NAV_HOVER_RGB := Color("dfecf5")
const NAV_PRESSED_RGB := Color("d9f1ff")
const BACKDROP_START_FLAT := Color("f2f8fc")
const BACKDROP_END_FLAT := Color("f2f8fc")
const BACKDROP_START_CRYSTAL := Color(0.84, 0.94, 1.0, 1.0)
const BACKDROP_END_CRYSTAL := Color(0.93, 0.975, 1.0, 1.0)
const CHAT_SURFACE_CRYSTAL := Color(1.0, 1.0, 1.0, 0.84)
const CHAT_COMPOSER_CRYSTAL := Color(1.0, 1.0, 1.0, 0.82)
const AVATAR_HEADING_FLAT := Color(1.0, 1.0, 1.0, 0.94)
const AVATAR_HEADING_CRYSTAL := Color(1.0, 1.0, 1.0, 0.82)
const _AVATAR_RESET_COLORS: Dictionary[String, Color] = {
	"normal": Color(1.0, 1.0, 1.0, 1.0),
	"hover": Color(0.94, 0.98, 1.0, 1.0),
	"pressed": Color(0.86, 0.95, 1.0, 1.0),
}

# Settings & Input Controls
const FONT_SETTINGS_TITLE := 21
const FONT_SETTINGS_FIELD := 14
const FONT_SETTINGS_HELP := 12
const FONT_SETTINGS_BADGE := 11
const SETTINGS_CARD_BG := SURFACE_WHITE
const SETTINGS_CARD_BG_DARK := NIGHT_SURFACE
const SETTINGS_DANGER_BORDER := Color("f1d2d2")
const SETTINGS_DANGER_BORDER_DARK := Color("6e3535")
const SETTINGS_DIVIDER := Color("eef3f7")
const SETTINGS_DIVIDER_DARK := NIGHT_DIVIDER
const SETTINGS_INK := Color("1f3340")
const SETTINGS_INK_DARK := Color("f2f3f4")
const SETTINGS_MUTED := Color("526470")
const SETTINGS_MUTED_DARK := Color("a4a8ac")
const SETTINGS_BADGE_LOCAL_BG := Color("e6f5ec")
const SETTINGS_BADGE_LOCAL_BG_DARK := Color("233e31")
const SETTINGS_BADGE_LOCAL_INK := Color("1d7a47")
const SETTINGS_BADGE_LOCAL_INK_DARK := Color("91dbac")
const SETTINGS_BADGE_CLOUD_BG := Color("e6f1fb")
const SETTINGS_BADGE_CLOUD_BG_DARK := Color("243d50")
const SETTINGS_BADGE_CLOUD_INK := Color("1e6899")
const SETTINGS_BADGE_CLOUD_INK_DARK := Color("99d5ff")
const SETTINGS_NOTE_BG := Color("f6fbf8")
const SETTINGS_NOTE_BG_DARK := Color("21362d")
const SETTINGS_NOTE_INK := Color("2d5240")
const SETTINGS_NOTE_INK_DARK := Color("a9d2b9")
const SETTINGS_NOTE_ICON := Color("228b54")
const SETTINGS_NOTE_ICON_DARK := Color("7acb98")
const SETTINGS_WARNING_BG := Color("fff6e2")
const SETTINGS_WARNING_BG_DARK := Color("443723")
const SETTINGS_WARNING_BORDER := Color("eec97c")
const SETTINGS_WARNING_BORDER_DARK := Color("876b34")
const SETTINGS_WARNING_INK := Color("7a4b00")
const SETTINGS_WARNING_INK_DARK := Color("f5d494")
const CONTROL_TRACK := Color("eef4f8")
const CONTROL_TRACK_DARK := Color("23262a")
const CONTROL_ACTIVE_BG_DARK := Color("36393d")
const CONTROL_BORDER := Color("d4e3ee")
const CONTROL_BORDER_DARK := NIGHT_BORDER
const CONTROL_INK := Color("3f5563")
const CONTROL_INK_DARK := Color("c9cccf")
const CONTROL_ACTIVE_INK_DARK := Color("ffffff")
const CONTROL_HOVER := Color(1, 1, 1, 0.45)
const CONTROL_HOVER_DARK := Color(1, 1, 1, 0.08)
const CONTROL_FOCUS_RING := Color("1278ad")
const SWITCH_TRACK_OFF := Color("cbd8e2")
const SWITCH_TRACK_OFF_HOVER := Color("b8c8d4")
const SWITCH_TRACK_DISABLED := Color("dde6ed")

# Agreement Dialog
const AGREEMENT_SURFACE_DARK := NIGHT_CHAT
const AGREEMENT_TITLE_DARK := Color("e6eef5")
const AGREEMENT_MUTED_DARK := Color("9fb2bf")
const AGREEMENT_BODY_DARK := Color("dde8f0")
const AGREEMENT_ERROR_DARK := Color("ff8f85")
const AGREEMENT_ERROR := Color(0.65, 0.16, 0.12, 1)

# Login Tokens
const LOGIN_SURFACE_COLOR := Color("f2f8fc")
const LOGIN_DIALOG_SHADOW := Color(0.063, 0.157, 0.227, 0.20)
const LOGIN_ACTION_SHADOW := Color(0.20, 0.65, 0.95, 0.28)
const LOGIN_POPUP_BORDER_FLAT := Color(0.776, 0.827, 0.867, 1.0)
const LOGIN_POPUP_BORDER_CRYSTAL := Color(0.4, 0.8, 1.0, 0.5)

# Chat Bubbles
const TIME_CHIP_CRYSTAL := Color(0.91, 0.95, 0.98, 0.82)

# Shadows
const SHADOW_CARD := Color(0.10, 0.25, 0.40, 0.08)
const SHADOW_BUBBLE := Color(0.12, 0.28, 0.42, 0.08)
const SHADOW_DIALOG := Color(0.063, 0.157, 0.227, 0.16)
const SHADOW_ACTION := Color(0.063, 0.157, 0.227, 0.10)
const SHADOW_ICON := Color(0.063, 0.157, 0.227, 0.06)
const SHADOW_CLEAR := Color(0.0, 0.0, 0.0, 0.0)

# Semantic Status & Toasts
const _TOAST_PALETTES: Dictionary[String, Dictionary] = {
	"success": {"bg": Color(0.94, 1.0, 0.96, 1), "border": Color(0.12, 0.52, 0.30, 0.9)},
	"error": {"bg": Color(1.0, 0.95, 0.95, 1), "border": Color(0.78, 0.24, 0.24, 0.9)},
	"progress": {"bg": Color(0.94, 0.985, 1.0, 1), "border": Color(0.15, 0.50, 0.72, 0.95)},
	"warning": {"bg": Color(1.0, 0.972, 0.92, 1), "border": Color(0.72, 0.48, 0.10, 0.9)},
	"info": {"bg": Color(1, 1, 1, 1), "border": Color(0.12, 0.48, 0.70, 0.9)},
}

const _STATUS_PALETTES: Dictionary[String, Dictionary] = {
	"muted": {"text": Color("526775"), "bg": Color(0.968, 0.98, 0.988, 1), "border": Color(0.86, 0.905, 0.94, 1)},
	"info":
	{
		"text": Color(0.117647, 0.407843, 0.6, 1),
		"bg": Color(0.945, 0.982, 1.0, 1),
		"border": Color(0.62, 0.86, 0.98, 0.95)
	},
	"progress":
	{
		"text": Color(0.117647, 0.407843, 0.6, 1),
		"bg": Color(0.945, 0.982, 1.0, 1),
		"border": Color(0.4, 0.8, 1.0, 0.95)
	},
	"success":
	{
		"text": Color(0.117647, 0.431373, 0.286275, 1),
		"bg": Color(0.94, 0.992, 0.96, 1),
		"border": Color(0.46, 0.79, 0.6, 0.9)
	},
	"warning":
	{"text": Color(0.611765, 0.341176, 0, 1), "bg": Color(1.0, 0.972, 0.92, 1), "border": Color(0.88, 0.66, 0.32, 0.9)},
	"error":
	{
		"text": Color(0.717647, 0.164706, 0.164706, 1),
		"bg": Color(1.0, 0.952, 0.952, 1),
		"border": Color(0.88, 0.48, 0.48, 0.9)
	},
}

# Data Visualization (Storage Ring & Waveform)
const RING_BACKDROP := Color(0.921569, 0.956863, 0.984314, 1.0)
const RING_CLIENT := Color(0.4, 0.8, 1.0, 1.0)
const RING_OTHER := Color(0.784314, 0.823529, 0.862745, 1.0)
const RING_FREE := Color(1.0, 1.0, 1.0, 1.0)
const RING_IMAGE := Color("f2a96b")

const WAVE_BAR_ACTIVE := ACCENT
const WAVE_BAR_INACTIVE := Color("6f8999")

const LOGIN_AVATAR_RING := Color("e1f3fe")
const LOGIN_AVATAR_RING_RADIUS := 64
const LOGIN_AVATAR_RING_PADDING := 6
const LOGIN_AVATAR_RADIUS := 56
const LOGIN_AVATAR_BORDER_WIDTH := 3
const MODAL_SHADOW_SIZE := 14
const MODAL_SHADOW_OFFSET := Vector2(0, 6)
const POPUP_SHADOW_CRYSTAL := 12
const POPUP_SHADOW_FLAT := 8
const POPUP_OFFSET_CRYSTAL := Vector2(0, 4)
const POPUP_OFFSET_FLAT := Vector2(0, 3)
const ACTION_SHADOW_SIZE := 6
const ACTION_SHADOW_OFFSET := Vector2(0, 2)


static func get_surface_radius(is_crystal: bool) -> int:
	return RADIUS_CRYSTAL if is_crystal else RADIUS_FLAT


static func get_dropdown_item_radius(is_crystal: bool) -> int:
	return RADIUS_DROPDOWN_CRYSTAL if is_crystal else RADIUS_DROPDOWN_FLAT


static func get_nested_radius(is_crystal: bool) -> int:
	return RADIUS_NESTED_CRYSTAL if is_crystal else RADIUS_NESTED_FLAT


static func get_login_radius(is_crystal: bool) -> int:
	return RADIUS_LOGIN_CRYSTAL if is_crystal else RADIUS_LOGIN_FLAT


static func build_icon_path(icon_name: String, use_night: bool = false) -> String:
	return ("res://assets/ui/icons/night/" if use_night else "res://assets/ui/icons/") + icon_name + ".svg"


static func get_avatar_reset_color(state: String) -> Color:
	return _AVATAR_RESET_COLORS.get(state, SURFACE_WHITE)


static func get_status_palette(kind: String) -> Dictionary[String, Color]:
	var source: Dictionary = _STATUS_PALETTES.get(kind, _STATUS_PALETTES.get("muted", {}))
	var palette: Dictionary[String, Color] = {
		"text": source.get("text", Color("526775")),
		"bg": source.get("bg", SURFACE_WHITE),
		"border": source.get("border", BORDER_FLAT),
	}
	return palette


static func get_toast_palette(kind: String) -> Dictionary[String, Color]:
	var source: Dictionary = _TOAST_PALETTES.get(kind, _TOAST_PALETTES.get("info", {}))
	var palette: Dictionary[String, Color] = {
		"bg": source.get("bg", SURFACE_WHITE),
		"border": source.get("border", ACCENT_DEEP),
	}
	return palette


static func apply_modal_surface(box: StyleBoxFlat, radius: int, shadow_color: Color = SHADOW_DIALOG) -> void:
	box.bg_color = SURFACE_WHITE
	box.set_border_width_all(0)
	box.set_corner_radius_all(radius)
	box.content_margin_left = SPACE_XL
	box.content_margin_right = SPACE_XL
	box.content_margin_top = SPACE_XL
	box.content_margin_bottom = SPACE_XL
	box.shadow_color = shadow_color
	box.shadow_size = MODAL_SHADOW_SIZE
	box.shadow_offset = MODAL_SHADOW_OFFSET


static func apply_popup_shadow(box: StyleBoxFlat, is_crystal: bool, shadow_color: Color = SHADOW_DIALOG) -> void:
	box.shadow_color = shadow_color
	box.shadow_size = POPUP_SHADOW_CRYSTAL if is_crystal else POPUP_SHADOW_FLAT
	box.shadow_offset = POPUP_OFFSET_CRYSTAL if is_crystal else POPUP_OFFSET_FLAT


static func apply_action_shadow(box: StyleBoxFlat, shadow_color: Color = SHADOW_ACTION) -> void:
	box.shadow_color = shadow_color
	box.shadow_size = ACTION_SHADOW_SIZE
	box.shadow_offset = ACTION_SHADOW_OFFSET
