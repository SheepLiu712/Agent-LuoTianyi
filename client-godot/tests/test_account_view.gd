extends SceneTree
const VIEW_SCENE := "res://scenes/ui/pages/account_view.tscn"
const Session = preload("res://src/session/account_session.gd")
const Store = preload("res://src/storage/credential_store.gd")
const Api = preload("res://src/network/account_api.gd")
const AccountView = preload("res://src/ui/account_view.gd")
const InputService = preload("res://src/platform/input_service.gd")
var failures: Array[String] = []


class FakeImeController:
	extends RefCounted
	var calls: Array[bool] = []

	func set_english(enabled: bool) -> Dictionary:
		calls.append(enabled)
		return {"ok": true}


class FakeInputService:
	extends InputService
	var controller := FakeImeController.new()
	var ime_active_calls: Array[bool] = []

	func create_ime_controller() -> Object:
		return controller

	func set_ime_active(active: bool) -> void:
		ime_active_calls.append(active)

func check(value: bool, description: String) -> void:
	if not value:
		failures.append(description)
		print("FAIL: ", description)

func input(view: Control, hint: String) -> LineEdit:
	for node in view.find_children("*", "LineEdit", true, false):
		if node.placeholder_text == hint:
			return node
	return null

func press(view: Control, caption: String) -> void:
	for node in view.find_children("*", "Button", true, false):
		if node.text == caption and node.is_visible_in_tree():
			node.pressed.emit()
			return
	check(false, "visible action: " + caption)

func has_text(view: Node, text: String) -> bool:
	for label in view.find_children("*", "Label", true, false):
		if label.is_visible_in_tree() and label.text.contains(text):
			return true
	return false

func error_dialog() -> Node:
	for child in root.find_children("*", "", true, false):
		if child.is_in_group("error_dialog"):
			return child
	return null

func dismiss_error_dialog() -> void:
	var dialog := error_dialog()
	if dialog == null:
		return
	var confirm := dialog.get_node_or_null("%ErrorConfirm") as Button
	if confirm != null:
		confirm.pressed.emit()
	await process_frame

func focused_name(view: Control) -> String:
	var focused := view.get_viewport().gui_get_focus_owner()
	return "" if focused == null else String(focused.name)

func press_tab() -> void:
	var event := InputEventKey.new()
	event.keycode = KEY_TAB
	event.physical_keycode = KEY_TAB
	event.pressed = true
	root.push_input(event)

func _initialize() -> void:
	call_deferred("run")

func run() -> void:
	check(ResourceLoader.exists(VIEW_SCENE),"account view scene exists")
	if not ResourceLoader.exists(VIEW_SCENE):
		print("Account view: ","FAIL")
		quit(1)
		return
	var folder := "user://account-view-test-%s" % Time.get_ticks_usec()
	DirAccess.make_dir_recursive_absolute(folder)
	var security = ClassDB.instantiate("WindowsSecurity")
	var logger = preload("res://tests/support/recording_logger.gd").new()
	var session = Session.new(Api.new(security, 15.0, logger), load("res://src/storage/godot_storage_service.gd").new(folder + "/account.cfg", Store.new(security, folder + "/tokens", logger)), logger)
	root.add_child(session)
	var view = load(VIEW_SCENE).instantiate()
	view.setup(session)
	root.add_child(view)
	view.set_anchors_and_offsets_preset(Control.PRESET_TOP_LEFT)
	view.size = Vector2(500, 650)
	await process_frame
	var server := input(view, "服务器地址")
	var username := input(view, "用户名")
	var password := input(view, "密码")
	_check_account_form_is_available(server, username, password)
	_check_probe_controls(view)
	_check_tls_messages()
	await _check_probe_rejects_empty_address(view)
	if server != null and username != null and password != null:
		await check_focus_order(view, username)
		await session.set_server(OS.get_environment("GODOT_TEST_SERVER"))
		username.text = "reject"
		password.text = "synthetic-password"
		press(view, "登录")
		check(view.get_node("%Submit").text == "登录中", "submit button shows 登录中 while busy")
		await create_timer(0.4).timeout
		check(view.get_node("%Submit").text == "登录", "submit button restores 登录 text after busy")
		check(has_text(view.get_window(), "用户名或密码错误"), "authentication rejection visible in error dialog")
		check(not has_text(view, "用户名或密码错误"), "authentication rejection not duplicated in form")
		check(password.text == "synthetic-password", "failed login preserves draft")
		await dismiss_error_dialog()
		await _check_registration(view, username, password)
		password.text = "synthetic-password"
		press(view, "登录")
		await create_timer(0.4).timeout
		check(not session.get_session().is_empty() and password.text.is_empty(), "successful login publishes session and clears password")
		session.logout()
		check(session.get_session().is_empty() and username.is_visible_in_tree(), "logout restores account form")
	await _check_signing_registration(view, session)
	await _check_existing_signing_reject(view, session)
	await _check_existing_signing_login(view, session)
	await _check_changed_agreement_ui(view, session)
	await _check_conflict_ui(view, session)
	await _check_resume_dialog(view, session)
	await _check_password_ime_lock(session)
	view.queue_free()
	session.queue_free()
	await process_frame
	DirAccess.remove_absolute(folder + "/account.cfg")
	DirAccess.remove_absolute(folder)
	print("Account view: ", "PASS" if failures.is_empty() else "FAIL")
	quit(0 if failures.is_empty() else 1)


func _check_registration(view: Control, username: LineEdit, password: LineEdit) -> void:
	view.select_mode("register")
	username.text = "test"
	password.text = "synthetic-password"
	input(view, "确认密码").text = "different"
	input(view, "邀请码").text = "invite-test"
	press(view, "注册")
	check(has_text(view.get_window(), "两次输入的密码不一致"), "password confirmation checked locally")
	var mismatch_dialog := error_dialog()
	check(mismatch_dialog != null and mismatch_dialog.get_current_text().contains("两次输入的密码不一致"),
		"password mismatch is the current queued error")
	check(not has_text(view, "两次输入的密码不一致"), "password mismatch not duplicated in form")
	await dismiss_error_dialog()
	input(view, "确认密码").text = "synthetic-password"
	press(view, "注册")
	await create_timer(0.4).timeout
	check(has_text(view, "注册成功"), "registration success returns to login")
	check(password.text.is_empty() and input(view, "邀请码").text.is_empty(), "success clears sensitive fields")

func _fill_registration(view: Control, username: String, password: String = "synthetic-password") -> void:
	view.select_mode("register")
	view.get_node("%Username").text = username
	view.get_node("%Password").text = password
	view.get_node("%Password").text_changed.emit(password)
	view.get_node("%Confirm").text = password
	view.get_node("%Confirm").text_changed.emit(password)
	view.get_node("%Invite").text = "invite-test"
	view.get_node("%Submit").pressed.emit()

func _agreement(view: Node) -> Window:
	for node in view.find_children("AgreementDialog", "Window", true, false):
		if node.visible and not node.is_queued_for_deletion(): return node
	return null

func _read_and_confirm(dialog: Window) -> void:
	check(await until(func(): return not dialog.version.is_empty() and not dialog._layout_pending), "agreement is fully rendered before reading")
	dialog.gate.pause()
	dialog.gate.resume(0.0)
	dialog.gate.tick(5.0)
	var bar: VScrollBar = dialog.get_node("%Body").get_v_scroll_bar()
	bar.value = bar.max_value
	dialog.gate.observe_scroll(bar.value, bar.max_value - bar.page)
	dialog._refresh()
	check(not dialog.get_node("%Confirm").disabled, "reading conditions enable actual confirmation button")
	dialog.get_node("%Confirm").pressed.emit()

func _check_signing_registration(view: Control, session: Node) -> void:
	await session.set_server(OS.get_environment("GODOT_TEST_SERVER") + "/terms-ui")
	_fill_registration(view, "unicode-register", "密碼🌙éPass")
	check(view.get_node("%Password").text == "密碼🌙éPass", "Unicode registration draft survives UI input")
	check(await until(func(): return _agreement(view) != null), "policy-on registration opens agreement dialog")
	var dialog := _agreement(view)
	if dialog == null: return
	await _read_and_confirm(dialog)
	check(view.get_node("%Submit").disabled, "registration submit disables underlying account form")
	dialog.request_close()
	check(dialog.visible, "submitting registration cannot be falsely cancelled by close")
	check(await until(func(): return has_text(view, "注册成功")), "signed registration returns to login")
	check(view.get_node("%Password").text.is_empty() and view.get_node("%Invite").text.is_empty(), "signed success clears Unicode password and invite")
	check(session.get_session().is_empty(), "registration success does not invent a logged-in session")
	await process_frame

func _check_existing_signing_login(view: Control, session: Node) -> void:
	view.get_node("%Username").text = "gate-ui"
	view.get_node("%Password").text = "synthetic-password"
	view.get_node("%Submit").pressed.emit()
	check(await until(func(): return _agreement(view) != null), "old user AGREEMENT_REQUIRED opens signing flow")
	var dialog := _agreement(view)
	if dialog == null: return
	check(session.get_session().is_empty(), "chat remains gated before explicit signature")
	await _read_and_confirm(dialog)
	check(await until(func(): return session.get_session().get("username") == "gate-ui"), "signing automatically completes separate login")
	await process_frame
	session.logout()

func _check_existing_signing_reject(view: Control, session: Node) -> void:
	view.get_node("%Username").text = "gate-reject"
	view.get_node("%Password").text = "synthetic-password"
	view.get_node("%Submit").pressed.emit()
	check(await until(func(): return _agreement(view) != null), "old user reject scenario opens signing flow")
	var dialog := _agreement(view)
	if dialog == null: return
	var exits: Array = []
	view.exit_requested.connect(func(): exits.append(true))
	check(dialog.get_node("%Close").text == "不同意并退出", "old user reject is labelled as leaving the client")
	dialog.get_node("%Close").pressed.emit()
	check(exits == [true], "old user reject requests client exit without signing")
	check(session.get_session().is_empty(), "rejecting the agreement never publishes a login")
	await process_frame

func _check_resume_dialog(view: Control, session: Node) -> void:
	_fill_registration(view, "drop-once")
	check(await until(func(): return _agreement(view) != null), "unresolved registration starts signing")
	var dialog := _agreement(view)
	if dialog == null: return
	await _read_and_confirm(dialog)
	check(await until(func(): return dialog.get_node("%Notice").text.contains("无法确认上次注册是否成功") and dialog.get_node("%Notice").text.contains("原用户名、密码和邀请码")), "lost response visibly requests original-input verification")
	dialog.request_close()
	await process_frame
	view.get_node("%Submit").pressed.emit()
	check(await until(func(): return _resume_decision(view) != null), "retry explicitly offers continuing the prior registration")
	var decision := _resume_decision(view)
	if decision == null: return
	check(decision.get_cancel_button().text.contains("保留记录"), "resume defaults preserve unresolved record")
	decision.get_ok_button().pressed.emit()
	check(await until(func(): return _agreement(view) != null), "explicit resume opens a new reading gate")
	dialog = _agreement(view)
	if dialog == null: return
	check(dialog.gate.elapsed == 0.0, "reopening recovery requires reading again")
	await _read_and_confirm(dialog)
	check(await until(func(): return has_text(view, "原账号")), "verified resume explains original-account login")
	await process_frame

func _check_changed_agreement_ui(view: Control, session: Node) -> void:
	await session.set_server(OS.get_environment("GODOT_TEST_SERVER") + "/terms-ui-change")
	_fill_registration(view, "change-once")
	check(await until(func(): return _agreement(view) != null), "version-change registration opens signing window")
	var dialog := _agreement(view)
	if dialog == null: return
	await _read_and_confirm(dialog)
	check(await until(func(): return dialog.version == "terms-v2" and not dialog._layout_pending), "server change refetches current V2 document")
	check(dialog.gate.elapsed < 0.5 and not dialog.gate.reached_bottom, "server change resets both foreground timer and bottom condition")
	check(dialog.get_node("%Confirm").disabled, "V2 cannot reuse V1 reading confirmation")
	await _read_and_confirm(dialog)
	check(await until(func(): return has_text(view, "注册成功")), "rereading latest version completes registration")
	await process_frame

func _check_conflict_ui(view: Control, session: Node) -> void:
	_fill_registration(view, "conflict")
	check(await until(func(): return _agreement(view) != null), "conflict scenario opens agreement")
	var dialog := _agreement(view)
	if dialog == null: return
	await _read_and_confirm(dialog)
	check(await until(func(): return _decision_with_title(view, "确认放弃本地恢复") != null), "actual server conflict offers explicit abandonment decision")
	var decision := _decision_with_title(view, "确认放弃本地恢复")
	if decision == null: return
	check(decision.get_cancel_button().text.contains("保留记录"), "conflict decision defaults to preserving evidence")
	decision.get_cancel_button().pressed.emit()
	check(dialog.visible and session.registration_context().confirmation_required == "conflict", "keeping conflict record leaves same request available")
	dialog.get_node("%Confirm").pressed.emit()
	check(await until(func(): return _decision_with_title(view, "确认放弃本地恢复") != null), "same conflicting request can be verified again")
	dialog.request_close()
	check(_decision_with_title(view, "确认放弃本地恢复") == null, "closing agreement also dismisses stale conflict decision")
	await process_frame

func _decision_with_title(view: Node, caption: String) -> Window:
	for node in view.find_children("*", "Window", true, false):
		if node.title == caption and node.visible and not node.is_queued_for_deletion(): return node
	return null

func _resume_decision(view: Node) -> Window:
	for node in view.find_children("*", "Window", true, false):
		if node.title == "继续上次注册" and node.visible: return node
	return null

func until(predicate: Callable) -> bool:
	var deadline := Time.get_ticks_msec() + 5000
	while not predicate.call() and Time.get_ticks_msec() < deadline: await process_frame
	return predicate.call()

func _check_account_form_is_available(server: Variant, username: Variant, password: Variant) -> void:
	check(server != null and username != null and password != null, "account form is available")

func _check_probe_controls(view: Control) -> void:
	var button := view.get_node_or_null("%ServerProbe") as Button
	var result := view.get_node_or_null("%ProbeResult") as Label
	check(button != null and button.text == "测试连通性", "server probe control exists")
	check(result != null and not result.visible, "probe result starts hidden")

func _check_tls_messages() -> void:
	var tls := AccountView._error_text("NETWORK_ERROR", 0, "RESULT_TLS_HANDSHAKE_ERROR")
	check(tls.contains("证书校验失败") and not tls.contains("版本过低"),
		"tls certificate failure explains the certificate problem")
	check(AccountView._error_text("PUBLIC_KEY_ERROR", 0, "RESULT_TLS_HANDSHAKE_ERROR") == tls,
		"tls detail overrides public key generic text")
	var engine_detail := "TLS handshake error: -9984 (MBEDTLS_ERR_X509_CERT_VERIFY_FAILED)"
	check(AccountView._is_tls_failure(engine_detail),
		"engine certificate detail is recognized")
	check(AccountView._error_text("NETWORK_ERROR", 0, engine_detail) == tls,
		"engine certificate detail uses the certificate failure message")
	check(not AccountView._is_tls_failure("RESULT_CANT_CONNECT"), "non-tls transport failure is not misclassified")
	check(AccountView._error_text("NETWORK_ERROR", 0, "RESULT_CANT_CONNECT") == "无法连接服务器，请检查地址和网络。",
		"non-tls network message is unchanged")
	check(AccountView._error_text("HTTP_ERROR", 400, "注册失败，请检查邀请码或用户名") == "服务器暂时无法处理，请稍后重试。",
		"raw HTTP detail is not shown to the user")
	var original := str(ProjectSettings.get_setting("network/tls/certificate_bundle_override", ""))
	ProjectSettings.set_setting("network/tls/certificate_bundle_override", "")
	check(AccountView._error_text("NETWORK_ERROR", 0, "RESULT_TLS_HANDSHAKE_ERROR").contains("证书校验失败"),
		"system trust source keeps the generic certificate message")
	ProjectSettings.set_setting("network/tls/certificate_bundle_override", original)
	var result := {"ok":false, "baseline":{"ok":true, "stage":"HTTP"},
		"target":{"ok":false, "stage":"TLS", "detail":"RESULT_TLS_HANDSHAKE_ERROR"}}
	var hint := AccountView._probe_status_text(result, "fallback")
	check(hint.contains("证书校验失败") and not hint.contains("版本过低"),
		"probe result explains certificate validation failure")
	var both := {"ok":false, "baseline":{"ok":false, "stage":"DNS"},
		"target":{"ok":false, "stage":"TLS", "detail":"RESULT_TLS_HANDSHAKE_ERROR"}}
	var both_hint := AccountView._probe_status_text(both, "fallback")
	check(both_hint.contains("证书校验失败") and not both_hint.contains("版本过低"),
		"fixed CA certificate failure does not claim the client is outdated")
	check(AccountView._probe_text({"stage":"TLS", "duration_ms":533}) == "TLS 证书校验失败 533ms",
		"probe line names the tls stage")

func _check_probe_rejects_empty_address(view: Control) -> void:
	view.get_node("%Server").text = ""
	view.get_node("%ServerProbe").pressed.emit()
	await process_frame
	var result := view.get_node("%ProbeResult") as Label
	check(result.visible and result.text.contains("地址无效"), "empty server address is rejected without network")

func check_focus_order(view: Control, username: LineEdit) -> void:
	username.focus_next = NodePath()
	username.grab_focus()
	await process_frame
	check(focused_name(view) == "Username", "login focus starts at the account field")
	press_tab()
	await process_frame
	check(focused_name(view) == "Password", "Tab moves from the account field directly to password")
	press_tab()
	await process_frame
	check(focused_name(view) == "Remember", "Tab reaches remember login after password")
	press_tab()
	await process_frame
	check(focused_name(view) == "AutoLogin", "Tab reaches automatic login after remember login")


func _check_password_ime_lock(session: Node) -> void:
	var fake_input := FakeInputService.new()
	var ime_view = load(VIEW_SCENE).instantiate()
	ime_view.input_service = fake_input
	ime_view.setup(session)
	root.add_child(ime_view)
	ime_view.set_anchors_and_offsets_preset(Control.PRESET_TOP_LEFT)
	ime_view.size = Vector2(500, 650)
	await process_frame
	ime_view.get_node("%Password").grab_focus()
	await process_frame
	check(fake_input.controller.calls == [true] and fake_input.ime_active_calls.back() == false,
		"focusing password field forces English IME and disables OS composition")
	ime_view.get_node("%TogglePassword").button_pressed = true
	ime_view.get_node("%TogglePassword").grab_focus()
	await process_frame
	check(fake_input.controller.calls == [true] and fake_input.ime_active_calls.back() == false,
		"toggling password visibility keeps English IME locked")
	ime_view.get_node("%Username").grab_focus()
	await process_frame
	check(fake_input.controller.calls.back() == false and fake_input.ime_active_calls.back() == true,
		"leaving password field restores keyboard layout and IME")
	ime_view.select_mode("register")
	ime_view.get_node("%Confirm").grab_focus()
	await process_frame
	check(fake_input.controller.calls.back() == true and fake_input.ime_active_calls.back() == false,
		"focusing confirm password field locks English IME")
	ime_view.hide()
	await process_frame
	check(fake_input.controller.calls.back() == false and fake_input.ime_active_calls.back() == true,
		"hiding account view restores keyboard layout and IME")
	ime_view.show()
	ime_view.select_mode("login")
	ime_view.get_node("%Password").grab_focus()
	await process_frame
	check(fake_input.controller.calls.back() == true, "re-focusing password re-locks English IME")
	ime_view.queue_free()
	await process_frame
	check(fake_input.controller.calls.back() == false and fake_input.ime_active_calls.back() == true,
		"exiting tree restores keyboard layout and IME")
