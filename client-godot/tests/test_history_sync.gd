extends SceneTree
const Chat = preload("res://src/session/chat_session.gd")
const Transport = preload("res://src/network/websocket_transport.gd")
var failures: Array[String] = []
var expressions := 0
func check(value: bool, text: String) -> void:
	if not value:
		failures.append(text)
		print("FAIL: ",text)
func until(predicate: Callable) -> bool:
	var deadline := Time.get_ticks_msec()+4000
	while not predicate.call() and Time.get_ticks_msec()<deadline:
		await process_frame
	return predicate.call()
func _initialize() -> void:
	_run.call_deferred()
func credentials(user: String) -> Dictionary:
	return {"server":OS.get_environment("GODOT_TEST_SERVER"),"username":user,"message_token":"message-test:"+user}
func _run() -> void:
	var logger = preload("res://tests/support/recording_logger.gd").new()
	var probe = Chat.new(Transport.new(Callable(), logger), logger)
	check(probe.has_method("get_history_state"),"chat exposes history synchronization and send barrier")
	probe.free()
	if not failures.is_empty():
		quit(1)
		return
	var api = load("res://src/network/history_api.gd").new(15.0, logger)
	var history = load("res://src/session/history_sync.gd").new(api, null, logger)
	var chat_script: Variant = Chat
	var chat = chat_script.new(Transport.new(Callable(), logger),logger,null,history)
	root.add_child(chat)
	chat.expression_requested.connect(func(_command): expressions+=1)
	chat.start(credentials("normal"))
	var id: String = chat.send_text("queued before initial boundary")
	_check_local_bubble_appears_immediately_while_send_held(id, chat)
	check(await until(func(): return chat.get_state().phase == "ready"),"authentication works while history pending")
	check(await until(func(): return chat.get_history_state().phase == "complete"),"loads the latest page only")
	check(await until(func(): return chat.get_messages().any(func(m): return m.id == id and m.status == "sent")),"queued message ACK retains stable local ID")
	var messages: Array = chat.get_messages()
	check(messages.size() == 31,"UUID merges live assistant without duplicate; local user is distinct")
	_check_history_is_oldest_first(messages)
	check(messages[29].text == "live reply","live assistant text takes precedence")
	check(messages[29].timestamp == 119.0, "history supplies the authoritative time without replacing live text")
	check(expressions == 0 and not chat.get_audio_state().playing,"history does not trigger avatar or playback")
	await _check_state_failure(chat)
	chat.start(credentials("first_fail"))
	id = chat.send_text("retain this")
	check(await until(func(): return chat.get_history_state().phase == "first_failed"),"initial failure reported")
	check(chat.get_messages()[0].id == id and chat.get_messages()[0].status == "waiting_history","initial failure retains pending sends")
	chat.retry_history()
	check(await until(func(): return chat.get_history_state().phase == "complete"),"retry initial failure succeeds")
	chat.start(credentials("skip"))
	id = chat.send_text("skip queued")
	await until(func(): return chat.get_history_state().phase == "first_failed")
	chat.skip_history()
	check(await until(func(): return chat.get_messages().any(func(m): return m.id == id and m.status == "sent")),"skip releases pending message")
	check(chat.get_history_state().phase == "skipped" and chat.get_messages().size() == 2,"skip doesn't import histories")
	chat.start(credentials("late_fail"))
	check(await until(func(): return chat.get_history_state().phase == "complete"),"first page ready before older failure")
	chat.load_older_history()
	check(await until(func(): return chat.get_history_state().phase == "failed"),"later page failure explicit")
	check(chat.get_messages().size() == 30,"later failure keeps first page")
	id = chat.send_text("allowed after boundary")
	check(not id.is_empty() and chat.get_messages()[-1].status != "waiting_history","later error doesn't block send")
	chat.retry_history()
	check(await until(func(): return chat.get_messages().size() == 61),"retry appends the missing older page")
	check(chat.get_history_state().phase == "complete","retry resumes fixed older boundary")
	chat.start(credentials("invalid"))
	check(await until(func(): return chat.get_history_state().phase == "first_failed"),"bad boundary rejects page")
	check(chat.get_messages().is_empty(),"bad history doesn't leak partial page")
	chat.start(credentials("duplicate"))
	check(await until(func(): return chat.get_history_state().phase == "complete"),"duplicate pagination settles")
	chat.load_older_history()
	check(await until(func(): return chat.get_history_state().incomplete),"duplicate explicit")
	check(chat.get_messages().size() == 59,"duplicate explicit and UUID deduplicated")
	chat.start(credentials("late_cancel"))
	await create_timer(.1).timeout
	chat.stop()
	await create_timer(.35).timeout
	check(chat.get_messages().is_empty() and chat.get_history_state().phase == "idle","cancel isolates late history results")
	chat.start(credentials("old_account"))
	await create_timer(.1).timeout
	chat.start(credentials("replacement"))
	check(await until(func(): return chat.get_history_state().phase == "complete"),"new account sync completes after cancellation")
	check(not JSON.stringify(chat.get_messages()).contains("old_account"),"late previous account body never enters new account")
	chat.queue_free()
	await process_frame
	print("History sync: ","PASS" if failures.is_empty() else "FAIL")
	quit(0 if failures.is_empty() else 1)
func _check_local_bubble_appears_immediately_while_send_held(id: Variant, chat: Variant) -> void:
	check(not id.is_empty() and chat.get_messages()[0].status == "waiting_history","local bubble appears immediately while send held")

func _check_history_is_oldest_first(messages: Variant) -> void:
	check(messages[0].id == "history-90" and messages[29].id == "history-119","history is oldest first")


func _check_state_failure(chat: Node) -> void:
	chat.start(credentials("state_fail"))
	check(await until(func(): return chat.get_history_state().phase == "first_failed"), "state failure becomes visible")
	check(chat.get_history_state().code == "HTTP_ERROR", "state failure retains its error code")
	await create_timer(1.1).timeout
	check(chat.get_history_state().phase == "first_failed" and chat.get_messages().is_empty(), "state failure waits for explicit retry")
	chat.retry_history()
	check(await until(func(): return chat.get_history_state().phase == "complete"), "manual retry refreshes state and history")
