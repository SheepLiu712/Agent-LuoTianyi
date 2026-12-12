extends HBoxContainer
## Visual workspace layout selector cards matching mockup (.lays): avatar left / avatar right / focus chat.

const ClientPreferences = preload("res://src/application/client_preferences.gd")
const Tokens = preload("res://src/ui/design_tokens.gd")
const AppearanceTheme = preload("res://src/ui/appearance_theme.gd")
const DEFAULT_LAYOUT_ID := ClientPreferences.WORKSPACE_AVATAR_LEFT
const LAYOUT_IDS: PackedStringArray = [
	ClientPreferences.WORKSPACE_AVATAR_LEFT,
	ClientPreferences.WORKSPACE_AVATAR_RIGHT,
	ClientPreferences.WORKSPACE_FOCUS_CHAT,
]
const LAYOUT_DEFS: Array[Dictionary] = [
	{
		"id": ClientPreferences.WORKSPACE_AVATAR_LEFT,
		"label": "角色在左（默认）",
		"order": ["nav", "avatar", "chat"],
	},
	{
		"id": ClientPreferences.WORKSPACE_AVATAR_RIGHT,
		"label": "角色在右",
		"order": ["nav", "chat", "avatar"],
	},
	{
		"id": ClientPreferences.WORKSPACE_FOCUS_CHAT,
		"label": "专注聊天",
		"order": ["nav", "chat"],
	},
]
const CARD_HEIGHT := 102.0
const CARD_PADDING := 8
const CARD_GAP := 6
const WIREFRAME_HEIGHT := 62.0
const WIREFRAME_PADDING := 5
const WIREFRAME_GAP := 4
const WIREFRAME_RADIUS := 6
const BLOCK_RADIUS := 3
const AVATAR_STRETCH_RATIO := 0.52
const CARD_RADIUS := 8
const HOVER_ALPHA := 0.0

signal layout_selected(layout_id: String)

class LayoutCardEntry:
	var id: String
	var button: Button
	var label: Label
	var wireframe: PanelContainer
	var nav_panel: Panel
	var avatar_panel: Panel
	var chat_panel: Panel

	func _init(
		entry_id: String,
		entry_button: Button,
		entry_label: Label,
		entry_wireframe: PanelContainer,
		entry_nav: Panel,
		entry_avatar: Panel,
		entry_chat: Panel
	) -> void:
		id = entry_id
		button = entry_button
		label = entry_label
		wireframe = entry_wireframe
		nav_panel = entry_nav
		avatar_panel = entry_avatar
		chat_panel = entry_chat

var _cards: Array[LayoutCardEntry] = []
var _selected_id := DEFAULT_LAYOUT_ID
var _accent := Tokens.ACCENT
var _accent_deep := Tokens.ACCENT_DEEP
var _accent_soft := Tokens.ACCENT_SOFT
var _is_dark := false
var _is_disabled := false
var _has_explicit_disabled := false


func _ready() -> void:
	_bind_cards()
	if _has_explicit_disabled:
		_apply_disabled()
	_refresh()


func set_selected_id(id: String) -> void:
	_selected_id = id
	if is_node_ready():
		_refresh()


func get_selected_id() -> String:
	return _selected_id


func set_selected_layout(id: String) -> void:
	set_selected_id(id)


func get_selected_layout() -> String:
	return _selected_id


func set_disabled(is_disabled: bool) -> void:
	_is_disabled = is_disabled
	_has_explicit_disabled = true
	if is_node_ready():
		_apply_disabled()


func is_disabled() -> bool:
	return _is_disabled


func apply_palette(accent: Color, deep: Color, soft: Color, is_dark: bool) -> void:
	_accent = accent
	_accent_deep = deep
	_accent_soft = soft
	_is_dark = is_dark
	if is_node_ready():
		_refresh()


func _bind_cards() -> void:
	_cards = [
		LayoutCardEntry.new(
			ClientPreferences.WORKSPACE_AVATAR_LEFT,
			%AvatarLeftCard,
			%AvatarLeftLabel,
			%AvatarLeftWireframe,
			%AvatarLeftNav,
			%AvatarLeftAvatar,
			%AvatarLeftChat
		),
		LayoutCardEntry.new(
			ClientPreferences.WORKSPACE_AVATAR_RIGHT,
			%AvatarRightCard,
			%AvatarRightLabel,
			%AvatarRightWireframe,
			%AvatarRightNav,
			%AvatarRightAvatar,
			%AvatarRightChat
		),
		LayoutCardEntry.new(
			ClientPreferences.WORKSPACE_FOCUS_CHAT,
			%FocusChatCard,
			%FocusChatLabel,
			%FocusChatWireframe,
			%FocusChatNav,
			null,
			%FocusChatChat
		),
	]
	for entry in _cards:
		entry.button.pressed.connect(_on_card_pressed.bind(entry.id))


func _apply_disabled() -> void:
	for entry in _cards:
		entry.button.disabled = _is_disabled


func _on_card_pressed(id: String) -> void:
	if _is_disabled or _selected_id == id:
		return
	_selected_id = id
	_refresh()
	layout_selected.emit(id)


func _refresh() -> void:
	for entry in _cards:
		var is_active: bool = entry.id == _selected_id
		_refresh_card_button(entry.button, is_active)
		entry.label.add_theme_color_override("font_color", _resolve_label_ink(is_active))
		_refresh_wireframe(entry)


func _refresh_card_button(btn: Button, is_active: bool) -> void:
	var normal := btn.get_theme_stylebox("normal") as StyleBoxFlat
	var hover := btn.get_theme_stylebox("hover") as StyleBoxFlat
	if normal != null:
		_update_card_style(normal, is_active, false)
	if hover != null:
		_update_card_style(hover, is_active, true)


func _resolve_label_ink(is_active: bool) -> Color:
	if is_active:
		return _accent.lightened(0.2) if _is_dark else _accent_deep
	return Tokens.CONTROL_INK_DARK if _is_dark else Tokens.CONTROL_INK


func _needs_accent_outline(surface: Color) -> bool:
	return not _is_dark and AppearanceTheme.needs_outline(_accent, surface, 3.0)


func _update_card_style(box: StyleBoxFlat, is_active: bool, is_hovered: bool) -> void:
	box.set_corner_radius_all(CARD_RADIUS)
	box.set_border_width_all(0 if _is_dark else 1)
	if is_active:
		_apply_active_card_style(box)
	else:
		_apply_inactive_card_style(box, is_hovered)


func _apply_active_card_style(box: StyleBoxFlat) -> void:
	if _is_dark:
		box.bg_color = Color(_accent_deep.r, _accent_deep.g, _accent_deep.b, 0.22)
		box.border_color = Color(0, 0, 0, 0)
		return
	box.bg_color = _accent_soft
	box.border_color = (
		AppearanceTheme.ensure_contrast(_accent_deep, box.bg_color, 3.0)
		if _needs_accent_outline(box.bg_color) else _accent
	)


func _apply_inactive_card_style(box: StyleBoxFlat, is_hovered: bool) -> void:
	if not is_hovered:
		box.bg_color = Color(0, 0, 0, HOVER_ALPHA)
		box.border_color = Color(0, 0, 0, HOVER_ALPHA)
		return
	box.bg_color = Tokens.CONTROL_ACTIVE_BG_DARK if _is_dark else Tokens.WINDOW_BG_FLAT
	box.border_color = Tokens.CONTROL_BORDER_DARK if _is_dark else Color(0, 0, 0, HOVER_ALPHA)


func _refresh_wireframe(entry: LayoutCardEntry) -> void:
	var border := _resolve_wireframe_border()
	var width := 0 if _is_dark else 1
	var frame_box := entry.wireframe.get_theme_stylebox("panel") as StyleBoxFlat
	if frame_box != null:
		frame_box.bg_color = Tokens.NIGHT_CHAT if _is_dark else Tokens.WINDOW_BG_FLAT
		frame_box.set_border_width_all(width)
		frame_box.border_color = border
	_refresh_wireframe_blocks(entry, border, width)


func _refresh_wireframe_blocks(entry: LayoutCardEntry, border: Color, width: int) -> void:
	var nav_box := entry.nav_panel.get_theme_stylebox("panel") as StyleBoxFlat
	if nav_box != null:
		nav_box.bg_color = Tokens.NIGHT_BORDER if _is_dark else Tokens.BORDER_FLAT
	if entry.avatar_panel != null:
		var avatar_box := entry.avatar_panel.get_theme_stylebox("panel") as StyleBoxFlat
		if avatar_box != null:
			avatar_box.bg_color = _accent
	var chat_box := entry.chat_panel.get_theme_stylebox("panel") as StyleBoxFlat
	if chat_box != null:
		chat_box.bg_color = Tokens.NIGHT_SURFACE if _is_dark else Tokens.SURFACE_WHITE
		chat_box.set_border_width_all(width)
		chat_box.border_color = border


func _resolve_wireframe_border() -> Color:
	if _is_dark:
		return Color(0, 0, 0, 0)
	if _needs_accent_outline(Tokens.WINDOW_BG_FLAT):
		return AppearanceTheme.ensure_contrast(_accent_deep, Tokens.WINDOW_BG_FLAT, 3.0)
	return Tokens.BORDER_FLAT
