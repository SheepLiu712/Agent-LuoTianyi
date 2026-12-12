extends RefCounted
## 设置页动态辅助与主题调色：承载动态角标生成、行级禁用状态、元数据标签查找及深浅色调色。

const DesignTokens = preload("res://src/ui/design_tokens.gd")
const SegmentedControl = preload("res://src/ui/segmented_control.gd")
const AppearanceTheme = preload("res://src/ui/appearance_theme.gd")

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
const META_OWN_PANEL_STYLE := &"_ps_own_panel_style"
const DISABLED_ALPHA := 0.42
const BADGE_RADIUS := 5
const BADGE_PADDING_X := 7.0
const BADGE_PADDING_Y := 2.0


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
	pill.set_meta(META_OWN_PANEL_STYLE, style)
	var lbl := Label.new()
	lbl.text = text
	lbl.add_theme_font_size_override("font_size", DesignTokens.FONT_SETTINGS_BADGE)
	lbl.add_theme_color_override(
		"font_color", DesignTokens.SETTINGS_BADGE_CLOUD_INK if is_cloud else DesignTokens.SETTINGS_BADGE_LOCAL_INK
	)
	pill.add_child(lbl)
	return pill


static func set_row_disabled(row: Control, is_disabled: bool) -> void:
	if row == null:
		return
	row.modulate.a = DISABLED_ALPHA if is_disabled else 1.0
	_toggle_controls_recursive(row, is_disabled)


static func find_title_label(node: Node) -> Label:
	for child in node.find_children("*", "Label", true, false):
		if child.has_meta(META_TITLE_LABEL):
			return child as Label
	return null


## 返回首个带 `ps_muted_label` 元数据的次要文字标签，供页面读取或更新状态提示。
static func find_muted_label(node: Node) -> Label:
	for child in node.find_children("*", "Label", true, false):
		if child.has_meta(META_MUTED_LABEL):
			return child as Label
	return null


## 包含 root 自身；每个节点只遍历一次，支持反复切换深浅色且保证实例级 StyleBox 隔离。
static func apply_dark_surfaces(root: Node, is_dark: bool, palette: Dictionary = {}) -> void:
	_apply_dark_node(root, is_dark, palette)
	for child in root.get_children():
		apply_dark_surfaces(child, is_dark, palette)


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
		_apply_theme_icon(node, is_dark)
	if node is PanelContainer:
		_apply_dark_panel(node as PanelContainer, is_dark, palette)
	elif node is ColorRect and node.has_meta(META_DIVIDER):
		(node as ColorRect).color = (
			DesignTokens.SETTINGS_DIVIDER_DARK if is_dark else DesignTokens.SETTINGS_DIVIDER
		)
	elif node is Label:
		_style_dark_label(node as Label, is_dark)


static func _apply_theme_icon(node: Node, is_dark: bool) -> void:
	var icon_name := str(node.get_meta(META_THEME_ICON))
	var texture := load(DesignTokens.build_icon_path(icon_name, is_dark)) as Texture2D
	if node is TextureRect:
		(node as TextureRect).texture = texture
	elif node is Button:
		(node as Button).icon = texture


static func _apply_dark_panel(panel: PanelContainer, is_dark: bool, palette: Dictionary) -> void:
	if panel.has_meta(META_CARD):
		_style_dark_card(panel, is_dark, palette)
	elif _is_notice_panel(panel):
		_style_dark_notice(panel, is_dark)


static func _is_notice_panel(panel: PanelContainer) -> bool:
	return panel.has_meta(META_BADGE) or panel.has_meta(META_NOTE) or panel.has_meta(META_WARNING)


static func _ensure_own_panel_style(panel: PanelContainer) -> StyleBoxFlat:
	if panel.has_meta(META_OWN_PANEL_STYLE):
		var cached: Variant = panel.get_meta(META_OWN_PANEL_STYLE)
		if cached is StyleBoxFlat:
			return cached as StyleBoxFlat
	var source := panel.get_theme_stylebox("panel") as StyleBoxFlat
	if source == null:
		return null
	var copy := source.duplicate() as StyleBoxFlat
	panel.add_theme_stylebox_override("panel", copy)
	panel.set_meta(META_OWN_PANEL_STYLE, copy)
	return copy


static func _style_dark_card(card: PanelContainer, is_dark: bool, palette: Dictionary) -> void:
	var style := _ensure_own_panel_style(card)
	if style == null:
		return
	# Preserve scene padding, but refresh alpha from SettingsCard after every theme change.
	card.remove_theme_stylebox_override("panel")
	var inherited := card.get_theme_stylebox("panel", "SettingsCard") as StyleBoxFlat
	var accent: Color = palette.get("accent", DesignTokens.ACCENT)
	var surface := DesignTokens.SETTINGS_CARD_BG_DARK if is_dark else AppearanceTheme.mix_surface(
		DesignTokens.SETTINGS_CARD_BG, accent, "card"
	)
	surface.a = inherited.bg_color.a if inherited != null else 1.0
	style.bg_color = surface
	card.add_theme_stylebox_override("panel", style)
	if is_dark:
		style.border_color = Color(0, 0, 0, 0)
		style.set_border_width_all(0)
		return
	var is_danger := card.has_meta(META_DANGER) and bool(card.get_meta(META_DANGER))
	var deep: Color = palette.get("deep", DesignTokens.ACCENT_DEEP)
	style.border_color = _card_light_border(is_danger, accent, deep, surface)
	style.set_border_width_all(1)


static func _card_light_border(is_danger: bool, accent: Color, deep: Color, surface: Color) -> Color:
	if is_danger:
		return DesignTokens.SETTINGS_DANGER_BORDER
	if AppearanceTheme.needs_outline(accent, surface, 3.0):
		return AppearanceTheme.ensure_contrast(deep, surface, 3.0)
	return DesignTokens.BORDER_FLAT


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
	var style := _ensure_own_panel_style(panel)
	if style == null:
		return
	var colors := _resolve_notice_colors(panel, style, is_dark)
	var ink: Color = colors["ink"]
	var icon_ink: Color = colors["icon_ink"]
	for label in panel.find_children("*", "Label", true, false):
		(label as Label).add_theme_color_override("font_color", ink)
	for icon in panel.find_children("*", "TextureRect", true, false):
		(icon as TextureRect).modulate = icon_ink


static func _resolve_notice_colors(
	panel: PanelContainer, style: StyleBoxFlat, is_dark: bool
) -> Dictionary[String, Color]:
	if panel.has_meta(META_BADGE):
		return _apply_badge_colors(str(panel.get_meta(META_BADGE)) == BADGE_CLOUD, style, is_dark)
	if panel.has_meta(META_NOTE):
		return _apply_note_colors(style, is_dark)
	return _apply_warning_colors(style, is_dark)


static func _apply_badge_colors(
	is_cloud: bool, style: StyleBoxFlat, is_dark: bool
) -> Dictionary[String, Color]:
	if is_cloud:
		style.bg_color = (
			DesignTokens.SETTINGS_BADGE_CLOUD_BG_DARK if is_dark else DesignTokens.SETTINGS_BADGE_CLOUD_BG
		)
		var cloud_ink := (
			DesignTokens.SETTINGS_BADGE_CLOUD_INK_DARK if is_dark else DesignTokens.SETTINGS_BADGE_CLOUD_INK
		)
		return {"ink": cloud_ink, "icon_ink": cloud_ink}
	style.bg_color = (
		DesignTokens.SETTINGS_BADGE_LOCAL_BG_DARK if is_dark else DesignTokens.SETTINGS_BADGE_LOCAL_BG
	)
	var local_ink := (
		DesignTokens.SETTINGS_BADGE_LOCAL_INK_DARK if is_dark else DesignTokens.SETTINGS_BADGE_LOCAL_INK
	)
	return {"ink": local_ink, "icon_ink": local_ink}


static func _apply_note_colors(style: StyleBoxFlat, is_dark: bool) -> Dictionary[String, Color]:
	style.bg_color = DesignTokens.SETTINGS_NOTE_BG_DARK if is_dark else DesignTokens.SETTINGS_NOTE_BG
	return {
		"ink": DesignTokens.SETTINGS_NOTE_INK_DARK if is_dark else DesignTokens.SETTINGS_NOTE_INK,
		"icon_ink": DesignTokens.SETTINGS_NOTE_ICON_DARK if is_dark else DesignTokens.SETTINGS_NOTE_ICON,
	}


static func _apply_warning_colors(style: StyleBoxFlat, is_dark: bool) -> Dictionary[String, Color]:
	style.bg_color = DesignTokens.SETTINGS_WARNING_BG_DARK if is_dark else DesignTokens.SETTINGS_WARNING_BG
	style.border_color = (
		DesignTokens.SETTINGS_WARNING_BORDER_DARK if is_dark else DesignTokens.SETTINGS_WARNING_BORDER
	)
	var ink := DesignTokens.SETTINGS_WARNING_INK_DARK if is_dark else DesignTokens.SETTINGS_WARNING_INK
	return {"ink": ink, "icon_ink": ink}
