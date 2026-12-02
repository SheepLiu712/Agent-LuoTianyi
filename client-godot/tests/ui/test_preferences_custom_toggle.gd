extends SceneTree

const PAGE_SCENE := preload("res://scenes/ui/settings/preferences_page.tscn")

var failures: Array[String] = []


class MockPreferencesController extends Node:
	signal changed(state: Dictionary)
	var _baseline: Dictionary = {}
	var _state := {"phase": "loading", "fields": {}, "dirty": false, "can_save": false, "code": ""}

	func push_state(phase: String, fields: Dictionary, code: String = "OK") -> void:
		_baseline = fields.duplicate(true)
		_state = {
			"phase": phase,
			"fields": fields.duplicate(true),
			"dirty": false,
			"can_save": false,
			"code": code,
		}
		changed.emit(get_state())

	func edit(fields: Dictionary) -> void:
		if _state.phase != "ready":
			return
		for key in ["relationship", "speaking_style", "personality_text", "custom_context"]:
			if fields.get(key) is String:
				_state.fields[key] = fields[key]
		_state.dirty = _state.fields != _baseline
		_state.can_save = _state.dirty
		changed.emit(get_state())

	func discard() -> void:
		if _state.phase != "ready":
			return
		_state.fields = _baseline.duplicate(true)
		_state.dirty = false
		_state.can_save = false
		changed.emit(get_state())

	func reload() -> void:
		pass

	func get_state() -> Dictionary:
		return _state.duplicate(true)


func _initialize() -> void:
	run.call_deferred()


func check(ok: bool, label: String) -> void:
	if not ok:
		failures.append(label)
		print("FAIL: ", label)


func run() -> void:
	await _check_preset_initial_state_and_non_ready_phases()
	await _check_custom_initial_state_and_toggle_flows()
	print("Preferences custom toggle: ", "PASS" if failures.is_empty() else "FAIL: " + str(failures))
	quit(0 if failures.is_empty() else 1)


func _mount_page(initial_phase: String, initial_fields: Dictionary) -> Dictionary:
	var ctrl := MockPreferencesController.new()
	ctrl.push_state(initial_phase, initial_fields)
	var page := PAGE_SCENE.instantiate()
	page.setup(ctrl)
	root.add_child(page)
	await process_frame
	return {"page": page, "ctrl": ctrl}


func _unmount_page(ctx: Dictionary) -> void:
	var page: Node = ctx.page
	if is_instance_valid(page):
		page.queue_free()
	await process_frame


func _check_preset_initial_state_and_non_ready_phases() -> void:
	var ctx := await _mount_page("loading", {})
	var page: Control = ctx.page
	var ctrl: MockPreferencesController = ctx.ctrl

	var rel_toggle: BaseButton = page.get_node("%RelationshipCustomToggle")
	var rel_presets: Button = page.get_node("%RelationshipPresets")
	var rel_field: LineEdit = page.get_node("%RelationshipField")
	var style_toggle: BaseButton = page.get_node("%SpeakingStyleCustomToggle")
	var style_presets: Button = page.get_node("%SpeakingStylePresets")
	var style_field: LineEdit = page.get_node("%SpeakingStyleField")

	# Non-ready phase: loading
	check(rel_toggle.disabled and style_toggle.disabled, "loading disables both custom toggles")
	check(rel_presets.disabled and style_presets.disabled, "loading disables both preset dropdowns")
	check(not rel_field.editable and not style_field.editable, "loading keeps custom LineEdits non-editable")

	# Ready phase with preset values
	ctrl.push_state("ready", {
		"relationship": "朋友",
		"speaking_style": "活泼可爱",
		"personality_text": "",
		"custom_context": "",
	})
	await process_frame
	check(not rel_toggle.button_pressed and not style_toggle.button_pressed, "preset server values start with both toggles OFF")
	check(rel_presets.visible and not rel_presets.disabled, "relationship dropdown is visible and enabled by default")
	check(style_presets.visible and not style_presets.disabled, "speaking style dropdown is visible and enabled by default")
	check(not rel_field.visible and not style_field.visible, "custom LineEdits stay hidden when toggles are OFF")
	check(rel_presets.get_selected_id() == "friend" and style_presets.get_selected_id() == "lively", "preset dropdowns select matching IDs")

	# Error & saving phases disable controls
	ctrl.push_state("error", ctrl.get_state().fields, "NETWORK_ERROR")
	await process_frame
	check(rel_toggle.disabled and style_toggle.disabled and rel_presets.disabled and style_presets.disabled, "error phase disables toggles and dropdowns")

	ctrl.push_state("saving", ctrl.get_state().fields, "")
	await process_frame
	check(rel_toggle.disabled and style_toggle.disabled and rel_presets.disabled and style_presets.disabled, "saving phase disables toggles and dropdowns")
	check(not rel_field.editable and not style_field.editable, "saving phase disables LineEdit editing")

	await _unmount_page(ctx)


func _check_custom_initial_state_and_toggle_flows() -> void:
	var ctx := await _mount_page("ready", {
		"relationship": "青梅竹马",
		"speaking_style": "活泼可爱",
		"personality_text": "",
		"custom_context": "",
	})
	var page: Control = ctx.page
	var ctrl: MockPreferencesController = ctx.ctrl

	var rel_toggle: BaseButton = page.get_node("%RelationshipCustomToggle")
	var rel_presets: Button = page.get_node("%RelationshipPresets")
	var rel_field: LineEdit = page.get_node("%RelationshipField")
	var style_toggle: BaseButton = page.get_node("%SpeakingStyleCustomToggle")
	var style_presets: Button = page.get_node("%SpeakingStylePresets")
	var style_field: LineEdit = page.get_node("%SpeakingStyleField")

	# Custom initial state for relationship, preset for speaking_style
	check(rel_toggle.button_pressed, "custom server relationship starts with toggle ON")
	check(rel_field.visible and rel_field.editable and rel_field.text == "青梅竹马", "custom server relationship shows editable LineEdit with server text")
	check(not rel_presets.visible, "custom server relationship hides preset dropdown")
	check(not style_toggle.button_pressed and style_presets.visible and not style_field.visible, "preset speaking style starts with toggle OFF and dropdown visible")

	# Toggle speaking_style custom ON and enter custom text
	style_toggle.button_pressed = true
	await process_frame
	check(not style_presets.visible and style_field.visible, "toggling custom ON hides dropdown and shows LineEdit")
	style_field.text = "元气满满"
	style_field.text_changed.emit("元气满满")
	await process_frame
	check(ctrl.get_state().dirty and ctrl.get_state().fields.speaking_style == "元气满满", "typing custom text updates controller draft")
	check(style_toggle.button_pressed, "typing custom text keeps toggle ON")

	# Toggle relationship custom OFF while holding custom text ("青梅竹马") -> falls back to default preset ("朋友")
	rel_toggle.button_pressed = false
	await process_frame
	check(not rel_field.visible and rel_presets.visible, "toggling relationship custom OFF hides LineEdit and shows dropdown")
	check(rel_field.text == "朋友" and ctrl.get_state().fields.relationship == "朋友", "toggling OFF from custom text resets to default preset")
	check(rel_presets.get_selected_id() == "friend", "fallback updates relationship dropdown selection to friend")

	# Select a preset ("知己"), toggle custom ON, then toggle OFF without editing -> keeps "知己"
	rel_presets.activated.emit("confidant")
	await process_frame
	check(rel_field.text == "知己" and ctrl.get_state().fields.relationship == "知己", "selecting preset updates value")
	rel_toggle.button_pressed = true
	await process_frame
	check(rel_field.visible and rel_field.text == "知己", "toggling ON preserves preset text in LineEdit for tweaking")
	rel_toggle.button_pressed = false
	await process_frame
	check(not rel_field.visible and rel_presets.visible, "toggling OFF hides LineEdit again")
	check(rel_field.text == "知己" and rel_presets.get_selected_id() == "confidant", "toggling OFF with matching preset keeps confidant selected")

	await _unmount_page(ctx)
