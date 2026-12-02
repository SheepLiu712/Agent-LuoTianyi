extends SceneTree
const Gate = preload("res://src/domain/signing_gate.gd")
const Dialog = preload("res://scenes/ui/windows/agreement_dialog.tscn")
const Api = preload("res://src/network/account_api.gd")
const Session = preload("res://src/session/account_session.gd")
const Storage = preload("res://src/storage/godot_storage_service.gd")
var failures: Array[String] = []

func check(value: bool, description: String) -> void:
	if not value:
		failures.append(description)
		print("FAIL: ", description)

func _initialize() -> void:
	call_deferred("run")

func run() -> void:
	_gate_reading()
	_gate_foreground()
	await _dialog_submission()
	await _existing_login("login", "gate-password")
	await _existing_login("auto_login", "gate-token")
	await _existing_version_change()
	await _saved_gate_token()
	print("Agreement signing: ", "PASS" if failures.is_empty() else "FAIL")
	quit(0 if failures.is_empty() else 1)

func _gate_reading() -> void:
	var fresh := Gate.new()
	check(fresh.confirm_text() == "我已阅读并同意用户协议" and fresh.hint_text().is_empty(), "loading state uses neutral copy without countdown or bottom hint")
	fresh.mark_load_failed()
	check(fresh.confirm_text() == "我已阅读并同意用户协议" and fresh.hint_text().is_empty(), "load failure uses neutral copy without bottom hint")
	var gate := Gate.new()
	gate.resume(0.0)
	gate.tick(20.0)
	gate.observe_scroll(100.0, 100.0)
	check(gate.elapsed == 0.0 and not gate.reached_bottom, "loading never earns reading conditions")
	gate.mark_loaded()
	gate.resume(20.0)
	gate.tick(24.9)
	gate.observe_scroll(100.0, 100.0)
	check(not gate.can_confirm(), "bottom alone before five seconds cannot confirm")
	gate.tick(25.0)
	check(gate.can_confirm(), "five foreground seconds and bottom enable confirmation")
	check(gate.begin_submit() and not gate.begin_submit(), "submit begins only once")
	check(not gate.can_confirm() and gate.status == "submitting", "submitting disables confirmation")
	gate.end_submit()
	check(gate.can_confirm(), "failed submission preserves reading conditions")
	gate.begin_loading()
	check(gate.elapsed == 0.0 and not gate.reached_bottom, "new version/reopen resets both conditions")

func _gate_foreground() -> void:
	var gate := Gate.new()
	gate.mark_loaded()
	gate.resume(10.0)
	gate.tick(12.0)
	gate.pause()
	gate.tick(100.0)
	gate.resume(200.0)
	gate.tick(202.0)
	check(gate.elapsed == 4.0, "background and lost focus intervals are excluded")
	gate.tick(203.0)
	check(not gate.can_confirm(), "five seconds without bottom cannot confirm")
	gate.observe_scroll(0.0, 0.0)
	check(gate.can_confirm(), "one-screen document counts as bottom only after loading")
	gate.observe_scroll(0.0, 500.0)
	check(gate.reached_bottom, "bottom condition remains latched within one reading")

func _dialog_submission() -> void:
	var document := {"version":"v1", "title":"用户协议", "format":"agreement.richtext.v1",
		"blocks":[{"runs":[{"text":"短正文", "bold":true}]}]}
	var dialog := Dialog.instantiate()
	dialog.setup(func(): return {"ok":true, "data":document}, true)
	root.add_child(dialog)
	dialog.open()
	await process_frame
	await process_frame
	await process_frame
	dialog._application_active = true
	check(dialog._foreground(), "visible active dialog counts as foreground without relying on child-window focus")
	dialog.gate.pause()
	dialog.gate.resume(0.0)
	dialog.gate.tick(5.0)
	dialog.gate.observe_scroll(0, 0)
	var submits: Array = []
	dialog.submit_requested.connect(func(version): submits.append(version))
	dialog.get_node("%Confirm").pressed.emit()
	check(submits == ["v1"], "dialog emits exact rendered version on explicit confirmation")
	dialog.request_close()
	dialog.close_requested.emit()
	check(dialog.visible and dialog.get_node("%Close").disabled, "close/button/titlebar cannot pretend cancellation during submit")
	dialog.finish_submit(false, "网络失败")
	check(dialog.visible and not dialog.get_node("%Close").disabled, "failure restores real close action")
	dialog.reload_document("协议已更新")
	check(dialog.gate.elapsed == 0.0 and not dialog.gate.can_confirm(), "version reload resets reading requirements")
	dialog.request_close()
	dialog.queue_free()
	await process_frame

func _new_session(label: String) -> Node:
	var path := "user://signing-%s-%s/account.cfg" % [label, Time.get_ticks_usec()]
	var logger = preload("res://tests/support/recording_logger.gd").new()
	var session := Session.new(Api.new(ClassDB.instantiate("WindowsSecurity"), 15.0, logger), Storage.new(path), logger)
	root.add_child(session)
	return session

func _existing_login(operation: String, username: String) -> void:
	var session := _new_session(username)
	var server := OS.get_environment("GODOT_TEST_SERVER") + "/terms-login"
	var fields := {"username":username, "password":"synthetic-password"} if operation == "login" else {"username":username, "token":"login-test"}
	var response: Dictionary = await session.perform(operation, server, fields)
	check(response.code == "AGREEMENT_REQUIRED" and session.get_session().is_empty(), "unsigned existing user remains signed out: " + operation)
	response = await session.complete_agreement("terms-v1")
	check(response.ok and session.get_session().get("username") == username, "acceptance followed by separate successful login: " + operation)
	session.queue_free()
	await process_frame

func _existing_version_change() -> void:
	var session := _new_session("version")
	var server := OS.get_environment("GODOT_TEST_SERVER") + "/terms-login-change"
	await session.perform("login", server, {"username":"gate-change", "password":"synthetic-password"})
	var response: Dictionary = await session.complete_agreement("terms-v1")
	check(response.code == "AGREEMENT_CHANGED" and session.get_session().is_empty(), "changed agreement does not publish a login")
	response = await session.complete_agreement("terms-v2")
	check(response.ok, "new rendered version can be accepted and logged in")
	session.queue_free()
	await process_frame

func _saved_gate_token() -> void:
	var server := OS.get_environment("GODOT_TEST_SERVER") + "/terms-saved"
	var folder := "user://saved-gate-%s" % Time.get_ticks_usec()
	var security = ClassDB.instantiate("WindowsSecurity")
	var logger = preload("res://tests/support/recording_logger.gd").new()
	var storage := Storage.new(folder + "/account.cfg", preload("res://src/storage/credential_store.gd").new(security, folder + "/tokens", logger))
	storage.save_login_token(server, "gate-persist", "login-test")
	storage.write_login_profile({"version":2, "server":server, "username":"gate-persist", "accounts":[
		{"server":server,"username":"gate-persist","remember":true,"auto_login":true,"last_used":1}]})
	var session := Session.new(Api.new(security, 15.0, logger), storage, logger)
	root.add_child(session)
	var response: Dictionary = await session.resume()
	check(response.code == "AGREEMENT_REQUIRED", "startup auto-login can enter agreement signing")
	check(storage.read_login_token(server, "gate-persist").token == "login-test", "AGREEMENT_REQUIRED preserves valid protected login token")
	response = await session.complete_agreement("terms-v1")
	check(response.ok and storage.read_login_token(server, "gate-persist").token == "login-rotated", "signed auto-login persists newly rotated token")
	session.queue_free()
	await process_frame
