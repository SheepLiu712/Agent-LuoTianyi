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
var _is_dark := false
var _is_drawer_dirty := true
var _normal_style: StyleBoxFlat
var _hover_style: StyleBoxFlat
var _open_style: StyleBoxFlat
var _badge_style: StyleBoxFlat
var _drawer_style: StyleBoxFlat

@onready var _row_btn: Button = %RowButton
@onready var _time_label: Label = %TimeLabel
@onready var _level_badge: PanelContainer = %LevelBadge
@onready var _level_label: Label = %LevelLabel
@onready var _category_label: Label = %CategoryLabel
@onready var _module_label: Label = %ModuleLabel
@onready var _event_text: RichTextLabel = %EventText
@onready var _drawer: PanelContainer = %Drawer
@onready var _details_grid: GridContainer = %DetailsGrid


func _ready() -> void:
	_badge_style = _ensure_local_panel_style(_level_badge)
	_drawer_style = _ensure_local_panel_style(_drawer)
	if not _row_btn.pressed.is_connected(_toggle_expanded):
		_row_btn.pressed.connect(_toggle_expanded)
	_refresh_view()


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
	_is_drawer_dirty = true
	if is_node_ready():
		_refresh_view()


func set_expanded(is_open: bool) -> void:
	if _is_expanded == is_open:
		return
	_is_expanded = is_open
	if not is_node_ready():
		return
	if _is_expanded and _is_drawer_dirty and not _entry.is_empty():
		_rebuild_drawer_details()
	_drawer.visible = _is_expanded
	_sync_row_style()


func set_dark(dark: bool) -> void:
	if _is_dark == dark:
		return
	_is_dark = dark
	_is_drawer_dirty = true
	if is_node_ready():
		_refresh_view()


func _toggle_expanded() -> void:
	set_expanded(not _is_expanded)


func _ensure_local_panel_style(panel: PanelContainer) -> StyleBoxFlat:
	var source := panel.get_theme_stylebox("panel") as StyleBoxFlat
	var box := source.duplicate() as StyleBoxFlat if source != null else StyleBoxFlat.new()
	panel.add_theme_stylebox_override("panel", box)
	return box


func _refresh_view() -> void:
	_init_row_styles()
	_sync_row_style()
	_sync_drawer_style()
	_drawer.visible = _is_expanded
	if _entry.is_empty():
		_clear_details_grid()
		return
	_sync_summary_cells()
	if _is_expanded:
		_rebuild_drawer_details()
	else:
		_clear_details_grid()
		_is_drawer_dirty = true


func _sync_summary_cells() -> void:
	_time_label.text = _format_time(_entry)
	_apply_optional_font(_time_label, "font", _mono_font)
	_time_label.add_theme_color_override("font_color", _muted_text_color())
	var level := str(_entry.get("level", "INFO"))
	var palette: Dictionary = _level_palette(level)
	_badge_style.bg_color = palette.get("bg", Color.WHITE)
	_level_label.text = level
	_apply_optional_font(_level_label, "font", _mono_font)
	_level_label.add_theme_color_override("font_color", palette.get("fg", Color.BLACK))
	_category_label.text = _category_text()
	_category_label.add_theme_color_override("font_color", _event_text_color())
	_module_label.text = str(_entry.get("module", ""))
	_module_label.add_theme_color_override("font_color", _event_text_color())
	_apply_optional_font(_event_text, "mono_font", _mono_font)
	_event_text.text = _format_event_bbcode()


func _apply_optional_font(control: Control, theme_key: String, font: Font) -> void:
	if font != null:
		control.add_theme_font_override(theme_key, font)
	else:
		control.remove_theme_font_override(theme_key)


func _init_row_styles() -> void:
	var level := str(_entry.get("level", "INFO"))
	var border := BORDER_ROW_DARK if _is_dark else BORDER_ROW
	var normal_bg := _normal_row_bg(level)
	var hover_bg := ROW_HOVER_BG_DARK if _is_dark else ROW_HOVER_BG
	var open_bg := ROW_OPEN_BG_DARK if _is_dark else ROW_OPEN_BG
	_normal_style = _update_or_make_row_box(_normal_style, normal_bg, border)
	_hover_style = _update_or_make_row_box(_hover_style, hover_bg, border)
	_open_style = _update_or_make_row_box(_open_style, open_bg, border)


func _normal_row_bg(level: String) -> Color:
	if _is_dark:
		if level == "WARN":
			return ROW_WARN_BG_DARK
		return ROW_ERROR_BG_DARK if level == "ERROR" else ROW_NORMAL_BG_DARK
	if level == "WARN":
		return ROW_WARN_BG
	return ROW_ERROR_BG if level == "ERROR" else ROW_NORMAL_BG


func _update_or_make_row_box(existing: StyleBoxFlat, bg: Color, border: Color) -> StyleBoxFlat:
	var box := existing if existing != null else StyleBoxFlat.new()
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


func _sync_drawer_style() -> void:
	if _drawer_style == null:
		return
	_drawer_style.bg_color = DRAWER_BG_DARK if _is_dark else DRAWER_BG
	_drawer_style.border_width_bottom = 1
	_drawer_style.border_color = DRAWER_BORDER_DARK if _is_dark else DRAWER_BORDER
	_drawer_style.content_margin_left = DRAWER_LEFT_INSET
	_drawer_style.content_margin_top = DRAWER_TOP_INSET
	_drawer_style.content_margin_right = DRAWER_RIGHT_INSET
	_drawer_style.content_margin_bottom = DRAWER_BOTTOM_INSET


func _rebuild_drawer_details() -> void:
	_clear_details_grid()
	for field: Dictionary in _drawer_fields():
		_details_grid.add_child(_make_kv_label(str(field.get("key", "")), field.get("value")))
	_is_drawer_dirty = false


func _clear_details_grid() -> void:
	if _details_grid == null:
		return
	for child in _details_grid.get_children():
		_details_grid.remove_child(child)
		child.queue_free()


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
	_apply_optional_font(rtl, "normal_font", _mono_font)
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
