extends RefCounted
## 设置页 UI 工厂：统一卡片、行、角标与提示的构造、禁用状态及深浅色调色。

const LockIcon = preload("res://assets/ui/icons/ui_lock.svg")
const InfoIcon = preload("res://assets/ui/icons/ui_info_circle.svg")

const DesignTokens = preload("res://src/ui/design_tokens.gd")
const SegmentedControl = preload("res://src/ui/segmented_control.gd")

const BADGE_LOCAL := "local"
const BADGE_CLOUD := "cloud"
const META_CARD := &"ps_card"
const META_DANGER := &"ps_danger"
const META_ROW := &"ps_row"
const META_DIVIDER := &"ps_divider"
const META_NOTE := &"ps_note"
const META_BADGE := &"ps_badge"
const META_WARNING := &"ps_warning"
const META_TITLE_LABEL := &"ps_title_label"
const META_MUTED_LABEL := &"ps_muted_label"
const META_THEME_ICON := &"ps_theme_icon"
const CARD_RADIUS := 10
const ROW_PADDING_X := 18
const ROW_PADDING_Y := 11
const ROW_HEIGHT := 54
const DISABLED_ALPHA := 0.42
const HEADER_GAP := 10
const BADGE_RADIUS := 5
const BADGE_PADDING_X := 7.0
const BADGE_PADDING_Y := 2.0
const NOTE_PADDING_TOP := 10.0
const WARNING_PADDING_Y := 9.0
const SECURITY_ICON_SIZE := Vector2(14, 14)
const WARNING_ICON_SIZE := Vector2(16, 16)


## 类型化卡片与内容容器；卡片加入场景树前由调用方负责其生命周期。
class CardParts:
	extends RefCounted
	var card: PanelContainer
	var body: VBoxContainer

	func _init(card_node: PanelContainer, body_node: VBoxContainer) -> void:
		card = card_node
		body = body_node


static func make_header(
	title: String, badge_text: String, badge_kind: String, subtitle: String, right_action: Control = null
) -> VBoxContainer:
	var box := VBoxContainer.new()
	box.add_theme_constant_override("separation", int(DesignTokens.SPACE_XS))
	var top := HBoxContainer.new()
	top.add_theme_constant_override("separation", HEADER_GAP)
	box.add_child(top)
	var heading := Label.new()
	heading.text = title
	heading.theme_type_variation = &"SettingsPageTitle"
	heading.add_theme_font_size_override("font_size", DesignTokens.FONT_SETTINGS_TITLE)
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


static func make_badge(text: String, kind: String = BADGE_LOCAL) -> PanelContainer:
	var pill := PanelContainer.new()
	pill.set_meta(META_BADGE, kind)
	pill.size_flags_vertical = Control.SIZE_SHRINK_CENTER
	var style := StyleBoxFlat.new()
	style.set_corner_radius_all(BADGE_RADIUS)
	style.content_margin_left = BADGE_PADDING_X
	style.content_margin_right = BADGE_PADDING_X
	style.content_margin_top = BADGE_PADDING_Y
	style.content_margin_bottom = BADGE_PADDING_Y
	var is_cloud := kind == BADGE_CLOUD
	style.bg_color = DesignTokens.SETTINGS_BADGE_CLOUD_BG if is_cloud else DesignTokens.SETTINGS_BADGE_LOCAL_BG
	pill.add_theme_stylebox_override("panel", style)
	var lbl := Label.new()
	lbl.text = text
	lbl.add_theme_font_size_override("font_size", DesignTokens.FONT_SETTINGS_BADGE)
	lbl.add_theme_color_override(
		"font_color", DesignTokens.SETTINGS_BADGE_CLOUD_INK if is_cloud else DesignTokens.SETTINGS_BADGE_LOCAL_INK
	)
	pill.add_child(lbl)
	return pill


static func make_card(section_title: String = "", is_danger: bool = false, title_note: String = "") -> CardParts:
	var card := PanelContainer.new()
	card.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	var style := StyleBoxFlat.new()
	style.bg_color = DesignTokens.SETTINGS_CARD_BG
	style.set_border_width_all(1)
	style.border_color = DesignTokens.SETTINGS_DANGER_BORDER if is_danger else DesignTokens.BORDER_FLAT
	style.set_corner_radius_all(CARD_RADIUS)
	style.set_content_margin_all(0)
	card.add_theme_stylebox_override("panel", style)
	card.set_meta(META_CARD, true)
	card.set_meta(META_DANGER, is_danger)
	var body := VBoxContainer.new()
	body.add_theme_constant_override("separation", 0)
	card.add_child(body)
	if not section_title.is_empty():
		body.add_child(_make_card_heading(section_title, title_note))
	return CardParts.new(card, body)


static func add_row(
	body: VBoxContainer, title: String, subtitle: String, controls: Array[Control], leading: Control = null
) -> MarginContainer:
	var child_count := body.get_child_count()
	var first_child := body.get_child(0) if child_count > 0 else null
	var has_heading_only := child_count == 1 and first_child is MarginContainer and not first_child.has_meta(META_ROW)
	if child_count > 0 and not has_heading_only:
		body.add_child(make_divider())
	var pad := MarginContainer.new()
	pad.set_meta(META_ROW, true)
	pad.add_theme_constant_override("margin_left", ROW_PADDING_X)
	pad.add_theme_constant_override("margin_right", ROW_PADDING_X)
	pad.add_theme_constant_override("margin_top", ROW_PADDING_Y)
	pad.add_theme_constant_override("margin_bottom", ROW_PADDING_Y)
	pad.custom_minimum_size = Vector2(0, ROW_HEIGHT)
	var hbox := HBoxContainer.new()
	hbox.add_theme_constant_override("separation", int(DesignTokens.SPACE_MD))
	pad.add_child(hbox)
	if leading != null:
		hbox.add_child(leading)
	var text_col := VBoxContainer.new()
	text_col.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	text_col.size_flags_vertical = Control.SIZE_SHRINK_CENTER
	text_col.add_theme_constant_override("separation", int(BADGE_PADDING_Y))
	hbox.add_child(text_col)
	var title_lbl := Label.new()
	title_lbl.text = title
	title_lbl.theme_type_variation = &"SettingsFieldLabel"
	title_lbl.add_theme_font_size_override("font_size", DesignTokens.FONT_SETTINGS_FIELD)
	title_lbl.set_meta(META_TITLE_LABEL, true)
	text_col.add_child(title_lbl)
	if not subtitle.is_empty():
		var sub_lbl := Label.new()
		sub_lbl.text = subtitle
		sub_lbl.theme_type_variation = &"SettingsHelpText"
		sub_lbl.add_theme_font_size_override("font_size", DesignTokens.FONT_SETTINGS_HELP)
		sub_lbl.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
		sub_lbl.set_meta(META_MUTED_LABEL, true)
		text_col.add_child(sub_lbl)
	for ctrl in controls:
		ctrl.size_flags_vertical = Control.SIZE_SHRINK_CENTER
		hbox.add_child(ctrl)
	body.add_child(pad)
	return pad


static func make_divider() -> ColorRect:
	var line := ColorRect.new()
	line.custom_minimum_size = Vector2(0, 1)
	line.color = DesignTokens.SETTINGS_DIVIDER
	line.mouse_filter = Control.MOUSE_FILTER_IGNORE
	line.set_meta(META_DIVIDER, true)
	return line


static func make_security_note(text: String) -> PanelContainer:
	var panel := PanelContainer.new()
	var style := StyleBoxFlat.new()
	style.bg_color = DesignTokens.SETTINGS_NOTE_BG
	style.corner_radius_bottom_left = CARD_RADIUS
	style.corner_radius_bottom_right = CARD_RADIUS
	style.content_margin_left = ROW_PADDING_X
	style.content_margin_right = ROW_PADDING_X
	style.content_margin_top = NOTE_PADDING_TOP
	style.content_margin_bottom = DesignTokens.SPACE_MD
	panel.add_theme_stylebox_override("panel", style)
	panel.set_meta(META_NOTE, true)
	var row := HBoxContainer.new()
	row.add_theme_constant_override("separation", int(DesignTokens.SPACE_SM))
	panel.add_child(row)
	var ico := TextureRect.new()
	ico.texture = LockIcon
	ico.set_meta(META_THEME_ICON, "ui_lock")
	ico.modulate = DesignTokens.SETTINGS_NOTE_ICON
	ico.custom_minimum_size = SECURITY_ICON_SIZE
	ico.size_flags_vertical = Control.SIZE_SHRINK_CENTER
	ico.expand_mode = TextureRect.EXPAND_IGNORE_SIZE
	ico.stretch_mode = TextureRect.STRETCH_KEEP_ASPECT_CENTERED
	row.add_child(ico)
	var lbl := Label.new()
	lbl.text = text
	lbl.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	lbl.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	lbl.add_theme_font_size_override("font_size", DesignTokens.FONT_SETTINGS_HELP)
	lbl.add_theme_color_override("font_color", DesignTokens.SETTINGS_NOTE_INK)
	row.add_child(lbl)
	return panel


static func make_warning_banner(text: String) -> PanelContainer:
	var panel := PanelContainer.new()
	panel.set_meta(META_WARNING, true)
	var style := StyleBoxFlat.new()
	style.bg_color = DesignTokens.SETTINGS_WARNING_BG
	style.set_border_width_all(1)
	style.border_color = DesignTokens.SETTINGS_WARNING_BORDER
	style.set_corner_radius_all(DesignTokens.RADIUS_FLAT)
	style.content_margin_left = DesignTokens.SPACE_MD
	style.content_margin_right = DesignTokens.SPACE_MD
	style.content_margin_top = WARNING_PADDING_Y
	style.content_margin_bottom = WARNING_PADDING_Y
	panel.add_theme_stylebox_override("panel", style)
	var row := HBoxContainer.new()
	row.add_theme_constant_override("separation", int(DesignTokens.SPACE_SM))
	panel.add_child(row)
	var ico := TextureRect.new()
	ico.texture = InfoIcon
	ico.set_meta(META_THEME_ICON, "ui_info_circle")
	ico.modulate = DesignTokens.SETTINGS_WARNING_INK
	ico.custom_minimum_size = WARNING_ICON_SIZE
	ico.size_flags_vertical = Control.SIZE_SHRINK_CENTER
	ico.expand_mode = TextureRect.EXPAND_IGNORE_SIZE
	ico.stretch_mode = TextureRect.STRETCH_KEEP_ASPECT_CENTERED
	row.add_child(ico)
	var lbl := Label.new()
	lbl.text = text
	lbl.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	lbl.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	lbl.add_theme_font_size_override("font_size", DesignTokens.FONT_SETTINGS_HELP)
	lbl.add_theme_color_override("font_color", DesignTokens.SETTINGS_WARNING_INK)
	row.add_child(lbl)
	return panel


static func set_row_disabled(row: Control, is_disabled: bool) -> void:
	if row == null:
		return
	row.modulate.a = DISABLED_ALPHA if is_disabled else 1.0
	_toggle_controls_recursive(row, is_disabled)


## 返回工厂生成的第一个次要文字标签，供页面更新状态提示。
static func find_title_label(node: Node) -> Label:
	for child in node.find_children("*", "Label", true, false):
		if child.has_meta(META_TITLE_LABEL):
			return child as Label
	return null


static func find_muted_label(node: Node) -> Label:
	for child in node.find_children("*", "Label", true, false):
		if child.has_meta(META_MUTED_LABEL):
			return child as Label
	return null


## 包含 root 自身；每个节点只遍历一次，支持反复切换深浅色。
static func apply_dark_surfaces(root: Node, is_dark: bool, palette: Dictionary = {}) -> void:
	_apply_dark_node(root, is_dark, palette)
	for child in root.get_children():
		apply_dark_surfaces(child, is_dark, palette)


static func _make_card_heading(text: String, note: String) -> MarginContainer:
	var pad := MarginContainer.new()
	pad.add_theme_constant_override("margin_left", ROW_PADDING_X)
	pad.add_theme_constant_override("margin_right", ROW_PADDING_X)
	pad.add_theme_constant_override("margin_top", int(DesignTokens.SPACE_MD))
	pad.add_theme_constant_override("margin_bottom", int(DesignTokens.SPACE_XS))
	var row := HBoxContainer.new()
	row.add_theme_constant_override("separation", int(DesignTokens.SPACE_SM))
	pad.add_child(row)
	var lbl := Label.new()
	lbl.text = text
	lbl.add_theme_font_size_override("font_size", DesignTokens.FONT_SETTINGS_HELP)
	lbl.add_theme_color_override("font_color", DesignTokens.CONTROL_INK)
	lbl.set_meta(META_MUTED_LABEL, true)
	row.add_child(lbl)
	if not note.is_empty():
		var extra := Label.new()
		extra.text = note
		extra.add_theme_font_size_override("font_size", DesignTokens.FONT_SETTINGS_BADGE)
		extra.add_theme_color_override("font_color", DesignTokens.SETTINGS_MUTED)
		extra.set_meta(META_MUTED_LABEL, true)
		row.add_child(extra)
	return pad


static func _toggle_controls_recursive(node: Node, is_disabled: bool) -> void:
	for child in node.get_children():
		if child is BaseButton:
			child.disabled = is_disabled
		elif child is Slider:
			child.editable = not is_disabled
		elif child is SpinBox:
			child.editable = not is_disabled
		elif child is LineEdit:
			child.editable = not is_disabled
		elif child is TextEdit:
			child.editable = not is_disabled
		elif child is SegmentedControl:
			child.set_disabled(is_disabled)
		else:
			_toggle_controls_recursive(child, is_disabled)


static func _apply_dark_node(node: Node, is_dark: bool, palette: Dictionary) -> void:
	if node.has_meta(META_THEME_ICON):
		var icon_name := str(node.get_meta(META_THEME_ICON))
		var texture := load(DesignTokens.build_icon_path(icon_name, is_dark)) as Texture2D
		if node is TextureRect:
			(node as TextureRect).texture = texture
		elif node is Button:
			(node as Button).icon = texture
	if node is PanelContainer:
		if node.has_meta(META_CARD):
			_style_dark_card(node, is_dark, palette)
		elif node.has_meta(META_BADGE) or node.has_meta(META_NOTE) or node.has_meta(META_WARNING):
			_style_dark_notice(node, is_dark)
	elif node is ColorRect and node.has_meta(META_DIVIDER):
		node.color = DesignTokens.SETTINGS_DIVIDER_DARK if is_dark else DesignTokens.SETTINGS_DIVIDER
	elif node is Label:
		_style_dark_label(node, is_dark)


static func _style_dark_card(card: PanelContainer, is_dark: bool, palette: Dictionary) -> void:
	var style := card.get_theme_stylebox("panel") as StyleBoxFlat
	if style == null:
		return
	var is_danger := bool(card.get_meta(META_DANGER, false))
	var deep: Color = palette.get("deep", DesignTokens.ACCENT_DEEP)
	var yellow_outline := not is_dark and deep.is_equal_approx(Color("8f7a00"))
	style.bg_color = DesignTokens.SETTINGS_CARD_BG_DARK if is_dark else DesignTokens.SETTINGS_CARD_BG
	if is_dark:
		style.border_color = Color(0, 0, 0, 0)
		style.set_border_width_all(0)
	elif yellow_outline:
		style.border_color = DesignTokens.SETTINGS_DANGER_BORDER if is_danger else deep
		style.set_border_width_all(1)
	else:
		style.border_color = DesignTokens.SETTINGS_DANGER_BORDER if is_danger else DesignTokens.BORDER_FLAT
		style.set_border_width_all(1)


static func _style_dark_label(label: Label, is_dark: bool) -> void:
	if label.has_meta(META_TITLE_LABEL):
		label.add_theme_color_override(
			"font_color", DesignTokens.SETTINGS_INK_DARK if is_dark else DesignTokens.SETTINGS_INK
		)
	elif label.has_meta(META_MUTED_LABEL):
		label.add_theme_color_override(
			"font_color", DesignTokens.SETTINGS_MUTED_DARK if is_dark else DesignTokens.SETTINGS_MUTED
		)


static func _style_dark_notice(panel: PanelContainer, is_dark: bool) -> void:
	var style := panel.get_theme_stylebox("panel") as StyleBoxFlat
	if style == null:
		return
	var ink: Color
	var icon_ink: Color
	if panel.has_meta(META_BADGE):
		var is_cloud := str(panel.get_meta(META_BADGE)) == BADGE_CLOUD
		if is_cloud:
			style.bg_color = (
				DesignTokens.SETTINGS_BADGE_CLOUD_BG_DARK if is_dark else DesignTokens.SETTINGS_BADGE_CLOUD_BG
			)
			ink = DesignTokens.SETTINGS_BADGE_CLOUD_INK_DARK if is_dark else DesignTokens.SETTINGS_BADGE_CLOUD_INK
		else:
			style.bg_color = (
				DesignTokens.SETTINGS_BADGE_LOCAL_BG_DARK if is_dark else DesignTokens.SETTINGS_BADGE_LOCAL_BG
			)
			ink = DesignTokens.SETTINGS_BADGE_LOCAL_INK_DARK if is_dark else DesignTokens.SETTINGS_BADGE_LOCAL_INK
		icon_ink = ink
	elif panel.has_meta(META_NOTE):
		style.bg_color = DesignTokens.SETTINGS_NOTE_BG_DARK if is_dark else DesignTokens.SETTINGS_NOTE_BG
		ink = DesignTokens.SETTINGS_NOTE_INK_DARK if is_dark else DesignTokens.SETTINGS_NOTE_INK
		icon_ink = DesignTokens.SETTINGS_NOTE_ICON_DARK if is_dark else DesignTokens.SETTINGS_NOTE_ICON
	else:
		style.bg_color = DesignTokens.SETTINGS_WARNING_BG_DARK if is_dark else DesignTokens.SETTINGS_WARNING_BG
		style.border_color = (
			DesignTokens.SETTINGS_WARNING_BORDER_DARK if is_dark else DesignTokens.SETTINGS_WARNING_BORDER
		)
		ink = DesignTokens.SETTINGS_WARNING_INK_DARK if is_dark else DesignTokens.SETTINGS_WARNING_INK
		icon_ink = ink
	for label in panel.find_children("*", "Label", true, false):
		(label as Label).add_theme_color_override("font_color", ink)
	for icon in panel.find_children("*", "TextureRect", true, false):
		(icon as TextureRect).modulate = icon_ink
