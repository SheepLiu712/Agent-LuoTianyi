extends SceneTree
## 直接运行（无夹具服务）时用内存假传输；接入 run_feature_tests.py 时照常走真实 HTTP 夹具。
var failures: Array[String] = []
const CONTROLLER := preload("res://src/session/preferences_controller.gd")
const REQUEST := preload("res://src/network/json_request.gd")
const PAGE := preload("res://scenes/ui/settings/preferences_page.tscn")
var _logger = preload("res://tests/support/recording_logger.gd").new()

class StubHttp extends Node:
	var fixtures: Dictionary = {}
	var reads: Dictionary = {}
	var writes: Dictionary = {}

	func send(url: String, _method: int, data: Dictionary = {}, _headers: PackedStringArray = [], _expect_json: bool = true) -> Dictionary:
		var user := str(data.get("username",""))
		if url.ends_with("/preference/get"):
			reads[user] = int(reads.get(user,0)) + 1
			var read_fixture: Dictionary = fixtures.get(user,{})
			if bool(read_fixture.get("fail_load",false)):
				return {"ok":false,"code":"HTTP_ERROR","status":503,"data":{}}
			var list: Array = read_fixture.get("prefs",[])
			if list.is_empty():
				return {"ok":false,"code":"INVALID_RESPONSE","status":200,"data":{}}
			var index := mini(int(reads[user]) - 1, list.size() - 1)
			return {"ok":true,"code":"OK","status":200,"data":{"preferences":(list[index] as Dictionary).duplicate(true)}}
		if url.ends_with("/preference/overwrite"):
			var write_fixture: Dictionary = fixtures.get(user,{})
			if bool(write_fixture.get("fail_save",false)):
				return {"ok":false,"code":"HTTP_ERROR","status":503,"data":{}}
			writes[user] = (data.get("preferences",{}) as Dictionary).duplicate(true)
			return {"ok":true,"code":"OK","status":200,"data":{"status":"success"}}
		return {"ok":false,"code":"NETWORK_ERROR","status":0,"data":{}}

	func cancel() -> void:
		pass

func check(value: bool,text: String) -> void:
	if not value:
		failures.append(text)
		print("FAIL: ",text)

func _initialize() -> void:
	_run.call_deferred()

func _scope(user: String) -> Dictionary:
	var server := OS.get_environment("GODOT_TEST_SERVER")
	return {"server":server if not server.is_empty() else "http://127.0.0.1:1","username":user,"message_token":"message-test"}

func _http(fixtures: Dictionary) -> Node:
	if not OS.get_environment("GODOT_TEST_SERVER").is_empty():
		return REQUEST.new(15.0, 8 * 1024 * 1024, _logger)
	return _stub(fixtures)

func _stub(fixtures: Dictionary) -> StubHttp:
	var stub := StubHttp.new()
	stub.fixtures = fixtures
	return stub

func _chain_fixtures() -> Dictionary:
	return {
		"merge": {"prefs":[
			{"relationship":"知己","speaking_style":"","personality_traits":["真诚","安静"],"#sym:personality_text":"old ignored","custom_context":"original","unknown":"old"},
			{"relationship":"知己","speaking_style":"文静恬淡","personality_traits":["真诚","安静"],"#sym:personality_text":"old ignored","custom_context":"original","unknown":"new"},
		]},
		"legacy": {"prefs":[
			{"relationship":"知己","speaking_style":"","#sym:personality_text":"开朗，认真","custom_context":"original","unknown":"old"},
		]},
		"fail_load": {"fail_load":true},
		"fail_save": {"prefs":[
			{"relationship":"知己","speaking_style":"活泼可爱","custom_context":"original"},
		],"fail_save":true},
		"ui": {"prefs":[
			{"relationship":"朋友","speaking_style":"活泼可爱","custom_context":"original"},
		]},
	}

func _run() -> void:
	check(ResourceLoader.exists("res://src/session/preferences_controller.gd"),"preferences load and merge boundary exists")
	if not failures.is_empty():
		quit(1)
		return
	await _check_controller_chain()
	await _check_page_custom_values()
	await _check_page_defaults()
	await _check_settings_window()
	print("Preferences: ","PASS" if failures.is_empty() else "FAIL")
	quit(0 if failures.is_empty() else 1)

func _check_controller_chain() -> void:
	var controller = CONTROLLER.new(_http(_chain_fixtures()), _logger)
	root.add_child(controller)
	await controller.start(_scope("merge"))
	var state: Dictionary = controller.get_state()
	check(state.phase == "ready" and state.fields.personality_text == "真诚，安静","canonical personality wins over legacy field")
	var fields: Dictionary = state.fields.duplicate()
	fields.relationship = "朋友"
	fields.personality_text = "温柔,认真、活泼\n诚实， "
	controller.edit(fields)
	check(controller.get_state().dirty and controller.get_state().can_save,"editing loaded form enables save")
	await controller.save()
	state = controller.get_state()
	_check_merge_preserves_latest_unedited_fields(state)
	await controller.start(_scope("legacy"))
	check(controller.get_state().fields.personality_text == "开朗，认真","legacy trait field remains readable")
	await controller.start(_scope("fail_load"))
	controller.edit({"relationship":"家人"})
	await controller.save()
	check(not controller.get_state().can_save,"failed read cannot overwrite preferences")
	await controller.start(_scope("fail_save"))
	fields = controller.get_state().fields.duplicate()
	fields.custom_context = "retain draft"
	controller.edit(fields)
	await controller.save()
	check(controller.get_state().dirty and controller.get_state().fields.custom_context == "retain draft","write error preserves draft")
	controller.stop()
	check(not controller.get_state().dirty and controller.get_state().phase == "idle","logout clears draft and state")
	controller.queue_free()
	await process_frame

func _check_merge_preserves_latest_unedited_fields(state: Variant) -> void:
	check(state.code == "OK" and not state.dirty and state.fields.speaking_style == "文静恬淡","merge preserves latest unedited fields")

## 服务端已存的自定义关系与风格要原样回显、可继续编辑，并可再次保存。
func _check_page_custom_values() -> void:
	var stub := _stub({"page_custom":{"prefs":[
		{"relationship":"恋人","speaking_style":"元气满满","custom_context":"original","unknown":"keep"},
	]}})
	var controller = CONTROLLER.new(stub, _logger)
	var page = PAGE.instantiate()
	page.setup(controller)
	root.add_child(page)
	await controller.start(_scope("page_custom"))
	var relationship: LineEdit = page.get_node("%RelationshipField")
	var style: LineEdit = page.get_node("%SpeakingStyleField")
	check(relationship.text == "恋人","existing custom relationship is shown")
	check(style.text == "元气满满","existing custom speaking style is shown")
	check(page.get_node("%RelationshipPresets").get_selected_id() == "","custom relationship clears the preset selection")
	check(page.get_node("%SpeakingStylePresets").get_selected_id() == "","custom speaking style clears the preset selection")
	check(relationship.editable and style.editable,"custom values stay editable")
	check(not controller.get_state().dirty,"showing custom values keeps the draft clean")
	page.get_node("%RelationshipPresets").activated.emit("confidant")
	check(relationship.text == "知己" and controller.get_state().fields.relationship == "知己","relationship preset fills the input and the draft")
	page.get_node("%SpeakingStylePresets").activated.emit("gentle")
	check(style.text == "温柔可人" and controller.get_state().fields.speaking_style == "温柔可人","speaking style preset fills the input and the draft")
	relationship.text = "青梅竹马"
	relationship.text_changed.emit(relationship.text)
	style.text = "古灵精怪"
	style.text_changed.emit(style.text)
	check(controller.get_state().fields.relationship == "青梅竹马" and controller.get_state().fields.speaking_style == "古灵精怪","typed custom values reach the controller")
	await controller.save()
	var saved: Dictionary = stub.writes.get("page_custom",{})
	check(saved.get("relationship") == "青梅竹马","custom relationship is saved verbatim")
	check(saved.get("speaking_style") == "古灵精怪","custom speaking style is saved verbatim")
	check(saved.get("unknown") == "keep","unknown fields survive a custom save")
	page.queue_free()
	await process_frame

## 默认的「朋友」「活泼可爱」仍按既有规则保存为空串。
func _check_page_defaults() -> void:
	var stub := _stub({"page_defaults":{"prefs":[
		{"relationship":"","speaking_style":"","custom_context":"original","unknown":"keep"},
	]}})
	var controller = CONTROLLER.new(stub, _logger)
	var page = PAGE.instantiate()
	page.setup(controller)
	root.add_child(page)
	await controller.start(_scope("page_defaults"))
	var relationship: LineEdit = page.get_node("%RelationshipField")
	var style: LineEdit = page.get_node("%SpeakingStyleField")
	check(relationship.text == "朋友" and style.text == "活泼可爱","default relationship and style stay visible as presets")
	var context_field = page.get_node("%CustomContextField")
	context_field.text = "新的背景"
	context_field.text_changed.emit()
	await controller.save()
	var saved: Dictionary = stub.writes.get("page_defaults",{})
	check(saved.get("relationship") == "","default relationship saves as an empty string")
	check(saved.get("speaking_style") == "","default speaking style saves as an empty string")
	check(saved.get("custom_context") == "新的背景","edited context is saved")
	check(saved.get("unknown") == "keep","unknown fields survive a default save")
	page.queue_free()
	await process_frame

func _check_settings_window() -> void:
	check(ResourceLoader.exists("res://scenes/ui/windows/settings_window.tscn"),"preference window exposes draft protection")
	if not ResourceLoader.exists("res://scenes/ui/windows/settings_window.tscn"):
		return
	var window_controller = CONTROLLER.new(_http(_chain_fixtures()), _logger)
	var window = load("res://scenes/ui/windows/settings_window.tscn").instantiate()
	window.setup(window_controller,null)
	root.add_child(window)
	await window_controller.start(_scope("ui"))
	window_controller.edit({"custom_context":"window draft"})
	window.open()
	window.close_requested.emit()
	var dialogs: Array = window.find_children("*Dialog","Window",true,false).filter(func(n): return n.visible)
	_check_dirty_window_asks_before_closing(dialogs)
	if not dialogs.is_empty():
		dialogs[0].canceled.emit()
		_check_cancel_keeps_window_draft(window, window_controller)
	window.queue_free()
	await process_frame

func _check_cancel_keeps_window_draft(window: Variant, window_controller: Variant) -> void:
	check(is_instance_valid(window) and window_controller.get_state().dirty,"cancel keeps window draft")

func _check_dirty_window_asks_before_closing(dialogs: Variant) -> void:
	check(not dialogs.is_empty() and dialogs[0].visible,"dirty window asks before closing")
