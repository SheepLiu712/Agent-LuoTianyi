extends SceneTree

const ThemeTransition = preload("res://src/ui/theme_transition.gd")
const UiStyle = preload("res://src/application/ui_style.gd")
const ClientPreferences = preload("res://src/application/client_preferences.gd")
const Store = preload("res://src/storage/godot_settings_store.gd")

var failures: Array[String] = []


func _initialize() -> void:
	run.call_deferred()


func check(ok: bool, label: String) -> void:
	if not ok:
		failures.append(label)
		print("FAIL: ", label)


func _make_dummy_texture() -> ImageTexture:
	var img := Image.create(8, 8, false, Image.FORMAT_RGBA8)
	img.fill(Color(0.95, 0.97, 0.99, 1.0))
	return ImageTexture.create_from_image(img)


func _count_transition_layers(vp: Viewport) -> int:
	var count := 0
	for child in vp.get_children():
		if child is CanvasLayer and str(child.name).begins_with("ThemeTransitionLayer"):
			count += 1
	return count


func run() -> void:
	var store_path := "user://theme-transition-%s.cfg" % Time.get_ticks_usec()
	var store := Store.new(store_path)
	var prefs := ClientPreferences.new()
	prefs.configure(store)
	var style := UiStyle.new()
	style.configure(store)
	style.set_preferences(prefs)

	_check_max_radius()
	await _check_expand_and_shrink(style)
	await _check_interruption(style)
	await _check_reduced_motion(prefs, style)
	_check_uistyle_hooks_and_vsinger_accents(prefs, style)

	DirAccess.remove_absolute(store_path)
	print("Theme transition: ", "PASS" if failures.is_empty() else "FAIL: " + str(failures))
	quit(0 if failures.is_empty() else 1)


func _check_max_radius() -> void:
	var r1 := ThemeTransition.compute_max_radius(Vector2(1280.0, 800.0), Vector2.ZERO)
	check(is_equal_approx(r1, Vector2(1280.0, 800.0).length()), "max radius from top-left reaches bottom-right corner")
	var r2 := ThemeTransition.compute_max_radius(Vector2(1280.0, 800.0), Vector2(40.0, 600.0))
	check(is_equal_approx(r2, Vector2(1240.0, 600.0).length()), "max radius picks farthest corner distance")


func _check_expand_and_shrink(style: RefCounted) -> void:
	var vp := SubViewport.new()
	vp.size = Vector2i(800, 600)
	root.add_child(vp)
	await process_frame
	var tex := _make_dummy_texture()
	var origin := Vector2(100.0, 200.0)
	var max_r := ThemeTransition.compute_max_radius(Vector2(800.0, 600.0), origin)

	# Light -> Dark: circle expands outward (shrink_old == 0.0)
	var layer := ThemeTransition.play_with_snapshot(vp, tex, true, origin, style, 0.8)
	check(layer != null, "Light->Dark creates transition layer")
	if layer != null:
		var rect := layer.get_node("Snapshot") as TextureRect
		var mat := rect.material as ShaderMaterial
		check(is_equal_approx(float(mat.get_shader_parameter("shrink_old")), 0.0), "Light->Dark sets shrink_old = 0.0")
		check(float(mat.get_shader_parameter("radius")) < 0.0, "Light->Dark starts at negative feather radius")
		await create_timer(0.35).timeout
		if is_instance_valid(mat):
			var mid_r := float(mat.get_shader_parameter("radius"))
			check(mid_r > 0.0 and mid_r < max_r, "Light->Dark animates radius outward mid-flight (got %s / %s)" % [mid_r, max_r])
		await create_timer(0.65).timeout
	check(_count_transition_layers(vp) == 0, "Light->Dark cleans up transition layer after completion")

	# Dark -> Light: circle shrinks inward (shrink_old == 1.0)
	var shrink_layer := ThemeTransition.play_with_snapshot(vp, tex, false, origin, style, 0.14)
	check(shrink_layer != null, "Dark->Light creates transition layer")
	if shrink_layer != null:
		var srect := shrink_layer.get_node("Snapshot") as TextureRect
		var smat := srect.material as ShaderMaterial
		check(is_equal_approx(float(smat.get_shader_parameter("shrink_old")), 1.0), "Dark->Light sets shrink_old = 1.0")
		check(float(smat.get_shader_parameter("radius")) > max_r, "Dark->Light starts past max radius")
		await create_timer(0.20).timeout
	check(_count_transition_layers(vp) == 0, "Dark->Light cleans up transition layer after completion")

	vp.queue_free()
	await process_frame


func _check_interruption(style: RefCounted) -> void:
	var vp := SubViewport.new()
	vp.size = Vector2i(800, 600)
	root.add_child(vp)
	await process_frame
	var tex := _make_dummy_texture()

	ThemeTransition.play_with_snapshot(vp, tex, true, Vector2(50.0, 50.0), style, 0.25)
	await create_timer(0.04).timeout
	var second := ThemeTransition.play_with_snapshot(vp, tex, false, Vector2(50.0, 50.0), style, 0.12)
	await process_frame
	check(_count_transition_layers(vp) == 1, "mid-flight interruption replaces previous layer without duplicates")
	if second != null and is_instance_valid(second):
		var mat := (second.get_node("Snapshot") as TextureRect).material as ShaderMaterial
		check(is_equal_approx(float(mat.get_shader_parameter("shrink_old")), 1.0), "interruption adopts new transition direction")
	await create_timer(0.18).timeout
	check(_count_transition_layers(vp) == 0, "interrupted transition cleans up cleanly")

	vp.queue_free()
	await process_frame


func _check_reduced_motion(prefs: RefCounted, style: RefCounted) -> void:
	var vp := SubViewport.new()
	vp.size = Vector2i(800, 600)
	root.add_child(vp)
	await process_frame
	check(prefs.save_values({"reduced_motion": true}) == OK, "enable reduced motion")
	var layer := ThemeTransition.play_with_snapshot(vp, _make_dummy_texture(), true, Vector2(100.0, 100.0), style, 0.12)
	check(layer == null and _count_transition_layers(vp) == 0, "reduced motion skips transition overlay")
	check(prefs.save_values({"reduced_motion": false}) == OK, "restore reduced motion")
	vp.queue_free()
	await process_frame


func _check_uistyle_hooks_and_vsinger_accents(prefs: RefCounted, style: RefCounted) -> void:
	var vp := SubViewport.new()
	vp.size = Vector2i(640, 480)
	root.add_child(vp)
	var events: Array[String] = []
	var dark_payload := {}
	var theme_payload := {}
	style.before_dark_mode_changed.connect(func(to_dark: bool, origin_vp: Viewport, origin_pos: Vector2) -> void:
		events.append("before_dark")
		dark_payload["to_dark"] = to_dark
		dark_payload["vp"] = origin_vp
		dark_payload["pos"] = origin_pos
	)
	style.before_theme_transition.connect(func(expand_new: bool, origin_vp: Viewport, origin_pos: Vector2) -> void:
		events.append("before_theme")
		theme_payload["expand_new"] = expand_new
		theme_payload["vp"] = origin_vp
		theme_payload["pos"] = origin_pos
	)
	style.style_changed.connect(func() -> void:
		events.append("after")
	)

	style.set_transition_origin(vp, Vector2(42.0, 310.0))
	check(prefs.save_values({"theme_mode": "dark"}) == OK, "toggle theme_mode to dark")
	check(events == ["before_dark", "before_theme", "after"], "dark toggle emits pre-switch signals before style_changed")
	check(bool(dark_payload.get("to_dark", false)) == true, "before_dark_mode_changed reports to_dark = true")
	check(bool(theme_payload.get("expand_new", false)) == true, "Light->Dark sets expand_new = true")
	check(dark_payload.get("vp") == vp and dark_payload.get("pos") == Vector2(42.0, 310.0), "before_dark_mode_changed forwards exact origin")
	check(theme_payload.get("vp") == vp and theme_payload.get("pos") == Vector2(42.0, 310.0), "before_theme_transition forwards exact origin")

	events.clear()
	dark_payload.clear()
	theme_payload.clear()
	check(prefs.save_values({"chat_density": "compact"}) == OK, "change non-dark/non-accent preference")
	check(events == ["after"], "transition signals do not fire for unrelated preference changes")

	events.clear()
	dark_payload.clear()
	theme_payload.clear()
	check(prefs.save_values({"theme_mode": "light"}) == OK, "toggle theme_mode back to light")
	check(events == ["before_dark", "before_theme", "after"], "dark->light emits pre-switch signals")
	check(bool(dark_payload.get("to_dark", true)) == false, "before_dark_mode_changed reports to_dark = false")
	check(bool(theme_payload.get("expand_new", true)) == false, "Dark->Light sets expand_new = false (shrink)")
	check(dark_payload.get("vp") == null and dark_payload.get("pos") == Vector2(-1.0, -1.0), "unconsumed origin resets between switches")

	# Verify non-default font_family reuses exact same SystemFont instance across dark/light toggles
	check(prefs.save_values({"font_family": "yahei"}) == OK, "set non-default font_family to yahei")
	var font_before: Font = style._theme.default_font
	check(font_before is SystemFont, "yahei font_family creates a SystemFont")
	check(prefs.save_values({"theme_mode": "dark"}) == OK, "toggle dark mode with yahei font")
	check(style._theme.default_font == font_before, "dark toggle preserves SystemFont instance without recreating it")
	check(prefs.save_values({"theme_mode": "light"}) == OK, "toggle back to light mode with yahei font")
	check(style._theme.default_font == font_before, "light toggle preserves SystemFont instance without recreating it")
	check(prefs.save_values({"font_family": "default"}) == OK, "restore font_family to default")

	# Verify all 6 Vsinger official theme colors apply without triggering circular transition animation
	var vsinger_expected := {
		"aling": Color("ee0000"),
		"yanhe": Color("00ffcc"),
		"longya": Color("006666"),
		"moke": Color("0080ff"),
		"qingxian": Color("ffff00"),
		"tianyi": Color("66ccff"),
	}
	for preset_id in vsinger_expected:
		events.clear()
		theme_payload.clear()
		style.set_transition_origin(vp, Vector2(30.0, 280.0))
		check(prefs.save_values({"accent_preset": preset_id}) == OK, "switch accent_preset to " + preset_id)
		check(events == ["after"], "accent switch does not trigger transition animation: " + preset_id)
		check(style.accent_palette().accent.is_equal_approx(vsinger_expected[preset_id]), "accent palette matches official Vsinger hex: " + preset_id)

	vp.queue_free()
