extends VBoxContainer
## 结构化日志单行组件：表格摘要行 + 点击懒加载展开的双列 JSON 详情抽屉。

const Schema = preload("res://src/logging/log_schema.gd")

const ROW_HEIGHT := 34.0
const TIME_COLUMN_WIDTH := 104.0
const LEVEL_COLUMN_WIDTH := 64.0
const CATEGORY_COLUMN_WIDTH := 72.0
const MODULE_COLUMN_WIDTH := 78.0
const CONTENT_HORIZONTAL_INSET := 14.0
const COLUMN_SEPARATION := 8
const TIME_FONT_SIZE := 12
const LEVEL_FONT_SIZE := 11
const TEXT_FONT_SIZE := 12
const BADGE_CORNER_RADIUS := 4
const BADGE_HORIZONTAL_PADDING := 6.0
const BADGE_VERTICAL_PADDING := 1.0
const DRAWER_LEFT_INSET := 240.0
const DRAWER_TOP_INSET := 10.0
const DRAWER_RIGHT_INSET := 14.0
const DRAWER_BOTTOM_INSET := 10.0
const DRAWER_COLUMN_SEPARATION := 24
const DRAWER_ROW_SEPARATION := 3
const ISO_TIME_OFFSET := 11
const ISO_TIME_LENGTH := 8
const MILLISECONDS_PER_SECOND := 1000

const COLOR_EVENT_TEXT := "#1f3340"
const COLOR_MUTED_TEXT := "#526470"
const COLOR_EVENT_TAG_BG := "#f1f5f8"
const COLOR_EVENT_TAG_TEXT := "#3f5563"
const COLOR_VALUE_STRING := "#2b7a3d"
const COLOR_VALUE_NUMBER := "#9c5700"
const COLOR_DETAIL_KEY := "#1e6899"
const COLOR_EVENT_TEXT_DARK := "#f2f3f4"
const COLOR_MUTED_TEXT_DARK := "#a4a8ac"
const COLOR_EVENT_TAG_BG_DARK := "#2a2d30"
const COLOR_EVENT_TAG_TEXT_DARK := "#d9dcdf"
const COLOR_VALUE_STRING_DARK := "#8fd19e"
const COLOR_VALUE_NUMBER_DARK := "#f0c674"
const COLOR_DETAIL_KEY_DARK := "#8cd8ff"

const ROW_NORMAL_BG := Color("ffffff")
const ROW_WARN_BG := Color("fffaf0")
const ROW_ERROR_BG := Color("fff5f5")
const ROW_OPEN_BG := Color("eaf6ff")
const ROW_HOVER_BG := Color("f3f9fd")
const BORDER_ROW := Color("f0f4f7")
const DRAWER_BG := Color("f4f9fd")
const DRAWER_BORDER := Color("e1ebf2")
const ROW_NORMAL_BG_DARK := Color("1e2124")
const ROW_WARN_BG_DARK := Color("2f2a1f")
const ROW_ERROR_BG_DARK := Color("332124")
const ROW_OPEN_BG_DARK := Color("30363c")
const ROW_HOVER_BG_DARK := Color("2a2d30")
const BORDER_ROW_DARK := Color("2e3134")
const DRAWER_BG_DARK := Color("17191b")
const DRAWER_BORDER_DARK := Color("2e3134")

const LEVEL_STYLES := {
	"INFO": {"bg": Color("e3f3fc"), "fg": Color("126091")},
	"WARN": {"bg": Color("fff1d9"), "fg": Color("8f4f00")},
	"ERROR": {"bg": Color("fde6e6"), "fg": Color("b42f2f")},
	"DEBUG": {"bg": Color("eef1f3"), "fg": Color("526069")},
}
const LEVEL_STYLES_DARK := {
	"INFO": {"bg": Color("173647"), "fg": Color("8cd8ff")},
	"WARN": {"bg": Color("3b321b"), "fg": Color("f0c674")},
	"ERROR": {"bg": Color("3b2326"), "fg": Color("ff9a9a")},
	"DEBUG": {"bg": Color("29343b"), "fg": Color("b8c6cf")},
}

var _entry: Dictionary = {}
var _mono_font: Font
var _is_expanded := false
var _row_btn: Button
var _drawer: PanelContainer
var _normal_style: StyleBoxFlat
var _hover_style: StyleBoxFlat
var _open_style: StyleBoxFlat
var _is_dark := false


func _ready() -> void:
	add_theme_constant_override("separation", 0)
	size_flags_horizontal = Control.SIZE_EXPAND_FILL
	if not _entry.is_empty():
		_build_summary()
		if _is_expanded:
			_build_drawer()
			_drawer.visible = true


static func _format_time(entry: Dictionary) -> String:
	var raw := str(entry.get("time", ""))
	var hms := raw.substr(ISO_TIME_OFFSET, ISO_TIME_LENGTH) \
		if raw.length() >= ISO_TIME_OFFSET + ISO_TIME_LENGTH else raw
	if entry.has("elapsed_ms"):
		return "%s.%03d" % [hms, posmod(int(entry.get("elapsed_ms", 0)), MILLISECONDS_PER_SECOND)]
	return hms


static func _esc(raw: String) -> String:
	return raw.replace("[", "[lb]")


func setup(entry: Dictionary, mono_font: Font) -> void:
	_entry = entry.duplicate(true)
	_mono_font = mono_font
	if _row_btn != null or _drawer != null:
		_clear_rendered_content()
	if not is_node_ready():
		return
	_build_summary()
	if _is_expanded:
		_build_drawer()
		_drawer.visible = true
	_sync_row_style()


func set_expanded(is_open: bool) -> void:
	if _is_expanded == is_open:
		return
	_is_expanded = is_open
	if _is_expanded and _drawer == null:
		_build_drawer()
	if _drawer != null:
		_drawer.visible = _is_expanded
	_sync_row_style()


func set_dark(dark: bool) -> void:
	if _is_dark == dark:
		return
	_is_dark = dark
	if not is_node_ready() or _entry.is_empty():
		return
	_clear_rendered_content()
	_build_summary()
	if _is_expanded:
		_build_drawer()
		_drawer.visible = true


func _toggle_expanded() -> void:
	set_expanded(not _is_expanded)


func _build_summary() -> void:
	if _row_btn != null:
		return
	_init_row_styles()
	_row_btn = Button.new()
	_row_btn.custom_minimum_size = Vector2(0, ROW_HEIGHT)
	_row_btn.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	_row_btn.mouse_default_cursor_shape = Control.CURSOR_POINTING_HAND
	_row_btn.focus_mode = Control.FOCUS_NONE
	_row_btn.pressed.connect(_toggle_expanded)
	_sync_row_style()

	var cols := HBoxContainer.new()
	cols.set_anchors_preset(Control.PRESET_FULL_RECT)
	cols.offset_left = CONTENT_HORIZONTAL_INSET
	cols.offset_right = -CONTENT_HORIZONTAL_INSET
	cols.mouse_filter = Control.MOUSE_FILTER_IGNORE
	cols.add_theme_constant_override("separation", COLUMN_SEPARATION)
	_row_btn.add_child(cols)

	cols.add_child(_make_time_label())
	cols.add_child(_make_level_cell())
	cols.add_child(_make_text_cell(_category_text(), CATEGORY_COLUMN_WIDTH, _event_text_color()))
	cols.add_child(_make_text_cell(str(_entry.get("module", "")), MODULE_COLUMN_WIDTH, _event_text_color()))
	cols.add_child(_make_event_rich_label())
	add_child(_row_btn)


func _init_row_styles() -> void:
	var level := str(_entry.get("level", "INFO"))
	if _is_dark:
		var dark_bg := ROW_WARN_BG_DARK if level == "WARN" else (ROW_ERROR_BG_DARK if level == "ERROR" else ROW_NORMAL_BG_DARK)
		_normal_style = _make_row_box(dark_bg, BORDER_ROW_DARK)
		_hover_style = _make_row_box(ROW_HOVER_BG_DARK, BORDER_ROW_DARK)
		_open_style = _make_row_box(ROW_OPEN_BG_DARK, BORDER_ROW_DARK)
		return
	var base_bg := ROW_WARN_BG if level == "WARN" else (ROW_ERROR_BG if level == "ERROR" else ROW_NORMAL_BG)
	_normal_style = _make_row_box(base_bg, BORDER_ROW)
	_hover_style = _make_row_box(ROW_HOVER_BG, BORDER_ROW)
	_open_style = _make_row_box(ROW_OPEN_BG, BORDER_ROW)


func _make_row_box(bg: Color, border: Color) -> StyleBoxFlat:
	var box := StyleBoxFlat.new()
	box.bg_color = bg
	box.border_width_bottom = 1
	box.border_color = border
	return box


func _sync_row_style() -> void:
	if _row_btn == null:
		return
	_row_btn.add_theme_stylebox_override("normal", _open_style if _is_expanded else _normal_style)
	_row_btn.add_theme_stylebox_override("hover", _open_style if _is_expanded else _hover_style)
	_row_btn.add_theme_stylebox_override("pressed", _open_style)


func _make_time_label() -> Label:
	var lbl := Label.new()
	lbl.custom_minimum_size = Vector2(TIME_COLUMN_WIDTH, 0)
	lbl.size_flags_vertical = Control.SIZE_SHRINK_CENTER
	lbl.mouse_filter = Control.MOUSE_FILTER_IGNORE
	lbl.text = _format_time(_entry)
	lbl.add_theme_font_override("font", _mono_font)
	lbl.add_theme_font_size_override("font_size", TIME_FONT_SIZE)
	lbl.add_theme_color_override("font_color", _muted_text_color())
	return lbl


func _make_level_cell() -> Control:
	var wrap := HBoxContainer.new()
	wrap.custom_minimum_size = Vector2(LEVEL_COLUMN_WIDTH, 0)
	wrap.size_flags_vertical = Control.SIZE_SHRINK_CENTER
	wrap.mouse_filter = Control.MOUSE_FILTER_IGNORE
	var level := str(_entry.get("level", "INFO"))
	var palette: Dictionary = _level_palette(level)
	var badge := PanelContainer.new()
	badge.mouse_filter = Control.MOUSE_FILTER_IGNORE
	var box := StyleBoxFlat.new()
	box.bg_color = palette.get("bg", Color.WHITE)
	box.set_corner_radius_all(BADGE_CORNER_RADIUS)
	box.content_margin_left = BADGE_HORIZONTAL_PADDING
	box.content_margin_right = BADGE_HORIZONTAL_PADDING
	box.content_margin_top = BADGE_VERTICAL_PADDING
	box.content_margin_bottom = BADGE_VERTICAL_PADDING
	badge.add_theme_stylebox_override("panel", box)
	var lbl := Label.new()
	lbl.mouse_filter = Control.MOUSE_FILTER_IGNORE
	lbl.text = level
	lbl.add_theme_font_override("font", _mono_font)
	lbl.add_theme_font_size_override("font_size", LEVEL_FONT_SIZE)
	lbl.add_theme_color_override("font_color", palette.get("fg", Color.BLACK))
	badge.add_child(lbl)
	wrap.add_child(badge)
	return wrap


func _make_text_cell(text_value: String, width: float, color: Color) -> Label:
	var lbl := Label.new()
	lbl.custom_minimum_size = Vector2(width, 0)
	lbl.size_flags_vertical = Control.SIZE_SHRINK_CENTER
	lbl.clip_text = true
	lbl.text_overrun_behavior = TextServer.OVERRUN_TRIM_ELLIPSIS
	lbl.mouse_filter = Control.MOUSE_FILTER_IGNORE
	lbl.text = text_value
	lbl.add_theme_font_size_override("font_size", TEXT_FONT_SIZE)
	lbl.add_theme_color_override("font_color", color)
	return lbl


func _make_event_rich_label() -> RichTextLabel:
	var rtl := RichTextLabel.new()
	rtl.bbcode_enabled = true
	rtl.fit_content = true
	rtl.scroll_active = false
	rtl.autowrap_mode = TextServer.AUTOWRAP_OFF
	rtl.clip_contents = true
	rtl.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	rtl.size_flags_vertical = Control.SIZE_SHRINK_CENTER
	rtl.mouse_filter = Control.MOUSE_FILTER_IGNORE
	rtl.add_theme_font_size_override("normal_font_size", 12)
	rtl.add_theme_font_override("mono_font", _mono_font)
	rtl.add_theme_font_size_override("mono_font_size", 11)
	rtl.text = _format_event_bbcode()
	return rtl


func _format_event_bbcode() -> String:
	var msg := _esc(str(_entry.get("message", "")))
	var tag := _event_tag()
	var metric := _event_metric()
	var out := "[color=%s]%s[/color]" % [_event_text_color().to_html(false), msg]
	if not tag.is_empty():
		out += " [color=%s]·[/color] [bgcolor=%s][color=%s][code] %s [/code][/color][/bgcolor]" % [
			_muted_text_color().to_html(false), _tag_bg_color().to_html(false),
			_tag_text_color().to_html(false), _esc(tag),
		]
	if not metric.is_empty():
		out += "  [color=%s]%s[/color]" % [_muted_text_color().to_html(false), _esc(metric)]
	return out


func _event_tag() -> String:
	var code := str(_entry.get("code", ""))
	if not code.is_empty() and code != "OK":
		return code
	var method := str(_entry.get("method", ""))
	if not method.is_empty():
		return method
	return str(_entry.get("event", ""))


func _event_metric() -> String:
	if _entry.has("duration_ms"):
		return "%d ms" % int(_entry.get("duration_ms", 0))
	if _entry.has("bytes"):
		return "%d B" % int(_entry.get("bytes", 0))
	if _entry.has("count"):
		return "%d" % int(_entry.get("count", 0))
	var route := str(_entry.get("route", ""))
	if not route.is_empty():
		return route
	var phase := str(_entry.get("phase", ""))
	return phase if not phase.is_empty() and phase != "unknown" else ""


func _category_text() -> String:
	var cat := str(_entry.get("category", "system"))
	return str(Schema.CATEGORY_LABELS.get(cat, cat))


func _build_drawer() -> void:
	_drawer = PanelContainer.new()
	var box := StyleBoxFlat.new()
	box.bg_color = DRAWER_BG_DARK if _is_dark else DRAWER_BG
	box.border_width_bottom = 1
	box.border_color = DRAWER_BORDER_DARK if _is_dark else DRAWER_BORDER
	box.content_margin_left = DRAWER_LEFT_INSET
	box.content_margin_top = DRAWER_TOP_INSET
	box.content_margin_right = DRAWER_RIGHT_INSET
	box.content_margin_bottom = DRAWER_BOTTOM_INSET
	_drawer.add_theme_stylebox_override("panel", box)

	var grid := GridContainer.new()
	grid.columns = 2
	grid.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	grid.add_theme_constant_override("h_separation", DRAWER_COLUMN_SEPARATION)
	grid.add_theme_constant_override("v_separation", DRAWER_ROW_SEPARATION)
	for field: Dictionary in _drawer_fields():
		grid.add_child(_make_kv_label(str(field.get("key", "")), field.get("value")))
	_drawer.add_child(grid)
	add_child(_drawer)


func _clear_rendered_content() -> void:
	for child in get_children():
		remove_child(child)
		child.queue_free()
	_row_btn = null
	_drawer = null
	_normal_style = null
	_hover_style = null
	_open_style = null


func _drawer_fields() -> Array[Dictionary]:
	var fields := {}
	for key in _entry:
		if key in ["message", "level", "category", "module"]:
			continue
		var field_value: Variant = _entry.get(key)
		if key == "data" and field_value is Dictionary:
			for sub_key: Variant in field_value:
				fields[str(sub_key)] = field_value.get(sub_key)
		else:
			fields[str(key)] = field_value
	var keys := fields.keys()
	keys.sort()
	var pairs: Array[Dictionary] = []
	for k in keys:
		var val: Variant = fields.get(k)
		if val is String and str(val).is_empty():
			continue
		pairs.append({"key": str(k), "value": val})
	return pairs


func _make_kv_label(key_name: String, value: Variant) -> RichTextLabel:
	var rtl := RichTextLabel.new()
	rtl.bbcode_enabled = true
	rtl.fit_content = true
	rtl.scroll_active = false
	rtl.selection_enabled = true
	rtl.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	rtl.add_theme_font_override("normal_font", _mono_font)
	rtl.add_theme_font_size_override("normal_font_size", 12)
	var val_str := ""
	var val_color := COLOR_VALUE_STRING_DARK if _is_dark else COLOR_VALUE_STRING
	if value is int or value is float or value is bool:
		val_str = str(value)
		val_color = COLOR_VALUE_NUMBER_DARK if _is_dark else COLOR_VALUE_NUMBER
	else:
		val_str = "\"%s\"" % _esc(str(value))
	rtl.text = "[color=%s]%s[/color]  [color=%s]%s[/color]" % [
		COLOR_DETAIL_KEY_DARK if _is_dark else COLOR_DETAIL_KEY, _esc(key_name), val_color, val_str,
	]
	return rtl


func _event_text_color() -> Color:
	return Color(COLOR_EVENT_TEXT_DARK) if _is_dark else Color(COLOR_EVENT_TEXT)


func _muted_text_color() -> Color:
	return Color(COLOR_MUTED_TEXT_DARK) if _is_dark else Color(COLOR_MUTED_TEXT)


func _tag_bg_color() -> Color:
	return Color(COLOR_EVENT_TAG_BG_DARK) if _is_dark else Color(COLOR_EVENT_TAG_BG)


func _tag_text_color() -> Color:
	return Color(COLOR_EVENT_TAG_TEXT_DARK) if _is_dark else Color(COLOR_EVENT_TAG_TEXT)


func _level_palette(level: String) -> Dictionary:
	var styles := LEVEL_STYLES_DARK if _is_dark else LEVEL_STYLES
	return styles.get(level, styles.get("INFO", {}))
