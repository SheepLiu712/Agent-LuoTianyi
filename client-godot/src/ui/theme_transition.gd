extends RefCounted
## 主题切换的圆形揭示转场：保留切换前快照，在顶层 CanvasLayer 上展开或收拢。
## 全窗口主题转场保留 450ms，作为 UiMotion 普通交互 <300ms 预算的明确例外。

const UiMotion = preload("res://src/ui/ui_motion.gd")
const AppearanceTheme = preload("res://src/ui/appearance_theme.gd")
const REVEAL_SHADER := preload("res://assets/ui/theme_reveal.gdshader")
const DEFAULT_DURATION := AppearanceTheme.Config.transition_duration
const MIN_TRANSITION_DURATION := 0.01
const EDGE_FEATHER := 1.5
const LAYER_INDEX := 128
const META_KEY := &"_theme_transition"
const NO_ORIGIN := Vector2(-1.0, -1.0)
const HEADLESS_DISPLAY_SERVER := "headless"


static func compute_max_radius(vp_size: Vector2, origin: Vector2) -> float:
	var dx := maxf(origin.x, vp_size.x - origin.x)
	var dy := maxf(origin.y, vp_size.y - origin.y)
	return Vector2(dx, dy).length()


## ui_style 有意接受样式对象或惰性 Callable，与 UiMotion 的偏好读取接口一致。
static func begin_on_viewport(
	vp: Viewport,
	should_expand_new: bool,
	origin: Vector2 = NO_ORIGIN,
	ui_style: Variant = null,
	duration: float = DEFAULT_DURATION,
	on_complete: Callable = Callable()
) -> CanvasLayer:
	if not is_instance_valid(vp) or not vp.is_inside_tree():
		return null
	if DisplayServer.get_name() == HEADLESS_DISPLAY_SERVER:
		return null
	if UiMotion.should_reduce_motion(ui_style):
		cancel(vp)
		return null
	var snapshot := _capture_viewport(vp)
	if snapshot == null:
		cancel(vp)
		return null
	return play_with_snapshot(vp, snapshot, should_expand_new, origin, ui_style, duration, on_complete)


static func _capture_viewport(vp: Viewport) -> Texture2D:
	var viewport_texture := vp.get_texture()
	if viewport_texture == null or viewport_texture.get_width() <= 1 or viewport_texture.get_height() <= 1:
		return null
	var image := viewport_texture.get_image()
	if image == null or image.is_empty():
		return null
	return ImageTexture.create_from_image(image)


static func play_with_snapshot(
	vp: Viewport,
	snapshot: Texture2D,
	should_expand_new: bool,
	origin: Vector2 = NO_ORIGIN,
	ui_style: Variant = null,
	duration: float = DEFAULT_DURATION,
	on_complete: Callable = Callable()
) -> CanvasLayer:
	if not is_instance_valid(vp) or not vp.is_inside_tree():
		return null
	if snapshot == null:
		cancel(vp)
		return null
	if UiMotion.should_reduce_motion(ui_style):
		cancel(vp)
		return null
	var vp_size := vp.get_visible_rect().size
	if vp_size.x <= 1.0 or vp_size.y <= 1.0:
		cancel(vp)
		return null
	cancel(vp)
	var resolved_origin := vp_size * 0.5
	if origin.x >= 0.0 and origin.y >= 0.0:
		resolved_origin = origin.clamp(Vector2.ZERO, vp_size)
	var max_radius := compute_max_radius(vp_size, resolved_origin)
	var layer := CanvasLayer.new()
	layer.name = &"ThemeTransitionLayer"
	layer.layer = LAYER_INDEX
	var material := _create_material(vp_size, resolved_origin, should_expand_new)
	var start_radius := -EDGE_FEATHER if should_expand_new else max_radius + EDGE_FEATHER
	var end_radius := max_radius + EDGE_FEATHER if should_expand_new else -EDGE_FEATHER
	material.set_shader_parameter("radius", start_radius)
	var rect := TextureRect.new()
	rect.name = &"Snapshot"
	rect.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	rect.mouse_filter = Control.MOUSE_FILTER_IGNORE
	rect.expand_mode = TextureRect.EXPAND_IGNORE_SIZE
	rect.stretch_mode = TextureRect.STRETCH_SCALE
	rect.texture = snapshot
	rect.material = material
	layer.add_child(rect)
	vp.add_child(layer)
	var state: Dictionary = {"layer": layer, "tween": null, "on_complete": on_complete}
	vp.set_meta(META_KEY, state)
	var total_duration := maxf(duration, MIN_TRANSITION_DURATION)
	# 独立闭包让同一 SceneTree 中的多个窗口各有自己的待启动回调。
	var start_tween: Callable = func() -> void:
		if is_instance_valid(vp) and is_instance_valid(layer):
			_start_tween(vp, layer, material, start_radius, end_radius, total_duration)
	state["start_tween"] = start_tween
	vp.get_tree().process_frame.connect(start_tween, CONNECT_ONE_SHOT)
	return layer


static func cancel(vp: Viewport) -> void:
	if not is_instance_valid(vp) or not vp.has_meta(META_KEY):
		return
	var state: Variant = vp.get_meta(META_KEY)
	vp.remove_meta(META_KEY)
	if not state is Dictionary:
		return
	var start_tween: Variant = state.get("start_tween")
	var tree: SceneTree = vp.get_tree() if vp.is_inside_tree() else null
	if start_tween is Callable and tree != null and tree.process_frame.is_connected(start_tween):
		tree.process_frame.disconnect(start_tween)
	var tween: Variant = state.get("tween")
	if tween is Tween and tween.is_valid():
		tween.kill()
	var layer: Variant = state.get("layer")
	if layer is CanvasLayer and is_instance_valid(layer):
		var parent: Node = layer.get_parent()
		if parent != null:
			parent.remove_child(layer)
		layer.queue_free()
	var completion: Callable = state.get("on_complete", Callable())
	if completion.is_valid():
		completion.call()


static func _create_material(vp_size: Vector2, origin: Vector2, should_expand_new: bool) -> ShaderMaterial:
	var material := ShaderMaterial.new()
	material.shader = REVEAL_SHADER
	material.set_shader_parameter("origin", origin)
	material.set_shader_parameter("viewport_size", vp_size)
	material.set_shader_parameter("feather", EDGE_FEATHER)
	material.set_shader_parameter("shrink_old", 0.0 if should_expand_new else 1.0)
	return material


static func _is_current_layer(vp: Viewport, layer: CanvasLayer) -> bool:
	if not is_instance_valid(vp) or not is_instance_valid(layer) or not layer.is_inside_tree():
		return false
	var current: Variant = vp.get_meta(META_KEY, null)
	return current is Dictionary and current.get("layer") == layer


static func _start_tween(
	vp: Viewport, layer: CanvasLayer, material: ShaderMaterial, start_radius: float, end_radius: float, duration: float
) -> void:
	if not _is_current_layer(vp, layer):
		return
	var current: Dictionary = vp.get_meta(META_KEY)
	current.erase("start_tween")
	var tween := layer.create_tween()
	tween.set_trans(Tween.TRANS_CUBIC).set_ease(Tween.EASE_IN_OUT)
	tween.tween_method(_apply_radius.bind(material), start_radius, end_radius, duration)
	tween.finished.connect(_on_tween_finished.bind(vp, layer), CONNECT_ONE_SHOT)
	current["tween"] = tween


static func _apply_radius(radius: float, material: ShaderMaterial) -> void:
	if is_instance_valid(material):
		material.set_shader_parameter("radius", radius)


static func _on_tween_finished(vp: Viewport, layer: CanvasLayer) -> void:
	var completion := Callable()
	if _is_current_layer(vp, layer):
		var state: Dictionary = vp.get_meta(META_KEY)
		completion = state.get("on_complete", Callable())
		vp.remove_meta(META_KEY)
	if is_instance_valid(layer):
		layer.queue_free()
	if completion.is_valid():
		completion.call()
