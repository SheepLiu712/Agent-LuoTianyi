extends RefCounted
## 普通交互动效使用强缓出、中心对齐和 <300ms 预算，并支持中断与 reduced-motion。

const PRESS_DOWN_DURATION := 0.09
const PRESS_UP_DURATION := 0.14
const OVERLAY_OPEN_DURATION := 0.18
const OVERLAY_CLOSE_DURATION := 0.13
const OVERLAY_START_SCALE := 0.95
const OVERLAY_DISMISS_SCALE := 0.96
const OVERLAY_FADE_DURATION := 0.15
const DEFAULT_PRESS_SCALE := 0.97
const DEFAULT_TRAVEL_Y := -6.0
const TWEEN_META := &"_ui_motion_tween"
const PRESS_TWEEN_META := &"_press_tween"
const PRESS_BOUND_META := &"_tactile_bound"
const REST_POSITION_META := &"_ui_motion_rest_pos"


static func bind_interactive_cursors(node: Node) -> void:
	if not is_instance_valid(node):
		return
	if node is BaseButton:
		(node as BaseButton).mouse_default_cursor_shape = Control.CURSOR_POINTING_HAND
	for child in node.get_children():
		bind_interactive_cursors(child)


## 有意支持样式对象或惰性 Callable；调用方可在动画触发时才读取最新偏好。
static func should_reduce_motion(ui_style: Variant = null) -> bool:
	if ui_style is Callable and not ui_style.is_valid():
		return false
	var style: Variant = ui_style.call() if ui_style is Callable else ui_style
	if style is Object and is_instance_valid(style) and style.has_method("prefers_reduced_motion"):
		return bool(style.prefers_reduced_motion())
	return false


static func kill_tween(node: Node, key: StringName = TWEEN_META) -> void:
	if not is_instance_valid(node) or not node.has_meta(key):
		return
	var active: Variant = node.get_meta(key)
	if active is Tween and active.is_valid():
		active.kill()
	node.remove_meta(key)


static func bind_tactile_press(
	button: BaseButton, ui_style_provider: Variant = null, press_scale: float = DEFAULT_PRESS_SCALE
) -> void:
	if not is_instance_valid(button) or button.has_meta(PRESS_BOUND_META):
		return
	button.set_meta(PRESS_BOUND_META, true)
	button.resized.connect(_sync_center_pivot.bind(button))
	button.button_down.connect(
		_animate_press.bind(button, press_scale, PRESS_DOWN_DURATION, Tween.TRANS_QUAD, ui_style_provider)
	)
	var release := _animate_press.bind(button, 1.0, PRESS_UP_DURATION, Tween.TRANS_QUART, ui_style_provider)
	button.button_up.connect(release)
	button.mouse_exited.connect(release)


static func reveal_overlay(
	panel: Control,
	origin_ratio: Vector2 = Vector2(0.5, 0.5),
	travel_y: float = DEFAULT_TRAVEL_Y,
	duration: float = OVERLAY_OPEN_DURATION,
	ui_style: Variant = null
) -> void:
	if not is_instance_valid(panel):
		return
	kill_tween(panel)
	_restore_overlay_position(panel)
	panel.visible = true
	_set_overlay_pivot(panel, origin_ratio)
	if should_reduce_motion(ui_style):
		_finish_reveal(panel)
		return
	var should_move_position := travel_y != 0.0 and not (panel.get_parent() is Container)
	var rest_position := panel.position
	panel.scale = Vector2.ONE * OVERLAY_START_SCALE
	panel.modulate.a = 0.0
	if should_move_position:
		panel.set_meta(REST_POSITION_META, rest_position)
		panel.position = rest_position + Vector2(0.0, travel_y)
	var tween := panel.create_tween().set_parallel(true)
	tween.set_trans(Tween.TRANS_QUART).set_ease(Tween.EASE_OUT)
	tween.tween_property(panel, "scale", Vector2.ONE, duration)
	tween.tween_property(panel, "modulate:a", 1.0, minf(duration, OVERLAY_FADE_DURATION))
	if should_move_position:
		tween.tween_property(panel, "position", rest_position, duration)
	tween.finished.connect(_finish_reveal.bind(panel), CONNECT_ONE_SHOT)
	panel.set_meta(TWEEN_META, tween)


static func dismiss_overlay(
	panel: Control,
	on_done: Callable = Callable(),
	origin_ratio: Vector2 = Vector2(0.5, 0.5),
	duration: float = OVERLAY_CLOSE_DURATION,
	ui_style: Variant = null
) -> void:
	if not is_instance_valid(panel):
		if on_done.is_valid():
			on_done.call()
		return
	kill_tween(panel)
	if should_reduce_motion(ui_style) or not panel.visible:
		_finish_dismiss(panel, on_done)
		return
	_set_overlay_pivot(panel, origin_ratio)
	var tween := panel.create_tween().set_parallel(true)
	tween.set_trans(Tween.TRANS_QUART).set_ease(Tween.EASE_OUT)
	tween.tween_property(panel, "scale", Vector2.ONE * OVERLAY_DISMISS_SCALE, duration)
	tween.tween_property(panel, "modulate:a", 0.0, duration)
	var rest_position: Variant = panel.get_meta(REST_POSITION_META, null)
	if rest_position is Vector2:
		tween.tween_property(panel, "position", rest_position, duration)
	tween.chain().tween_callback(_finish_dismiss.bind(panel, on_done))
	panel.set_meta(TWEEN_META, tween)


static func _sync_center_pivot(control: Control) -> void:
	if is_instance_valid(control):
		control.pivot_offset = control.size * 0.5


static func _animate_press(
	button: BaseButton,
	target_scale: float,
	duration: float,
	transition: Tween.TransitionType,
	ui_style_provider: Variant
) -> void:
	if not is_instance_valid(button):
		return
	kill_tween(button, PRESS_TWEEN_META)
	_sync_center_pivot(button)
	if should_reduce_motion(ui_style_provider) or (button.disabled and target_scale < 1.0):
		button.scale = Vector2.ONE
		return
	var tween := button.create_tween()
	tween.set_trans(transition).set_ease(Tween.EASE_OUT)
	tween.tween_property(button, "scale", Vector2.ONE * target_scale, duration)
	button.set_meta(PRESS_TWEEN_META, tween)


static func _set_overlay_pivot(panel: Control, origin_ratio: Vector2) -> void:
	var extent := panel.size.max(panel.get_combined_minimum_size())
	panel.pivot_offset = extent * origin_ratio


static func _restore_overlay_position(panel: Control) -> void:
	if not panel.has_meta(REST_POSITION_META):
		return
	var rest_position: Variant = panel.get_meta(REST_POSITION_META)
	panel.remove_meta(REST_POSITION_META)
	if rest_position is Vector2:
		panel.position = rest_position


static func _finish_reveal(panel: Control) -> void:
	if not is_instance_valid(panel):
		return
	_restore_overlay_position(panel)
	panel.scale = Vector2.ONE
	panel.modulate.a = 1.0
	if panel.has_meta(TWEEN_META):
		panel.remove_meta(TWEEN_META)


static func _finish_dismiss(panel: Control, on_done: Callable) -> void:
	if is_instance_valid(panel):
		_finish_reveal(panel)
		panel.visible = false
	if on_done.is_valid():
		on_done.call()
