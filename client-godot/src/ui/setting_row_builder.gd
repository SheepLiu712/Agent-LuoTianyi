extends RefCounted
## Pure UI factory helpers for the redesigned Settings cards, headers, badges, rows, and banners.

const LOCK_ICON := preload("res://assets/ui/icons/ui_lock.svg")
const INFO_ICON := preload("res://assets/ui/icons/ui_info_circle.svg")


static func make_header(title: String, badge_text: String, badge_kind: String, subtitle: String, right_action: Control = null) -> VBoxContainer:
	var box := VBoxContainer.new()
	box.add_theme_constant_override("separation", 4)
	var top := HBoxContainer.new()
	top.add_theme_constant_override("separation", 10)
	box.add_child(top)
	var heading := Label.new()
	heading.text = title
	heading.theme_type_variation = &"SettingsPageTitle"
	heading.add_theme_font_size_override("font_size", 21)
	top.add_child(heading)
	if not badge_text.is_empty():
		top.add_child(make_badge(badge_text, badge_kind))
	if right_action != null:
		var spacer := Control.new()
		spacer.size_flags_horizontal = Control.SIZE_EXPAND_FILL
		spacer.mouse_filter = Control.MOUSE_FILTER_IGNORE
		top.add_child(spacer)
		top.add_child(right_action)
	if not subtitle.is_empty():
		var sub := Label.new()
		sub.text = subtitle
		sub.theme_type_variation = &"SettingsHelpText"
		sub.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
		box.add_child(sub)
	return box


static func make_badge(text: String, kind: String = "local") -> PanelContainer:
	var pill := PanelContainer.new()
	pill.size_flags_vertical = Control.SIZE_SHRINK_CENTER
	var style := StyleBoxFlat.new()
	style.set_corner_radius_all(5)
	style.content_margin_left = 7.0
	style.content_margin_right = 7.0
	style.content_margin_top = 2.0
	style.content_margin_bottom = 2.0
	var is_cloud := kind == "cloud"
	style.bg_color = Color("e6f1fb") if is_cloud else Color("e6f5ec")
	pill.add_theme_stylebox_override("panel", style)
	var lbl := Label.new()
	lbl.text = text
	lbl.add_theme_font_size_override("font_size", 11)
	lbl.add_theme_color_override("font_color", Color("1e6899") if is_cloud else Color("1d7a47"))
	pill.add_child(lbl)
	return pill


static func make_card(section_title: String = "", danger: bool = false, title_note: String = "") -> Dictionary:
	var card := PanelContainer.new()
	card.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	var style := StyleBoxFlat.new()
	style.bg_color = Color.WHITE
	style.set_border_width_all(1)
	style.border_color = Color("f1d2d2") if danger else Color("dbe7f0")
	style.set_corner_radius_all(10)
	style.set_content_margin_all(0)
	card.add_theme_stylebox_override("panel", style)
	card.set_meta("ps_card", true)
	card.set_meta("ps_danger", danger)
	var body := VBoxContainer.new()
	body.add_theme_constant_override("separation", 0)
	card.add_child(body)
	if not section_title.is_empty():
		body.add_child(_make_card_heading(section_title, title_note))
	return {"card": card, "body": body, "style": style}


static func _make_card_heading(text: String, note: String) -> MarginContainer:
	var pad := MarginContainer.new()
	pad.add_theme_constant_override("margin_left", 18)
	pad.add_theme_constant_override("margin_right", 18)
	pad.add_theme_constant_override("margin_top", 12)
	pad.add_theme_constant_override("margin_bottom", 4)
	var row := HBoxContainer.new()
	row.add_theme_constant_override("separation", 8)
	pad.add_child(row)
	var lbl := Label.new()
	lbl.text = text
	lbl.add_theme_font_size_override("font_size", 12)
	lbl.add_theme_color_override("font_color", Color("3f5563"))
	lbl.set_meta("ps_muted_label", true)
	row.add_child(lbl)
	if not note.is_empty():
		var extra := Label.new()
		extra.text = note
		extra.add_theme_font_size_override("font_size", 11)
		extra.add_theme_color_override("font_color", Color("526470"))
		extra.set_meta("ps_muted_label", true)
		row.add_child(extra)
	return pad


static func add_row(body: VBoxContainer, title: String, subtitle: String, controls: Array, leading: Control = null) -> MarginContainer:
	if body.get_child_count() > 0 and not (body.get_child_count() == 1 and body.get_child(0) is MarginContainer and not body.get_child(0).has_meta("ps_row")):
		body.add_child(make_divider())
	var pad := MarginContainer.new()
	pad.set_meta("ps_row", true)
	pad.add_theme_constant_override("margin_left", 18)
	pad.add_theme_constant_override("margin_right", 18)
	pad.add_theme_constant_override("margin_top", 11)
	pad.add_theme_constant_override("margin_bottom", 11)
	pad.custom_minimum_size = Vector2(0, 54)
	var hbox := HBoxContainer.new()
	hbox.add_theme_constant_override("separation", 12)
	pad.add_child(hbox)
	if leading != null:
		hbox.add_child(leading)
	var text_col := VBoxContainer.new()
	text_col.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	text_col.size_flags_vertical = Control.SIZE_SHRINK_CENTER
	text_col.add_theme_constant_override("separation", 2)
	hbox.add_child(text_col)
	var title_lbl := Label.new()
	title_lbl.text = title
	title_lbl.theme_type_variation = &"SettingsFieldLabel"
	title_lbl.add_theme_font_size_override("font_size", 14)
	title_lbl.set_meta("ps_title_label", true)
	text_col.add_child(title_lbl)
	if not subtitle.is_empty():
		var sub_lbl := Label.new()
		sub_lbl.text = subtitle
		sub_lbl.theme_type_variation = &"SettingsHelpText"
		sub_lbl.add_theme_font_size_override("font_size", 12)
		sub_lbl.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
		sub_lbl.set_meta("ps_muted_label", true)
		text_col.add_child(sub_lbl)
	for ctrl in controls:
		if ctrl is Control:
			ctrl.size_flags_vertical = Control.SIZE_SHRINK_CENTER
			hbox.add_child(ctrl)
	body.add_child(pad)
	return pad


static func make_divider() -> ColorRect:
	var line := ColorRect.new()
	line.custom_minimum_size = Vector2(0, 1)
	line.color = Color("eef3f7")
	line.mouse_filter = Control.MOUSE_FILTER_IGNORE
	line.set_meta("ps_divider", true)
	return line


static func make_security_note(text: String) -> PanelContainer:
	var panel := PanelContainer.new()
	var style := StyleBoxFlat.new()
	style.bg_color = Color("f6fbf8")
	style.corner_radius_bottom_left = 10
	style.corner_radius_bottom_right = 10
	style.content_margin_left = 18.0
	style.content_margin_right = 18.0
	style.content_margin_top = 10.0
	style.content_margin_bottom = 12.0
	panel.add_theme_stylebox_override("panel", style)
	panel.set_meta("ps_note", true)
	var row := HBoxContainer.new()
	row.add_theme_constant_override("separation", 8)
	panel.add_child(row)
	var ico := TextureRect.new()
	ico.texture = LOCK_ICON
	ico.modulate = Color("228b54")
	ico.custom_minimum_size = Vector2(14, 14)
	ico.size_flags_vertical = Control.SIZE_SHRINK_CENTER
	ico.expand_mode = TextureRect.EXPAND_IGNORE_SIZE
	ico.stretch_mode = TextureRect.STRETCH_KEEP_ASPECT_CENTERED
	row.add_child(ico)
	var lbl := Label.new()
	lbl.text = text
	lbl.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	lbl.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	lbl.add_theme_font_size_override("font_size", 12)
	lbl.add_theme_color_override("font_color", Color("2d5240"))
	row.add_child(lbl)
	return panel


static func make_warning_banner(text: String) -> PanelContainer:
	var panel := PanelContainer.new()
	var style := StyleBoxFlat.new()
	style.bg_color = Color("fff6e2")
	style.set_border_width_all(1)
	style.border_color = Color("eec97c")
	style.set_corner_radius_all(8)
	style.content_margin_left = 12.0
	style.content_margin_right = 12.0
	style.content_margin_top = 9.0
	style.content_margin_bottom = 9.0
	panel.add_theme_stylebox_override("panel", style)
	var row := HBoxContainer.new()
	row.add_theme_constant_override("separation", 8)
	panel.add_child(row)
	var ico := TextureRect.new()
	ico.texture = INFO_ICON
	ico.modulate = Color("7a4b00")
	ico.custom_minimum_size = Vector2(16, 16)
	ico.size_flags_vertical = Control.SIZE_SHRINK_CENTER
	ico.expand_mode = TextureRect.EXPAND_IGNORE_SIZE
	ico.stretch_mode = TextureRect.STRETCH_KEEP_ASPECT_CENTERED
	row.add_child(ico)
	var lbl := Label.new()
	lbl.text = text
	lbl.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	lbl.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	lbl.add_theme_font_size_override("font_size", 12)
	lbl.add_theme_color_override("font_color", Color("7a4b00"))
	row.add_child(lbl)
	return panel


static func set_row_disabled(row: Control, disabled: bool) -> void:
	if row == null:
		return
	row.modulate.a = 0.42 if disabled else 1.0
	_toggle_controls_recursive(row, disabled)


static func _toggle_controls_recursive(node: Node, disabled: bool) -> void:
	for child in node.get_children():
		if child is BaseButton:
			child.disabled = disabled
		elif child is Range:
			child.editable = not disabled
		elif child is LineEdit:
			child.editable = not disabled
		elif child.has_method("set_disabled"):
			child.set_disabled(disabled)
		else:
			_toggle_controls_recursive(child, disabled)


static func apply_dark_surfaces(root: Node, dark: bool) -> void:
	for child in root.get_children():
		_apply_dark_node(child, dark)
		apply_dark_surfaces(child, dark)


static func _apply_dark_node(node: Node, dark: bool) -> void:
	if node is PanelContainer and node.has_meta("ps_card"):
		_style_dark_card(node as PanelContainer, dark)
	elif node is ColorRect and node.has_meta("ps_divider"):
		(node as ColorRect).color = Color("293947") if dark else Color("eef3f7")
	elif node is Label:
		_style_dark_label(node as Label, dark)


static func _style_dark_card(card: PanelContainer, dark: bool) -> void:
	var style := card.get_theme_stylebox("panel") as StyleBoxFlat
	if style == null:
		return
	var danger := bool(card.get_meta("ps_danger", false))
	style.bg_color = Color("1d2a35") if dark else Color.WHITE
	if dark:
		style.border_color = Color("6e3535") if danger else Color("2f4150")
	else:
		style.border_color = Color("f1d2d2") if danger else Color("dbe7f0")


static func _style_dark_label(lbl: Label, dark: bool) -> void:
	if lbl.has_meta("ps_title_label"):
		lbl.add_theme_color_override("font_color", Color("e3edf3") if dark else Color("1f3340"))
	elif lbl.has_meta("ps_muted_label"):
		lbl.add_theme_color_override("font_color", Color("95aab8") if dark else Color("526470"))
