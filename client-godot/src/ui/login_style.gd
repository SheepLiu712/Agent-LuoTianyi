extends RefCounted
## 登录专用主题覆盖器：复制共享主题样式，并复用 Token 中的表面与阴影规则。

const Tokens = preload("res://src/ui/design_tokens.gd")
const AppearanceTheme = preload("res://src/ui/appearance_theme.gd")
const THEME := preload("res://theme/app_theme.tres")
const STATES: Array[String] = ["normal", "hover", "pressed", "disabled", "focus"]

const SURFACE_COLOR := Tokens.LOGIN_SURFACE_COLOR
const DIALOG_SHADOW := Tokens.LOGIN_DIALOG_SHADOW
const ACTION_SHADOW := Tokens.LOGIN_ACTION_SHADOW
const POPUP_BORDER_FLAT := Tokens.LOGIN_POPUP_BORDER_FLAT
const POPUP_BORDER_CRYSTAL := Tokens.LOGIN_POPUP_BORDER_CRYSTAL
const FIELD_RADIUS := 6
const FIELD_FOCUS_WIDTH := 2
const FIELD_NORMAL_WIDTH := 1
const FIELD_MARGIN_LEFT := 14.0
const FIELD_MARGIN_RIGHT := 10.0
const FIELD_PAIRS := [
	["UsernameFrame", "Username", "UsernameIcon"],
	["PasswordFrame", "Password", "PasswordIcon"],
	["ConfirmFrame", "Confirm", "ConfirmIcon"],
	["InviteFrame", "Invite", "InviteIcon"],
]


static func apply_account_view(
	page: Control, palette: Dictionary = {}, is_dark: bool = false, is_crystal: bool = false
) -> void:
	_apply_page(page, palette, is_dark)
	_apply_texts(page, palette, is_dark)
	_apply_fields(page, palette, is_dark)
	_apply_primary(page, palette, is_dark)
	_apply_links(page, palette, is_dark)
	_apply_checks(page, palette, is_dark)
	_apply_icons(page, palette, is_dark)
	_apply_popup(page.get_node_or_null("%MenuPopup") as PopupPanel, is_crystal, is_dark, palette)
	_apply_popup(page.get_node_or_null("%HistoryPopup") as PopupPanel, is_crystal, is_dark, palette)
	_apply_dialog_window(
		page.get_node_or_null("%ServerDialog") as Window,
		["ServerProbe", "ServerDefault", "ServerCancel", "ServerSave"],
		is_crystal,
		is_dark,
		palette
	)
	_apply_dialog_window(
		page.get_node_or_null("%RemoveAccountDialog") as Window, ["Confirm", "Cancel", "SaveAndClose"], is_crystal, is_dark, palette
	)


static func apply_dialog(
	panel: PanelContainer, buttons: Array[Button], is_crystal: bool = false, is_dark: bool = false, palette: Dictionary = {}
) -> void:
	if panel != null:
		var box := _copy("panel", "SettingsDialogSurface")
		if box != null:
			var dark_surface := is_dark
			if dark_surface:
				box.bg_color = Tokens.NIGHT_SURFACE
				box.border_color = Color(0, 0, 0, 0)
				box.set_border_width_all(0)
				Tokens.apply_popup_shadow(box, is_crystal, DIALOG_SHADOW)
			else:
				Tokens.apply_modal_surface(box, Tokens.get_login_radius(is_crystal), DIALOG_SHADOW)
				if AppearanceTheme.needs_outline(_accent(palette), box.bg_color, 3.0):
					box.border_color = AppearanceTheme.ensure_contrast(_accent_deep(palette), box.bg_color, 3.0)
					box.set_border_width_all(1)
			box.set_corner_radius_all(Tokens.get_login_radius(is_crystal))
			panel.add_theme_stylebox_override("panel", box)
	for button in buttons:
		if button is Button:
			apply_button(button as Button, is_crystal)


static func clear_dialog(panel: PanelContainer, buttons: Array[Button]) -> void:
	if panel != null:
		panel.remove_theme_stylebox_override("panel")
	for button in buttons:
		if button is Button:
			for state in STATES:
				(button as Button).remove_theme_stylebox_override(state)


static func apply_button(button: Button, is_crystal: bool = false) -> void:
	var variation := String(button.theme_type_variation)
	if variation.is_empty():
		variation = button.get_class()
	for state in STATES:
		var box := _copy(state, variation)
		if box == null:
			continue
		box.set_corner_radius_all(Tokens.get_login_radius(is_crystal))
		if is_crystal and state in ["normal", "hover", "pressed"]:
			Tokens.apply_action_shadow(box, ACTION_SHADOW)
		button.add_theme_stylebox_override(state, box)


static func _apply_page(page: Control, palette: Dictionary, is_dark: bool) -> void:
	var surface := _copy("panel", "LoginSurface")
	if surface != null:
		surface.bg_color = Tokens.NIGHT_CHAT if is_dark else SURFACE_COLOR
		page.add_theme_stylebox_override("panel", surface)
	var avatar_ring := page.find_child("AvatarRing", true, false) as Control
	if avatar_ring != null:
		var ring := StyleBoxFlat.new()
		var accent := _accent(palette)
		ring.bg_color = Color(accent.r, accent.g, accent.b, 0.16) if is_dark else _soft(palette)
		ring.set_corner_radius_all(Tokens.LOGIN_AVATAR_RING_RADIUS)
		ring.content_margin_left = Tokens.LOGIN_AVATAR_RING_PADDING
		ring.content_margin_top = Tokens.LOGIN_AVATAR_RING_PADDING
		ring.content_margin_right = Tokens.LOGIN_AVATAR_RING_PADDING
		ring.content_margin_bottom = Tokens.LOGIN_AVATAR_RING_PADDING
		avatar_ring.add_theme_stylebox_override("panel", ring)
	var avatar_frame := page.find_child("AvatarFrame", true, false) as Control
	if avatar_frame == null:
		return
	var avatar := _copy("panel", "LoginAvatar")
	if avatar == null:
		return
	avatar.set_border_width_all(Tokens.LOGIN_AVATAR_BORDER_WIDTH)
	avatar.border_color = _accent(palette)
	avatar.set_corner_radius_all(Tokens.LOGIN_AVATAR_RADIUS)
	avatar.shadow_size = 0
	avatar_frame.add_theme_stylebox_override("panel", avatar)


static func _accent(palette: Dictionary) -> Color:
	return palette.get("accent", Tokens.ACCENT)


static func _accent_hover(palette: Dictionary) -> Color:
	return palette.get("hover", Tokens.ACCENT_HOVER)


static func _accent_deep(palette: Dictionary) -> Color:
	return palette.get("deep", Tokens.ACCENT_DEEP)


static func _soft(palette: Dictionary) -> Color:
	return palette.get("soft", Tokens.ACCENT_SOFT)


static func _ink(is_dark: bool) -> Color:
	return Tokens.SETTINGS_INK_DARK if is_dark else Tokens.SETTINGS_INK


static func _muted(is_dark: bool) -> Color:
	return Tokens.SETTINGS_MUTED_DARK if is_dark else Tokens.SETTINGS_MUTED


static func _field_surface(is_dark: bool) -> Color:
	return Tokens.NIGHT_RAISED if is_dark else Tokens.SURFACE_WHITE


static func _field_border(palette: Dictionary, is_dark: bool, focused: bool) -> Color:
	if focused:
		return AppearanceTheme.ensure_contrast(_accent(palette), _field_surface(is_dark), 3.0)
	if is_dark:
		return Color(0, 0, 0, 0)
	return Color(_accent(palette).r, _accent(palette).g, _accent(palette).b, 0.35)


static func _contrast_ink(color: Color) -> Color:
	return AppearanceTheme.contrast_ink(color, Color("0b1a24"), Color.WHITE)


static func _apply_texts(page: Control, palette: Dictionary, is_dark: bool) -> void:
	var ink := _ink(is_dark)
	var muted := _muted(is_dark)
	for name: String in ["BrandTitle", "Status"]:
		var label := page.find_child(name, true, false) as Label
		if label != null:
			label.add_theme_color_override("font_color", ink)
	for name: String in ["ModeHelp", "SavedState", "RegisterHint", "HistoryEmpty"]:
		var label := page.find_child(name, true, false) as Label
		if label != null:
			label.add_theme_color_override("font_color", muted)
	var menu := page.find_child("MenuButton", true, false) as Button
	if menu != null:
		menu.add_theme_color_override("font_color", ink)
		menu.add_theme_color_override("font_hover_color", _accent(palette))
		menu.add_theme_color_override("font_pressed_color", _accent(palette))
		menu.add_theme_color_override("icon_normal_color", ink)
		menu.add_theme_color_override("icon_hover_color", _accent(palette))
		menu.add_theme_color_override("icon_pressed_color", _accent(palette))


static func _apply_fields(page: Control, palette: Dictionary, is_dark: bool) -> void:
	for pair: Array in FIELD_PAIRS:
		var frame := page.find_child(str(pair[0]), true, false) as PanelContainer
		var field := page.find_child(str(pair[1]), true, false) as LineEdit
		var icon := page.find_child(str(pair[2]), true, false) as TextureRect
		if field != null:
			_apply_field_colors(field, palette, is_dark)
		if frame != null and field != null and icon != null:
			style_field_frame(frame, icon, field.has_focus(), palette, is_dark)
	for name: String in ["Server", "FeedbackAddress"]:
		var field := page.find_child(name, true, false) as LineEdit
		if field != null:
			_apply_server_field(field, palette, is_dark)


static func style_field_frame(
	frame: PanelContainer, icon: TextureRect, is_focused: bool, palette: Dictionary, is_dark: bool
) -> void:
	var box := StyleBoxFlat.new()
	box.bg_color = _field_surface(is_dark)
	box.set_corner_radius_all(FIELD_RADIUS)
	box.set_border_width_all(FIELD_FOCUS_WIDTH if is_focused else (0 if is_dark else FIELD_NORMAL_WIDTH))
	box.border_color = _field_border(palette, is_dark, is_focused)
	box.content_margin_left = FIELD_MARGIN_LEFT
	box.content_margin_right = FIELD_MARGIN_RIGHT
	frame.add_theme_stylebox_override("panel", box)
	icon.modulate = _accent(palette) if is_focused else _muted(is_dark)


static func _apply_field_colors(field: LineEdit, palette: Dictionary, is_dark: bool) -> void:
	var accent := _accent(palette)
	var selection := Color(accent.r, accent.g, accent.b, 0.30)
	var selected_surface := _field_surface(is_dark).blend(selection)
	field.add_theme_color_override("caret_color", _accent(palette))
	field.add_theme_color_override("font_color", _ink(is_dark))
	field.add_theme_color_override("font_placeholder_color", _muted(is_dark))
	field.add_theme_color_override("font_uneditable_color", _muted(is_dark))
	field.add_theme_color_override("selection_color", selection)
	field.add_theme_color_override("font_selected_color", _contrast_ink(selected_surface))


static func _apply_server_field(field: LineEdit, palette: Dictionary, is_dark: bool) -> void:
	_apply_field_colors(field, palette, is_dark)
	var normal := _copy("normal", "LoginServerField")
	if normal != null:
		normal.bg_color = _field_surface(is_dark)
		normal.border_color = _field_border(palette, is_dark, false)
		normal.set_border_width_all(0 if is_dark else 1)
		field.add_theme_stylebox_override("normal", normal)
		field.add_theme_stylebox_override("read_only", normal)
	var focus := _copy("focus", "LoginServerField")
	if focus != null:
		focus.bg_color = _field_surface(is_dark)
		focus.border_color = _field_border(palette, is_dark, true)
		focus.set_border_width_all(2)
		field.add_theme_stylebox_override("focus", focus)


static func _apply_primary(page: Control, palette: Dictionary, is_dark: bool) -> void:
	var button := page.find_child("Submit", true, false) as Button
	if button == null:
		return
	var accent := _accent(palette)
	var fills := {
		"normal": accent,
		"hover": _accent_hover(palette),
		"pressed": _accent_deep(palette),
		"disabled": Tokens.SWITCH_TRACK_DISABLED if not is_dark else Tokens.CONTROL_TRACK_DARK,
	}
	for state: String in fills:
		var box := _copy(state, "LoginPrimary")
		if box == null:
			continue
		box.bg_color = fills[state]
		button.add_theme_stylebox_override(state, box)
	var focus := _copy("focus", "LoginPrimary")
	if focus != null:
		var surface := Tokens.NIGHT_CHAT if is_dark else SURFACE_COLOR
		focus.border_color = AppearanceTheme.ensure_contrast(accent, surface, 3.0)
		button.add_theme_stylebox_override("focus", focus)
	button.add_theme_color_override("font_color", AppearanceTheme.palette_ink(accent))
	button.add_theme_color_override("font_focus_color", AppearanceTheme.palette_ink(accent))
	button.add_theme_color_override("font_hover_color", AppearanceTheme.palette_ink(fills["hover"]))
	button.add_theme_color_override("font_pressed_color", AppearanceTheme.palette_ink(fills["pressed"]))
	button.add_theme_color_override("font_hover_pressed_color", AppearanceTheme.palette_ink(fills["pressed"]))
	button.add_theme_color_override("font_disabled_color", _muted(is_dark))


static func _apply_links(page: Control, palette: Dictionary, is_dark: bool) -> void:
	for button: Button in page.find_children("*", "Button", true, false):
		var variation := String(button.theme_type_variation)
		if variation in ["LoginLink", "LoginMenuItem"]:
			_apply_link(button, palette, is_dark)


static func _apply_link(button: Button, palette: Dictionary, is_dark: bool) -> void:
	var surface := Tokens.NIGHT_CHAT if is_dark else SURFACE_COLOR
	var link := _accent(palette) if is_dark else _accent_deep(palette)
	var variation := String(button.theme_type_variation)
	var normal_ink := _ink(is_dark) if variation == "LoginMenuItem" else link
	button.add_theme_color_override("font_color", AppearanceTheme.ensure_contrast(normal_ink, surface))
	button.add_theme_color_override("font_focus_color", AppearanceTheme.ensure_contrast(normal_ink, surface))
	button.add_theme_color_override("font_disabled_color", _muted(is_dark))
	_apply_control_focus(button, variation, palette, is_dark)
	for state: String in ["hover", "pressed"]:
		var box := _copy(state, "LoginLink")
		if box == null:
			continue
		if is_dark:
			box.bg_color = Tokens.NIGHT_RAISED
		button.add_theme_stylebox_override(state, box)
		var ink := AppearanceTheme.ensure_contrast(link, surface.blend(box.bg_color))
		button.add_theme_color_override("font_" + state + "_color", ink)
		if state == "pressed":
			button.add_theme_color_override("font_hover_pressed_color", ink)


static func _apply_control_focus(control: Control, variation: String, palette: Dictionary, is_dark: bool) -> void:
	var focus := _copy("focus", variation)
	if focus == null:
		return
	var surface := Tokens.NIGHT_CHAT if is_dark else SURFACE_COLOR
	focus.border_color = AppearanceTheme.ensure_contrast(_accent(palette), surface, 3.0)
	control.add_theme_stylebox_override("focus", focus)


static func _apply_checks(page: Control, palette: Dictionary, is_dark: bool) -> void:
	var checked_icon := _make_check_icon(true, palette, is_dark)
	var unchecked_icon := _make_check_icon(false, palette, is_dark)
	for check: CheckBox in page.find_children("*", "CheckBox", true, false):
		if String(check.theme_type_variation) != "LoginCheck":
			continue
		if checked_icon != null:
			check.add_theme_icon_override("checked", checked_icon)
			check.add_theme_icon_override("checked_disabled", checked_icon)
		if unchecked_icon != null:
			check.add_theme_icon_override("unchecked", unchecked_icon)
			check.add_theme_icon_override("unchecked_disabled", unchecked_icon)
		check.add_theme_color_override("checkbox_checked_color", Color.WHITE)
		check.add_theme_color_override("checkbox_unchecked_color", Color.WHITE)
		var surface := Tokens.NIGHT_CHAT if is_dark else SURFACE_COLOR
		var hover_ink := AppearanceTheme.ensure_contrast(_accent(palette), surface)
		_apply_control_focus(check, "LoginCheck", palette, is_dark)
		check.add_theme_color_override("font_color", _ink(is_dark))
		check.add_theme_color_override("font_focus_color", _ink(is_dark))
		check.add_theme_color_override("font_hover_color", hover_ink)
		check.add_theme_color_override("font_hover_pressed_color", hover_ink)
		check.add_theme_color_override("font_pressed_color", _ink(is_dark))
		check.add_theme_color_override("font_disabled_color", _muted(is_dark))


static func _make_check_icon(checked: bool, palette: Dictionary, is_dark: bool) -> Texture2D:
	var fill: Color = _accent(palette) if checked else _field_surface(is_dark)
	var border: Color = _accent(palette) if checked else _muted(is_dark)
	var mark := (
		('<path d="m4.8 9.2 2.8 2.8 5.6-6.2" fill="none" stroke="#%s" stroke-width="2.1" '
		+ 'stroke-linecap="round" stroke-linejoin="round"/>') % _contrast_ink(fill).to_html(false)
		if checked else ""
	)
	var rect := (
		'<rect x="1.75" y="1.75" width="14.5" height="14.5" rx="3.5" fill="#%s" stroke="#%s" stroke-width="1.5"/>'
		% [fill.to_html(false), border.to_html(false)]
	)
	var svg := '<svg xmlns="http://www.w3.org/2000/svg" width="18" height="18" viewBox="0 0 18 18">' + rect + mark + "</svg>"
	var image := Image.new()
	if image.load_svg_from_string(svg) != OK:
		return null
	return ImageTexture.create_from_image(image)


static func _apply_icons(page: Control, palette: Dictionary, is_dark: bool) -> void:
	var link := _accent(palette) if is_dark else _accent_deep(palette)
	for button: Button in page.find_children("*", "Button", true, false):
		if String(button.theme_type_variation) != "LoginIcon":
			continue
		button.add_theme_color_override("icon_normal_color", _muted(is_dark))
		button.add_theme_color_override("icon_hover_color", link)
		button.add_theme_color_override("icon_pressed_color", link)
		button.add_theme_color_override("icon_hover_pressed_color", link)
		button.add_theme_color_override("icon_focus_color", link)


static func _apply_popup(popup: PopupPanel, is_crystal: bool, is_dark: bool, palette: Dictionary) -> void:
	if popup == null:
		return
	var box := _copy("panel", "DropdownPopup")
	if box == null:
		return
	box.set_corner_radius_all(Tokens.get_login_radius(is_crystal))
	if is_dark:
		box.bg_color = Tokens.NIGHT_RAISED
		box.border_color = Color(0, 0, 0, 0)
		box.set_border_width_all(0)
	else:
		box.border_color = (
			AppearanceTheme.ensure_contrast(_accent_deep(palette), box.bg_color, 3.0)
			if AppearanceTheme.needs_outline(_accent(palette), box.bg_color, 3.0)
			else (POPUP_BORDER_CRYSTAL if is_crystal else POPUP_BORDER_FLAT)
		)
		box.set_border_width_all(1)
	Tokens.apply_popup_shadow(box, is_crystal, DIALOG_SHADOW)
	popup.add_theme_stylebox_override("panel", box)


static func _apply_dialog_window(
	dialog: Window, button_names: Array[String], is_crystal: bool, is_dark: bool, palette: Dictionary
) -> void:
	if dialog == null:
		return
	var panel := dialog.find_child("Panel", true, false) as PanelContainer
	var buttons: Array[Button] = []
	for name in button_names:
		var button := dialog.find_child(str(name), true, false) as Button
		if button != null:
			buttons.append(button)
	if panel != null:
		apply_dialog(panel, buttons, is_crystal, is_dark, palette)


static func _copy(property: String, type: String) -> StyleBoxFlat:
	var source := THEME.get_stylebox(property, type)
	if source is StyleBoxFlat:
		return (source as StyleBoxFlat).duplicate() as StyleBoxFlat
	return null
