extends SceneTree
const Document = preload("res://src/domain/agreement_document.gd")
const Renderer = preload("res://src/ui/agreement_renderer.gd")
const Api = preload("res://src/network/agreement_api.gd")
const Dialog = preload("res://scenes/ui/windows/agreement_dialog.tscn")
var failures: Array[String] = []

func check(value: bool, description: String) -> void:
	if not value:
		failures.append(description)
		print("FAIL: ", description)

func _initialize() -> void:
	call_deferred("run")

func sample() -> Dictionary:
	return {"version":"v1", "title":"用户协议", "format":"agreement.richtext.v1", "blocks":[
		{"runs":[{"text":"正文  A\n", "bold":true}, {"text":"\n[url=x]原文[/url] <b>不是 HTML</b>"}]}]}

func run() -> void:
	_validate_contract()
	await _render_contract()
	await _http_contract()
	await _readonly_retry()
	await _close_during_load()
	await _settings_entry()
	print("Agreement document: ", "PASS" if failures.is_empty() else "FAIL")
	quit(0 if failures.is_empty() else 1)

func _validate_contract() -> void:
	var normalized := Document.validate(sample())
	check(normalized.blocks[0].font_size == 16 and normalized.blocks[0].align == "justify", "block defaults match Python")
	check(normalized.blocks[0].runs[1].bold == false, "run defaults match Python")
	for value in [null, [], {}, {"format":"html"}]:
		check(Document.validate(value).is_empty(), "invalid document shape rejected")
	for field in ["format", "version", "title"]:
		var bad := sample()
		bad[field] = ""
		check(Document.validate(bad).is_empty(), "missing identity rejected: " + field)
	_validate_blocks()

func _validate_blocks() -> void:
	for block in [{"runs":[]}, {"font_size":true, "runs":[{"text":"a"}]}, {"font_size":11, "runs":[{"text":"a"}]},
		{"font_size":33,"runs":[{"text":"a"}]}, {"font_size":16.5,"runs":[{"text":"a"}]},
		{"align":"left", "runs":[{"text":"a"}]}, {"runs":[{"text":" "}]},
		{"runs":[{"text":"a", "bold":1}]}, {"runs":[{"text":"a", "url":"x"}]}]:
		var bad := sample()
		bad.blocks = [block]
		check(Document.validate(bad).is_empty(), "invalid block/run rejected")
	var extra := sample()
	extra.html = "unsafe"
	check(Document.validate(extra).is_empty(), "closed top-level schema rejects extra keys")

func _render_contract() -> void:
	var view := RichTextLabel.new()
	root.add_child(view)
	view.size = Vector2(280, 240)
	Renderer.render(view, Document.validate(sample()))
	await process_frame
	var text := view.get_parsed_text()
	check(text.contains("正文  A"), "consecutive spaces preserved")
	check(text.contains("[url=x]原文[/url] <b>不是 HTML</b>"), "markup is literal, not executable")
	var lines := Renderer.split_lines(Document.validate(sample()).blocks[0].runs)
	check(lines.size() == 3 and lines[1].is_empty(), "explicit newlines and blank lines preserved across runs")
	check(lines[0][0].bold, "split explicit lines preserves bold runs")
	var short_line := sample()
	short_line.blocks = [{"runs":[{"text":"正文  字间"}]}]
	Renderer.render(view, Document.validate(short_line))
	await process_frame
	check(view.get_content_width() < 200, "single/last explicit line remains natural width instead of stretched justification")
	view.queue_free()

func _http_contract() -> void:
	var api := Api.new(15.0, preload("res://tests/support/recording_logger.gd").new())
	root.add_child(api)
	var server := OS.get_environment("GODOT_TEST_SERVER")
	var response := await api.fetch_document(server)
	check(response.ok and response.data.format == Document.FORMAT, "GET agreement validates real fixture document")
	response = await api.fetch_document(server + "/document-invalid")
	check(not response.ok, "malformed HTTP document rejected")
	for prefix in ["/policy-fail", "/policy-invalid"]:
		response = await api.fetch_policy(server + prefix)
		check(not response.ok, "failed or nonboolean policy never guessed off")
	api.queue_free()

func _readonly_retry() -> void:
	var api := Api.new(15.0, preload("res://tests/support/recording_logger.gd").new())
	root.add_child(api)
	var dialog := Dialog.instantiate()
	var server := OS.get_environment("GODOT_TEST_SERVER") + "/document-once"
	dialog.setup(func(): return await api.fetch_document(server))
	root.add_child(dialog)
	dialog.open()
	check(await until(func(): return dialog.gate.status == "load_failed"), "read-only failed load settles")
	check(dialog.get_node("%Retry").visible and dialog.get_node("%Notice").text.contains("失败"), "failure explains retry action")
	check(not dialog.get_node("%Confirm").visible, "read-only dialog never exposes signing action")
	dialog.get_node("%Retry").pressed.emit()
	check(await until(func(): return not dialog.version.is_empty()), "retry loads current body")
	var bar: VScrollBar = dialog.get_node("%Body").get_v_scroll_bar()
	check(bar.max_value > bar.page, "long agreement is scrollable")
	await _capture_dialog(dialog, "agreement-readonly")
	var closed: Array = []
	dialog.closed.connect(func(accepted): closed.append(accepted))
	dialog.request_close()
	check(closed == [false], "read-only close never reports acceptance")
	dialog.queue_free()
	api.queue_free()
	await process_frame

func _close_during_load() -> void:
	var api := Api.new(15.0, preload("res://tests/support/recording_logger.gd").new())
	root.add_child(api)
	var dialog := Dialog.instantiate()
	var server := OS.get_environment("GODOT_TEST_SERVER") + "/slow-agreement"
	dialog.setup(func(): return await api.fetch_document(server))
	root.add_child(dialog)
	dialog.open()
	dialog.request_close()
	await create_timer(0.7).timeout
	check(not dialog.visible and dialog.version.is_empty(), "late read-only response cannot reopen or populate closed dialog")
	dialog.queue_free()
	api.queue_free()
	await process_frame

func _settings_entry() -> void:
	var server := OS.get_environment("GODOT_TEST_SERVER")
	var logger = preload("res://tests/support/recording_logger.gd").new()
	var session = preload("res://src/session/account_session.gd").new(
		preload("res://src/network/account_api.gd").new(ClassDB.instantiate("WindowsSecurity"), 15.0, logger),
		preload("res://src/storage/godot_storage_service.gd").new("user://readonly-settings/account.cfg"), logger)
	root.add_child(session)
	await session.perform("login", server, {"username":"test", "password":"synthetic-password"})
	var original: Dictionary = session.get_session()
	var api := Api.new(15.0, logger)
	root.add_child(api)
	var settings := preload("res://scenes/ui/windows/settings_window.tscn").instantiate()
	settings.setup(null, null)
	settings.set_agreement_loader(func(): return await api.fetch_document(server))
	root.add_child(settings)
	settings.popup_centered()
	settings.get_node("%UserAgreement").pressed.emit()
	var dialog: Window = settings.find_child("AgreementDialog", true, false)
	check(dialog != null, "settings user-agreement action opens read-only window")
	if dialog != null:
		check(await until(func(): return not dialog.version.is_empty()), "settings action loads current agreement")
		dialog.request_close()
		check(session.get_session() == original, "read-only close preserves signed-in chat identity and tokens")
	settings.queue_free()
	session.queue_free()
	api.queue_free()
	await process_frame

func _capture_dialog(dialog: Window, label: String) -> void:
	if DisplayServer.get_name() == "headless": return
	DirAccess.make_dir_recursive_absolute("res://artifacts/stage1-accounts")
	await create_timer(0.1).timeout
	await RenderingServer.frame_post_draw
	check(dialog.get_texture().get_image().save_png("res://artifacts/stage1-accounts/" + label + ".png") == OK, "native agreement rendering screenshot")

func until(predicate: Callable) -> bool:
	var deadline := Time.get_ticks_msec() + 4000
	while not predicate.call() and Time.get_ticks_msec() < deadline:
		await process_frame
	return predicate.call()
