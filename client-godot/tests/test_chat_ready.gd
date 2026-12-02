extends SceneTree

const Transport = preload("res://src/network/websocket_transport.gd")
const Session = preload("res://src/session/chat_session.gd")
const View = preload("res://scenes/ui/chat/chat_view.tscn")
const Schema = preload("res://src/logging/log_schema.gd")
var failures: Array[String] = []

class HeldHistory extends Node:
	signal page_received(messages: Array[Dictionary])
	signal older_page_received(messages: Array[Dictionary])
	signal local_history_loaded(messages: Array[Dictionary])
	signal send_boundary_released
	signal state_changed(state: Dictionary)
	var phase: String = "first_loading"
	func start(_session: Dictionary) -> void: pass
	func stop() -> void: pass
	func retry() -> void: pass
	func reset_storage() -> void: pass
	func get_state() -> Dictionary:
		return {"phase":phase, "code":"", "count":0, "incomplete":false}
	func skip() -> void:
		phase = "skipped"
		send_boundary_released.emit()
		state_changed.emit(get_state())

func _initialize() -> void:
	run.call_deferred()

func check(value: bool, label: String) -> void:
	if not value:
		failures.append(label)
		print("FAIL: ", label)

func run() -> void:
	_case_identity_validation()
	_case_stale_connections()
	await _case_delayed_ready()
	await _case_cancel_and_retry()
	await _case_temporary_occupancy()
	print("Chat ready: ", "PASS" if failures.is_empty() else "FAIL")
	quit(0 if failures.is_empty() else 1)

func _case_identity_validation() -> void:
	var transport := Transport.new(Callable(), preload("res://tests/support/recording_logger.gd").new())
	root.add_child(transport)
	transport.set_process(false)
	transport._session = {"character_id":"luotianyi"}
	transport._set_state("authenticating", "")
	transport._handle_event({"type":"auth_ok", "payload":{}}, 0)
	check(transport.get_state().phase == "initializing", "auth_ok only authenticates")
	transport._handle_event(_ready("other", "stage-1"), 1)
	check(transport.get_state().phase != "ready", "wrong character cannot release business gate")
	transport._handle_event(_ready("luotianyi", ""), 2)
	check(transport.get_state().phase != "ready", "interaction identity is required")
	transport._handle_event(_ready("luotianyi", "  "), 2)
	check(transport.get_state().phase == "initializing", "blank interaction identity cannot release gate")
	for version in [0, 2, "1", true, null]:
		var invalid: Dictionary = _ready("luotianyi", "stage-invalid")
		invalid.payload.schema_version = version
		transport._handle_event(invalid, 2)
		check(transport.get_state().phase == "initializing", "unsupported schema cannot release gate")
	transport._handle_event(_ready("luotianyi", "stage-1"), 3)
	check(transport.get_state().phase == "ready", "matching chat.ready releases gate")
	transport._handle_event(_ready("luotianyi", "duplicate-stage"), 3)
	check(transport._interaction_id == "stage-1", "duplicate ready cannot replace current interaction")
	check(Schema.safe_phase("initializing") == "initializing", "initializing survives log phase validation")
	transport.stop()
	transport._handle_event(_ready("luotianyi", "stage-1"), 4)
	check(transport.get_state().phase == "idle", "late ready after stop cannot revive connection")
	transport.queue_free()

func _case_stale_connections() -> void:
	var logger := preload("res://tests/support/recording_logger.gd").new()
	var transport := Transport.new(Callable(), logger)
	root.add_child(transport)
	transport.set_process(false)
	transport._session = {"character_id":"luotianyi"}
	transport._set_state("authenticating", "")
	var old_generation: int = transport._connection_generation
	transport._handle_event({"type":"auth_ok", "payload":{}}, 0, old_generation)
	transport._handle_event(_ready("luotianyi", "stage-old"), 1, old_generation)
	transport._disconnect(2, "CONNECTION_LOST")
	check(transport._interaction_id.is_empty(), "disconnect invalidates old interaction")
	transport._handle_event(_ready("luotianyi", "stage-old"), 3, old_generation)
	check(transport.get_state().phase == "reconnecting", "late ready after disconnect is ignored")
	transport._set_state("authenticating", "")
	transport._handle_event(_ready("luotianyi", "stage-new"), 4)
	check(transport.get_state().phase == "authenticating", "ready before authentication is ignored")
	transport._handle_event({"type":"auth_ok", "payload":{}}, 5)
	transport._handle_event(_ready("luotianyi", "stage-old"), 6, old_generation)
	check(transport.get_state().phase == "initializing", "old socket ready cannot release replacement connection")
	transport._handle_event({"type":"auth_error", "payload":{"code":"INVALID_TOKEN"}}, 6, old_generation)
	check(transport.get_state().phase == "initializing", "old socket auth failure cannot reject replacement")
	transport._tick_deadline(60000)
	check(transport.get_state().phase == "reconnecting" and transport.get_state().code == "CHAT_READY_TIMEOUT", "missing chat.ready times out without rejecting credentials")
	transport._handle_event(_ready("luotianyi", "stage-new"), 60001)
	check(transport.get_state().phase != "ready", "late ready cannot revive a timed-out initialization")
	transport.stop()
	transport.queue_free()

	var missing := Transport.new(Callable(), logger)
	root.add_child(missing)
	missing.set_process(false)
	missing._session = {"character_id":"luotianyi"}
	missing._set_state("authenticating", "")
	missing._handle_event({"type":"auth_ok", "payload":{}}, 0)
	missing._tick_deadline(14999)
	check(missing.get_state().phase == "initializing", "chat.ready deadline allows the full initialization window")
	missing._tick_deadline(15000)
	check(missing.get_state().phase == "reconnecting" and missing.get_state().code == "CHAT_READY_TIMEOUT", "chat.ready deadline is enforced")
	missing.queue_free()

func _case_delayed_ready() -> void:
	var transport := Transport.new(Callable(), preload("res://tests/support/recording_logger.gd").new())
	root.add_child(transport)
	var deliveries: Dictionary = {}
	transport.delivery_changed.connect(func(id, state, _code): deliveries[id] = state)
	check(transport.start(_credentials("ready-delay")) == OK, "delayed fixture connects")
	check(await _until(func(): return transport.get_state().phase == "initializing"), "real auth_ok exposes initializing phase")
	var text: String = transport.send_event("user_text", {"message":"wait for business ready"}, true)
	var voice: String = transport.send_event("user_voice", {"audio":"fixture"}, true)
	transport._send_pending(Time.get_ticks_msec())
	check(deliveries.get(text) == "queued" and deliveries.get(voice) == "queued", "auth_ok cannot flush text or audio outbox")
	for kind in ["user_typing", "user_image_selecting", "user_image_selecting_cancel"]:
		check(transport.send_event(kind, {}).is_empty(), "transient event rejected until chat.ready")
	check(await _until(func(): return transport.get_state().phase == "ready"), "delayed valid chat.ready releases business gate")
	check(await _until(func(): return deliveries.get(text) == "sent" and deliveries.get(voice) == "sent"), "text and audio flush only after delayed ready")
	transport.stop()
	transport.queue_free()
	await process_frame

func _case_cancel_and_retry() -> void:
	var logger := preload("res://tests/support/recording_logger.gd").new()
	var transport := Transport.new(Callable(), logger)
	var session := Session.new(transport, logger, null, HeldHistory.new())
	root.add_child(session)
	check(session.start(_credentials("ready-retry")) == OK, "slow chat session starts")
	check(await _until(func(): return session.get_state().phase == "initializing"), "chat session distinguishes initialization from online")
	var view := View.instantiate()
	view.setup(session)
	root.add_child(view)
	var retry: Button = view.find_child("ConnectionRetry", true, false)
	var cancel: Button = view.find_child("ConnectionCancel", true, false)
	check(view.get_node("%Status").text.contains("初始化") and retry.visible and cancel.visible, "slow init offers visible status, retry and cancel")
	var id: String = session.send_text("retain local intent")
	var png: PackedByteArray = Image.create_empty(2, 2, false, Image.FORMAT_RGBA8).save_png_to_buffer()
	var image_id: String = session.send_image(png, "image/png")
	session.skip_history()
	session.set_typing(true, 2)
	session.set_image_selecting(true)
	session.record_touch(["头"])
	check(session.get_history_state().phase == "skipped", "history skip releases only history boundary")
	check(transport._outbox._pending.is_empty() and session._pending_history.has(id) and session._pending_history.has(image_id), "skip history cannot enqueue text, image or transient traffic before readiness")
	cancel.pressed.emit()
	check(session.get_state().phase == "idle" and session.get_state().code == "CANCELLED", "cancel stops initialization without signing out")
	check(transport._session.get("username") == "ready-retry" and retry.visible and not cancel.visible, "cancel preserves retry credentials and action")
	retry.pressed.emit()
	check(await _until(func(): return session.get_state().phase == "initializing"), "retry reauthenticates and waits for fresh readiness")
	var retried: String = session.send_text("send after retry")
	check(await _until(func(): return session.get_state().phase == "ready"), "retried connection receives matching chat.ready")
	check(await _until(func(): return session._by_id[retried].status == "sent"), "queued message flushes after ready with history already skipped")
	check(session._by_id[id].status == "failed", "cancelled local message is not automatically resent")
	check(view.get_node("%Status").text == "在线" and not retry.visible and not cancel.visible, "ready restores online UI")
	view.queue_free()
	session.stop()
	session.queue_free()
	await process_frame

func _case_temporary_occupancy() -> void:
	var transport := Transport.new(Callable(), preload("res://tests/support/recording_logger.gd").new())
	root.add_child(transport)
	for username in ["runtime-close", "runtime-busy"]:
		check(transport.start(_credentials(username)) == OK, "temporary occupancy connects")
		check(await _until(func(): return transport.get_state().phase == "reconnecting"), "temporary occupancy schedules retry")
		check(transport.get_state().code in ["SYSTEM_RUNTIME_NOT_READY", "CONNECTION_LOST"], "temporary occupancy keeps retryable runtime code")
		if username == "runtime-busy":
			check(transport.get_state().code == "SYSTEM_RUNTIME_NOT_READY", "runtime error payload retains its code")
		check(transport._rejected.is_empty() and not transport._session.is_empty(), "temporary occupancy never rejects credentials")
		transport.retry_connection()
		check(await _until(func(): return transport.get_state().phase == "reconnecting"), "same credentials remain reusable after temporary occupancy")
		transport.stop()
	transport.queue_free()
	await process_frame

func _until(predicate: Callable) -> bool:
	var deadline: int = Time.get_ticks_msec() + 2500
	while not predicate.call() and Time.get_ticks_msec() < deadline:
		await process_frame
	return predicate.call()

func _credentials(username: String) -> Dictionary:
	return {"server":OS.get_environment("GODOT_TEST_SERVER") + "/prefix",
		"username":username, "message_token":"message-test", "character_id":"luotianyi"}

func _ready(character: String, interaction: String) -> Dictionary:
	return {"type":"chat.ready", "payload":{"character_id":character,
		"interaction_id":interaction, "schema_version":1}}
