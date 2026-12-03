extends BaseButton
## Pill toggle switch (34x20) matching the flat cyan desktop design.

const DesignTokens = preload("res://src/ui/design_tokens.gd")

const TRACK_SIZE := Vector2(34.0, 20.0)
const THUMB_SIZE := Vector2(16.0, 16.0)
const THUMB_INSET := 2.0
const ANIM_DURATION := 0.16
const DISABLED_THUMB_ALPHA := 0.88
const FOCUS_RING_EXPAND := 2.0
const FOCUS_RING_WIDTH := 2

static var _accent := DesignTokens.ACCENT
static var _accent_hover := DesignTokens.ACCENT_HOVER
static var _is_dark := false
static var _instances: Array[WeakRef] = []

var _thumb_t := 0.0
var _is_animating := false
var _tween: Tween
var _track_box := StyleBoxFlat.new()
var _thumb_box := StyleBoxFlat.new()
var _focus_box := StyleBoxFlat.new()


func _init() -> void:
	toggle_mode = true
	custom_minimum_size = TRACK_SIZE
	size_flags_vertical = Control.SIZE_SHRINK_CENTER
	size_flags_horizontal = Control.SIZE_SHRINK_BEGIN
	mouse_default_cursor_shape = Control.CURSOR_POINTING_HAND
	focus_mode = Control.FOCUS_ALL
	_track_box.set_corner_radius_all(int(TRACK_SIZE.y * 0.5))
	_track_box.anti_aliasing = true
	_thumb_box.set_corner_radius_all(int(THUMB_SIZE.y * 0.5))
	_thumb_box.bg_color = DesignTokens.SURFACE_WHITE
	_thumb_box.anti_aliasing = true
	_focus_box.draw_center = false
	_focus_box.set_border_width_all(FOCUS_RING_WIDTH)
	_focus_box.border_color = DesignTokens.CONTROL_FOCUS_RING
	_focus_box.set_corner_radius_all(int(TRACK_SIZE.y * 0.5 + FOCUS_RING_EXPAND))
	_focus_box.anti_aliasing = true


func _ready() -> void:
	_thumb_t = 1.0 if button_pressed else 0.0
	toggled.connect(_on_switch_toggled)
	_instances.append(weakref(self))


static func set_theme_accent(accent: Color, hover: Color, dark: bool = false) -> void:
	_accent = accent
	_accent_hover = hover
	_is_dark = dark
	var alive: Array[WeakRef] = []
	for ref in _instances:
		var node := ref.get_ref() as BaseButton
		if node != null:
			node.queue_redraw()
			alive.append(ref)
	_instances = alive


func _exit_tree() -> void:
	if _tween != null and _tween.is_valid():
		_tween.kill()
	_is_animating = false
	_set_thumb_t(1.0 if button_pressed else 0.0)
	var alive: Array[WeakRef] = []
	for ref in _instances:
		var node = ref.get_ref()
		if node != null and node != self:
			alive.append(ref)
	_instances = alive


func _draw() -> void:
	if not _is_animating:
		_thumb_t = 1.0 if button_pressed else 0.0
	var origin := Vector2(0.0, (size.y - TRACK_SIZE.y) * 0.5)
	_track_box.bg_color = _resolve_track_color()
	draw_style_box(_track_box, Rect2(origin, TRACK_SIZE))
	var thumb_x := origin.x + lerpf(THUMB_INSET, TRACK_SIZE.x - THUMB_SIZE.x - THUMB_INSET, _thumb_t)
	var thumb_y := origin.y + THUMB_INSET
	_thumb_box.bg_color = DesignTokens.SURFACE_WHITE
	_thumb_box.bg_color.a = DISABLED_THUMB_ALPHA if disabled else 1.0
	draw_style_box(_thumb_box, Rect2(Vector2(thumb_x, thumb_y), THUMB_SIZE))
	if has_focus():
		_focus_box.border_color = _accent
		var ring_expand := Vector2.ONE * FOCUS_RING_EXPAND
		draw_style_box(_focus_box, Rect2(origin - ring_expand, TRACK_SIZE + ring_expand * 2.0))


func _on_switch_toggled(is_pressed: bool) -> void:
	var target := 1.0 if is_pressed else 0.0
	if not is_inside_tree():
		_thumb_t = target
		queue_redraw()
		return
	if _tween != null and _tween.is_valid():
		_tween.kill()
	_is_animating = true
	_tween = create_tween()
	_tween.set_trans(Tween.TRANS_QUART).set_ease(Tween.EASE_OUT)
	_tween.tween_method(_set_thumb_t, _thumb_t, target, ANIM_DURATION)
	_tween.finished.connect(func() -> void: _is_animating = false)


func _set_thumb_t(value: float) -> void:
	_thumb_t = value
	queue_redraw()


func _resolve_track_color() -> Color:
	if disabled:
		return DesignTokens.NIGHT_BORDER if _is_dark else DesignTokens.SWITCH_TRACK_DISABLED
	if button_pressed:
		return _accent_hover if is_hovered() else _accent
	if _is_dark:
		return DesignTokens.NIGHT_RAISED if is_hovered() else DesignTokens.NIGHT_TOGGLE_TRACK
	return DesignTokens.SWITCH_TRACK_OFF_HOVER if is_hovered() else DesignTokens.SWITCH_TRACK_OFF
