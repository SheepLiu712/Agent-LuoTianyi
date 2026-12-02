extends RefCounted
## Telegram-style circular viewport transition for theme switches.
## Captures the pre-switch viewport texture, places it on a top CanvasLayer,
## and animates a circular mask (expanding outward when expand_new is true,
## e.g. Light->Dark or Accent Color change; shrinking inward when false, e.g. Dark->Light).

const UiMotion = preload("res://src/ui/ui_motion.gd")
const REVEAL_SHADER := preload("res://assets/ui/theme_reveal.gdshader")

const DEFAULT_DURATION := 0.45
const EDGE_FEATHER := 1.5
const LAYER_INDEX := 128
const META_KEY := &"_theme_transition"


static func compute_max_radius(vp_size: Vector2, origin: Vector2) -> float:
	var dx := maxf(origin.x, vp_size.x - origin.x)
	var dy := maxf(origin.y, vp_size.y - origin.y)
	return Vector2(dx, dy).length()


static func begin_on_viewport(
	vp: Viewport,
	expand_new: bool,
	origin: Vector2 = Vector2(-1.0, -1.0),
	ui_style: Variant = null,
	duration: float = DEFAULT_DURATION
) -> CanvasLayer:
	if vp == null or not vp.is_inside_tree():
		return null
	if DisplayServer.get_name() == "headless":
		return null
	if UiMotion.should_reduce_motion(ui_style):
		cancel(vp)
		return null
	var tex := vp.get_texture()
	if tex == null:
		return null
	var tex_size := Vector2i(tex.get_size())
	if tex_size.x <= 1 or tex_size.y <= 1:
		tex_size = Vector2i(vp.get_visible_rect().size)
	if tex_size.x <= 1 or tex_size.y <= 1:
		return null

	var snapshot_vp := SubViewport.new()
	snapshot_vp.name = &"ThemeSnapshotViewport"
	snapshot_vp.size = tex_size
	snapshot_vp.disable_3d = true
	snapshot_vp.transparent_bg = false
	snapshot_vp.gui_disable_input = true
	snapshot_vp.render_target_clear_mode = SubViewport.CLEAR_MODE_ONCE
	snapshot_vp.render_target_update_mode = SubViewport.UPDATE_ONCE

	var copy_rect := TextureRect.new()
	copy_rect.name = &"SourceCopy"
	copy_rect.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	copy_rect.mouse_filter = Control.MOUSE_FILTER_IGNORE
	copy_rect.expand_mode = TextureRect.EXPAND_IGNORE_SIZE
	copy_rect.stretch_mode = TextureRect.STRETCH_SCALE
	copy_rect.texture = tex
	snapshot_vp.add_child(copy_rect)

	var layer := play_with_snapshot(vp, snapshot_vp.get_texture(), expand_new, origin, ui_style, duration)
	if layer == null:
		snapshot_vp.queue_free()
		return null
	layer.add_child(snapshot_vp)
	return layer


static func play_with_snapshot(
	vp: Viewport,
	snapshot: Texture2D,
	expand_new: bool,
	origin: Vector2 = Vector2(-1.0, -1.0),
	ui_style: Variant = null,
	duration: float = DEFAULT_DURATION
) -> CanvasLayer:
	if vp == null or snapshot == null or not vp.is_inside_tree():
		return null
	if UiMotion.should_reduce_motion(ui_style):
		cancel(vp)
		return null
	var vp_size := vp.get_visible_rect().size
	if vp_size.x <= 1.0 or vp_size.y <= 1.0:
		return null
	cancel(vp)

	var resolved_origin := vp_size * 0.5
	if origin.x >= 0.0 and origin.y >= 0.0:
		resolved_origin = Vector2(clampf(origin.x, 0.0, vp_size.x), clampf(origin.y, 0.0, vp_size.y))
	var max_radius := compute_max_radius(vp_size, resolved_origin)

	var layer := CanvasLayer.new()
	layer.name = &"ThemeTransitionLayer"
	layer.layer = LAYER_INDEX

	var mat := ShaderMaterial.new()
	mat.shader = REVEAL_SHADER
	mat.set_shader_parameter("origin", resolved_origin)
	mat.set_shader_parameter("viewport_size", vp_size)
	mat.set_shader_parameter("feather", EDGE_FEATHER)
	mat.set_shader_parameter("shrink_old", 0.0 if expand_new else 1.0)

	var start_r := -EDGE_FEATHER if expand_new else max_radius + EDGE_FEATHER
	var end_r := max_radius + EDGE_FEATHER if expand_new else -EDGE_FEATHER
	mat.set_shader_parameter("radius", start_r)

	var rect := TextureRect.new()
	rect.name = &"Snapshot"
	rect.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	rect.mouse_filter = Control.MOUSE_FILTER_IGNORE
	rect.expand_mode = TextureRect.EXPAND_IGNORE_SIZE
	rect.stretch_mode = TextureRect.STRETCH_SCALE
	rect.texture = snapshot
	rect.material = mat
	layer.add_child(rect)
	vp.add_child(layer)

	var state := {"layer": layer, "tween": null}
	vp.set_meta(META_KEY, state)

	var tree := vp.get_tree()
	if tree == null:
		return layer
	var total_duration := maxf(duration, 0.01)
	tree.process_frame.connect(func() -> void:
		if not is_instance_valid(vp) or not is_instance_valid(layer) or not layer.is_inside_tree():
			return
		if not vp.has_meta(META_KEY):
			return
		var current: Variant = vp.get_meta(META_KEY)
		if not (current is Dictionary and current.get("layer") == layer):
			return
		var tween := layer.create_tween()
		tween.set_trans(Tween.TRANS_CUBIC).set_ease(Tween.EASE_IN_OUT)
		tween.tween_method(func(r: float) -> void:
			if is_instance_valid(mat):
				mat.set_shader_parameter("radius", r),
			start_r, end_r, total_duration
		)
		tween.finished.connect(func() -> void:
			if is_instance_valid(vp) and vp.has_meta(META_KEY):
				var active: Variant = vp.get_meta(META_KEY)
				if active is Dictionary and active.get("layer") == layer:
					vp.remove_meta(META_KEY)
			if is_instance_valid(layer):
				layer.queue_free()
		)
		current["tween"] = tween,
		CONNECT_ONE_SHOT
	)
	return layer


static func cancel(vp: Viewport) -> void:
	if vp == null or not vp.has_meta(META_KEY):
		return
	var state: Variant = vp.get_meta(META_KEY)
	vp.remove_meta(META_KEY)
	if state is Dictionary:
		var tw: Variant = state.get("tween")
		if tw is Tween and tw.is_valid():
			tw.kill()
		var layer: Variant = state.get("layer")
		if is_instance_valid(layer):
			var parent: Node = layer.get_parent()
			if parent != null:
				parent.remove_child(layer)
			layer.queue_free()
