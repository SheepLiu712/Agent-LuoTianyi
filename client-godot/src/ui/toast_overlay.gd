extends Control
## 可见舞台顶部的鼠标穿透提示。所有提示都会在有限时间后自动消失。

const UiStyleController = preload("res://src/application/ui_style_controller.gd")
const UiMotion = preload("res://src/ui/ui_motion.gd")
const Tokens = preload("res://src/ui/design_tokens.gd")

# 场景引用本脚本，工厂须运行期 load，不能通过 preload 引入自身场景。
const SCENE_PATH := "res://scenes/ui/components/toast_overlay.tscn"
const GROUP_NAME := &"toast_overlay"
const KIND_INFO := "info"
const KIND_SUCCESS := "success"
const KIND_WARNING := "warning"
const KIND_ERROR := "error"
const KIND_PROGRESS := "progress"
const DEFAULT_SECONDS := 2.5
const SAVING_SECONDS := 8.0
const FADE_IN := 0.16
const FADE_OUT := 0.20
const ENTER_SCALE := Vector2(0.96, 0.96)
const EXIT_SCALE := Vector2(0.97, 0.97)
const TOP_MARGIN := Tokens.SPACE_LG
const MAX_TEXT_WIDTH := 300.0
# 在普通页面控件之上显示，数值只由脚本设置。
const OVERLAY_Z_INDEX := 50

var _tween: Tween
var _kind := KIND_INFO
var _ui_style: UiStyleController
var _watched_stage: Node
var _watched_scroll: ScrollContainer
var _is_laying_out := false
var _deferred_layout_queued := false

@onready var _panel: PanelContainer = %Panel
@onready var _text: Label = %Text


func _enter_tree() -> void:
	_watch_parent()
	_connect_style()


func _ready() -> void:
	add_to_group(GROUP_NAME)
	z_index = OVERLAY_Z_INDEX
	set_notify_transform(true)
	hide()


func _exit_tree() -> void:
	_kill_tween()
	_unwatch_parent()
	_disconnect_style()
	hide()


func _notification(what: int) -> void:
	if not is_visible_in_tree():
		return
	if what == NOTIFICATION_TRANSFORM_CHANGED or what == NOTIFICATION_VISIBILITY_CHANGED:
		_layout()


static func present_in(
	source: Node, text: String, kind: String = KIND_INFO, seconds: float = DEFAULT_SECONDS, ui_style: UiStyleController = null
) -> Control:
	if not is_instance_valid(source) or text.strip_edges().is_empty() or not source.is_inside_tree():
		return null
	var host := _resolve_toast_host(source)
	if host == null:
		return null
	var toast := _find_host_toast(host)
	if toast == null:
		toast = (load(SCENE_PATH) as PackedScene).instantiate() as Control
		host.add_child(toast)
	# 自身场景不能静态 preload；通过检查过的公共方法访问实例。
	if ui_style != null:
		toast.call("set_ui_style", ui_style)
	toast.call("show_kind", text, kind, seconds)
	return toast


## 与页面共用 UiStyleController；未注入时复用 DesignTokens 的语义色板。
func set_ui_style(style: UiStyleController) -> void:
	_disconnect_style()
	_ui_style = style
	_connect_style()
	if is_node_ready() and visible:
		_apply_kind_style(_kind)
		_layout()


## 语义提示支持 info / success / warning / error / progress，未知种类使用 info 配色。
func show_kind(text: String, kind: String, seconds: float = DEFAULT_SECONDS) -> void:
	if text.strip_edges().is_empty():
		return
	var duration := _safe_duration(seconds)
	_kill_tween()
	_kind = kind
	_text.text = text
	_apply_kind_style(kind)
	show()
	_layout()
	_queue_layout()
	_panel.pivot_offset = Vector2(_panel.size.x * 0.5, 0.0)
	if UiMotion.should_reduce_motion(_ui_style):
		_show_instant(duration)
		return
	_panel.modulate.a = 0.0
	_panel.scale = ENTER_SCALE
	_tween = create_tween()
	_tween.set_trans(Tween.TRANS_QUART).set_ease(Tween.EASE_OUT)
	_tween.tween_property(_panel, "modulate:a", 1.0, FADE_IN)
	_tween.parallel().tween_property(_panel, "scale", Vector2.ONE, FADE_IN)
	_tween.tween_interval(duration)
	_tween.tween_property(_panel, "modulate:a", 0.0, FADE_OUT)
	_tween.parallel().tween_property(_panel, "scale", EXIT_SCALE, FADE_OUT)
	_tween.tween_callback(hide)


## 返回当前提示种类，供宿主按语义管理提示生命周期。
func get_kind() -> String:
	return _kind


## 判断当前提示是否为指定种类。
func is_kind(kind: String) -> bool:
	return _kind == kind


## 取消在途动画与到期隐藏任务，并立即清空文字、样式和可见状态。
func clear() -> void:
	_kill_tween()
	_kind = KIND_INFO
	if is_node_ready():
		_text.text = ""
		_panel.remove_theme_stylebox_override("panel")
	hide()


static func _resolve_toast_host(source: Node) -> Node:
	if source is Window or (source is Control and not source is Container):
		return source
	return source.get_window()


static func _find_host_toast(host: Node) -> Control:
	for child in host.get_children():
		if (
			child is Control
			and child.is_in_group(GROUP_NAME)
			and not child.is_queued_for_deletion()
			and child.has_method("show_kind")
			and child.has_method("set_ui_style")
		):
			return child
	return null


func _connect_style() -> void:
	if _ui_style != null and not _ui_style.style_changed.is_connected(_on_style_changed):
		_ui_style.style_changed.connect(_on_style_changed)


func _disconnect_style() -> void:
	if _ui_style != null and _ui_style.style_changed.is_connected(_on_style_changed):
		_ui_style.style_changed.disconnect(_on_style_changed)


func _on_style_changed() -> void:
	if is_node_ready() and visible:
		_apply_kind_style(_kind)
		_layout()


# 舞台直接取父级尺寸，避免页面重新显示时使用自身的旧 rect。
func _stage_size() -> Vector2:
	var parent := get_parent()
	if parent is Control and not parent is Container:
		return parent.size
	if parent is Window:
		return Vector2(parent.size)
	return size


func _visible_stage_rect() -> Rect2:
	if get_parent() is Container:
		var scroll := _enclosing_scroll()
		if scroll != null and scroll.size.x > 0.0 and scroll.size.y > 0.0:
			var offset := scroll.get_global_position() - get_global_position()
			return Rect2(offset, scroll.size)
	return Rect2(Vector2.ZERO, _stage_size())


func _enclosing_scroll() -> ScrollContainer:
	var current := get_parent()
	while current != null:
		if current is ScrollContainer:
			return current
		if current is Window:
			break
		current = current.get_parent()
	return null


func _layout() -> void:
	_deferred_layout_queued = false
	if not is_node_ready() or not is_inside_tree() or not is_visible_in_tree() or _is_laying_out:
		return
	_is_laying_out = true
	_fill_stage()
	var area := _visible_stage_rect()
	var padding := _panel.get_theme_stylebox("panel").get_minimum_size()
	var text_width := _measure_text_width(maxf(1.0, area.size.x - padding.x))
	var text_height := _measure_text_height(text_width)
	_text.autowrap_mode = (
		TextServer.AUTOWRAP_OFF if _single_line_width() <= text_width + 0.5 else TextServer.AUTOWRAP_WORD_SMART
	)
	_text.custom_minimum_size = Vector2(text_width, text_height)
	_text.update_minimum_size()
	_panel.update_minimum_size()
	_panel.size = Vector2(ceilf(text_width + padding.x), ceilf(text_height + padding.y))
	var x := area.position.x + (area.size.x - _panel.size.x) * 0.5
	var max_offset_y := maxf(0.0, area.size.y - _panel.size.y)
	var y := area.position.y + minf(TOP_MARGIN, max_offset_y)
	_panel.position = Vector2(x, y).round()
	_is_laying_out = false


func _queue_layout() -> void:
	if _deferred_layout_queued:
		return
	_deferred_layout_queued = true
	_layout.call_deferred()


func _single_line_width() -> float:
	var font := _text.get_theme_font("font")
	var font_size := _text.get_theme_font_size("font_size")
	if font == null:
		return 0.0
	return font.get_multiline_string_size(
		_text.text, HORIZONTAL_ALIGNMENT_LEFT, -1.0, font_size
	).x


func _measure_text_width(available_width: float) -> float:
	var font := _text.get_theme_font("font")
	var font_size := _text.get_theme_font_size("font_size")
	if font == null:
		return minf(MAX_TEXT_WIDTH, available_width)
	return ceilf(clampf(_single_line_width(), 1.0, minf(MAX_TEXT_WIDTH, available_width)))


func _measure_text_height(text_width: float) -> float:
	var font := _text.get_theme_font("font")
	var font_size := _text.get_theme_font_size("font_size")
	if font == null:
		return float(font_size)
	var measured := font.get_multiline_string_size(
		_text.text, HORIZONTAL_ALIGNMENT_LEFT, text_width, font_size
	)
	if _single_line_width() <= text_width + 0.5:
		return ceilf(font.get_height(font_size))
	return ceilf(maxf(measured.y, font.get_height(font_size)))


# 普通控件与窗口作为舞台时铺满，Container 的直接子节点仍由容器分配尺寸。
func _fill_stage() -> void:
	var parent := get_parent()
	if (parent is Control and not parent is Container) or parent is Window:
		set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)


func _watch_parent() -> void:
	_watched_stage = get_parent()
	if _watched_stage is Control:
		(_watched_stage as Control).resized.connect(_on_stage_resized)
	elif _watched_stage is Window:
		(_watched_stage as Window).size_changed.connect(_on_stage_resized)
	_watched_scroll = _enclosing_scroll()
	if _watched_scroll != null:
		if _watched_scroll != _watched_stage:
			_watched_scroll.resized.connect(_on_stage_resized)
		_watched_scroll.sort_children.connect(_on_scroll_content_sorted)
		_watched_scroll.get_v_scroll_bar().value_changed.connect(_on_scroll_value_changed)


func _unwatch_parent() -> void:
	if is_instance_valid(_watched_stage):
		if _watched_stage is Control:
			(_watched_stage as Control).resized.disconnect(_on_stage_resized)
		elif _watched_stage is Window:
			(_watched_stage as Window).size_changed.disconnect(_on_stage_resized)
	if is_instance_valid(_watched_scroll):
		if _watched_scroll != _watched_stage:
			_watched_scroll.resized.disconnect(_on_stage_resized)
		_watched_scroll.sort_children.disconnect(_on_scroll_content_sorted)
		_watched_scroll.get_v_scroll_bar().value_changed.disconnect(_on_scroll_value_changed)
	_watched_stage = null
	_watched_scroll = null


func _on_stage_resized() -> void:
	_layout()


func _on_scroll_content_sorted() -> void:
	_layout()


func _on_scroll_value_changed(_value: float) -> void:
	_layout.call_deferred()


func _show_instant(seconds: float) -> void:
	_panel.modulate.a = 1.0
	_panel.scale = Vector2.ONE
	_tween = create_tween()
	_tween.tween_interval(_safe_duration(seconds))
	_tween.tween_callback(hide)


static func _safe_duration(seconds: float) -> float:
	if not is_finite(seconds) or seconds <= 0.0:
		return DEFAULT_SECONDS
	return seconds


func _apply_kind_style(kind: String) -> void:
	var style := _panel.get_theme_stylebox("panel").duplicate() as StyleBoxFlat
	if style == null:
		return
	if _ui_style != null:
		_ui_style.apply_toast_style(style, kind)
		_text.add_theme_color_override("font_color", _ui_style.get_toast_text_color(kind))
	else:
		var palette := Tokens.get_toast_palette(kind)
		style.bg_color = palette.get("bg", Tokens.SURFACE_WHITE)
		style.border_color = palette.get("border", Tokens.ACCENT_DEEP)
		style.set_border_width_all(1)
	_panel.add_theme_stylebox_override("panel", style)


func _kill_tween() -> void:
	if _tween != null and _tween.is_valid():
		_tween.kill()
	_tween = null
