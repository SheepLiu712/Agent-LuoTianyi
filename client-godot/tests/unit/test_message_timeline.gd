extends "res://tests/support/test_harness.gd"
## 验证时间线排序、快照隔离、历史合并、回执乱序与变更通知。

const MessageTimeline = preload("res://src/session/message_timeline.gd")
const ChatMessage = preload("res://src/domain/chat_message.gd")
const DeliveryState = preload("res://src/domain/delivery_state.gd")

var _events: Array[String] = []


func _run_all() -> void:
	_local_order_and_snapshots()
	_delivery_transitions()
	_receipt_and_restore()
	_history_pages()
	_commit_order(true)
	_commit_order(false)
	_deferred_reply()
	_signals()


func _local(id: String, timestamp: int = 100, sequence: int = 1) -> Dictionary:
	return {
		"id": id, "id_source": "local", "role": "user", "type": "text", "text": id,
		"timestamp": timestamp, "local_seq": sequence, "status": "pending",
	}


func _item(uuid: String, index: int, request: String = "") -> Dictionary:
	return {
		"uuid": uuid, "index": index, "source": "user", "type": "text", "content": "formal " + uuid,
		"timestamp": 200, "history_epoch": "epoch", "client_request_id": request,
	}


func _history(uuid: String, index: int, request: String = "") -> Dictionary:
	return ChatMessage.from_history(_item(uuid, index, request)).to_dict()


func _receipt() -> Dictionary:
	return {"message_uuid": "remote", "client_request_id": "request", "index": 4, "history_epoch": "epoch"}


func _ids(timeline: MessageTimeline) -> Array[String]:
	var result: Array[String] = []
	for row in timeline.get_messages():
		result.append(str(row.get("id", "")))
	return result


func _local_order_and_snapshots() -> void:
	var timeline := MessageTimeline.new()
	var input := _local("later", 101)
	input["payload"] = {"payload": {"message": "original"}}
	_check(timeline.append_local(input), "accept local row")
	timeline.append_local(_local("second", 100, 2))
	timeline.append_local(_local("first", 100, 1))
	_check(not timeline.append_local(_local("first", 102)), "reject duplicate local ID")
	_eq(_ids(timeline), ["first", "second", "later"], "timestamp then local sequence")
	input.get("payload", {}).clear()
	var view := timeline.get_messages_view()
	_check(view[2].is_read_only(), "view protects the message")
	_check(view[2].get("payload", {}).get("payload", {}).is_read_only(), "view protects nested payload")
	_check(view[2].get("media", []).is_read_only(), "view protects media list")
	timeline.apply_delivery_status("later", DeliveryState.new("sending"))
	_eq(view[2].get("status", ""), "pending", "held view stays stable")
	_eq(timeline.get_message("later").get("status", ""), "sending", "new view reflects status")
	var snapshot := timeline.get_messages()
	snapshot[2].get("payload", {}).get("payload", {}).clear()
	snapshot.clear()
	timeline.get_message("later").get("payload", {}).clear()
	var entry: Dictionary = timeline.get_message("later").get("payload", {})
	_eq(entry.get("payload", {}).get("message", ""), "original", "input and nested snapshots are isolated")
	_check(timeline.remove_message("second"), "delete existing row")
	_check(not timeline.remove_message("second"), "repeated delete is a no-op")
	_eq(_ids(timeline), ["first", "later"], "deletion preserves order")
	_eq(timeline.local_id_for("", "second"), "", "deletion clears request lookup")


func _delivery_transitions() -> void:
	var timeline := MessageTimeline.new()
	timeline.append_local(_local("local"))
	timeline.apply_delivery_status("local", DeliveryState.queued(true))
	_eq(timeline.get_message("local").get("status", ""), "waiting_history", "wait for baseline")
	timeline.apply_delivery_status("local", DeliveryState.new("sending"))
	timeline.apply_delivery_status("local", DeliveryState.queued(true))
	_eq(timeline.get_message("local").get("status", ""), "sending", "sending cannot return to queue")
	timeline.apply_delivery_status("local", DeliveryState.from_transport("uncertain"))
	timeline.apply_delivery_status("local", DeliveryState.new("sending"))
	_eq(timeline.get_message("local").get("status", ""), "failed", "uncertain needs explicit retry")
	_eq(timeline.get_message("local").get("code", ""), "DELIVERY_UNCERTAIN", "uncertainty retained")
	timeline.begin_retry("local", false)
	_eq(timeline.get_message("local").get("status", ""), "pending", "manual retry requeues")
	_eq(timeline.get_message("local").get("code", "x"), "", "retry clears error code")
	timeline.apply_delivery_status("local", DeliveryState.new("sent", "OK"))
	for value: String in ["pending", "sending", "failed", "uncertain", "unknown"]:
		timeline.apply_delivery_status("local", DeliveryState.new(value))
	timeline.begin_retry("local", false)
	_eq(timeline.get_message("local").get("status", ""), "sent", "late transport events cannot regress sent")
	timeline.processing_failed("local", "MODEL_BUSY")
	_eq(timeline.get_message("local").get("code", ""), "MODEL_BUSY", "processing may fail after transport ACK")
	timeline.append_local(_local("late"))
	timeline.apply_delivery_status("late", DeliveryState.new("uncertain"))
	timeline.apply_delivery_status("late", DeliveryState.new("sent", "OK"))
	_eq(timeline.get_message("late").get("status", ""), "sent", "late ACK resolves uncertainty")


func _receipt_and_restore() -> void:
	var timeline := MessageTimeline.new()
	timeline.append_local(_local("local"))
	timeline.apply_receipt("local", _receipt())
	_eq(_ids(timeline), ["local"], "ACK preserves the sole local primary key")
	_check(not timeline.has_message("remote"), "UUID is not a primary key on ACK")
	var local := timeline.get_message("local")
	_eq(local.get("server_uuid", ""), "remote", "UUID recorded")
	_eq(local.get("server_index", -1), 4, "ACK index recorded")
	_eq(local.get("history_epoch", ""), "epoch", "ACK epoch recorded")
	_check(not local.has("index"), "ACK cannot advance the history cursor")
	_eq(timeline.local_id_for("", "local"), "", "previous request binding removed")
	timeline.reset()
	_eq(timeline.local_id_for("remote", "request"), "", "reset clears both mappings")
	timeline.restore_local([local])
	_eq(timeline.local_id_for("remote", ""), "local", "restore resolves UUID")
	_eq(timeline.local_id_for("", "request"), "local", "restore resolves distinct request ID")
	timeline.remove_message("local")
	_eq(timeline.local_id_for("remote", "request"), "", "deletion clears both bindings")


func _history_pages() -> void:
	var timeline := MessageTimeline.new()
	timeline.restore_local([_history("anchor", 3), _local("local")])
	timeline.apply_receipt("local", _receipt())
	var page: Array[Dictionary] = [_history("two", 2), _history("anchor", 3), _history("remote", 4)]
	timeline.merge_history_page(page)
	timeline.merge_history_page(page)
	_eq(_ids(timeline), ["two", "anchor", "remote"], "page reconciles by ACK UUID without request ID")
	_eq(timeline.get_message("remote").get("text", ""), "formal remote", "official row replaces local body")
	_eq(timeline.local_id_for("remote", "request"), "", "page retires both local indexes")
	var older: Array[Dictionary] = [_history("one", 1), _history("one", 1), _history("two", 2)]
	timeline.merge_history_page(older, true)
	timeline.merge_history_page(older, true)
	_eq(_ids(timeline), ["one", "two", "anchor", "remote"], "overlapping older pages prepend once")
	timeline.append_local(_local("pending"))
	timeline.restore_local([])
	_eq(_ids(timeline), ["pending"], "epoch reset drops server rows and retains unsent tail")
	timeline.merge_history_page([_history("new", 1, "pending")])
	_eq(_ids(timeline), ["new"], "page reconciles by request before ACK")


func _commit_order(first: bool) -> void:
	var timeline := MessageTimeline.new()
	timeline.append_local(_local("local"))
	var item := _item("remote", 4, "local" if first else "")
	if first:
		timeline.apply_committed(item)
	timeline.apply_receipt("local", _receipt())
	timeline.apply_delivery_status("local", DeliveryState.new("sent"))
	if not first:
		timeline.apply_committed(item)
	timeline.apply_committed(item)
	_eq(_ids(timeline), ["remote"], "one UUID for either ACK order")
	_eq(timeline.get_message("remote"), _history("remote", 4, "local" if first else ""), "formal row wins")
	_eq(timeline.local_id_for("remote", "local"), "", "committed removes local indexes")
	timeline.apply_committed(_item("earlier", 3))
	_eq(_ids(timeline), ["earlier", "remote"], "out-of-order formal events follow server sequence")


func _deferred_reply() -> void:
	var timeline := MessageTimeline.new()
	var item := _item("reply", 5)
	item["source"] = "agent"
	timeline.apply_committed(item)
	_eq(timeline.size(), 0, "committed assistant waits for live presentation")
	var row := timeline.upsert_reply("reply", {"text": "live", "timestamp": 201})
	_eq(row.get("text", ""), "formal reply", "deferred formal text applied at presentation")
	_eq(row.get("stream_complete", true), false, "commit does not finish stream")
	row.clear()
	_eq(timeline.get_message("reply").get("index", -1), 5, "reply result is a snapshot")
	timeline.reset()
	timeline.apply_committed(item)
	timeline.restore_local([])
	var fresh := timeline.upsert_reply("reply", {"text": "new epoch", "timestamp": 202})
	_eq(fresh.get("text", ""), "new epoch", "epoch reset discards deferred confirmation")


func _signals() -> void:
	var timeline := MessageTimeline.new()
	timeline.message_added.connect(_record_added)
	timeline.message_updated.connect(_record_update)
	timeline.message_removed.connect(func(id: String) -> void: _events.append("removed " + id))
	timeline.history_prepended.connect(func(count: int) -> void: _events.append("prepended %d" % count))
	timeline.timeline_reset.connect(func() -> void: _events.append("reset"))
	timeline.timeline_changed.connect(func() -> void: _events.append("changed"))
	timeline.append_local(_local("local"))
	_eq(timeline.get_message("local").get("text", ""), "local", "signal argument cannot mutate timeline")
	timeline.apply_delivery_status("local", DeliveryState.new("sending"))
	timeline.apply_delivery_status("local", DeliveryState.new("sending"))
	timeline.apply_receipt("local", _receipt())
	timeline.apply_receipt("local", _receipt())
	timeline.apply_committed(_item("remote", 4))
	timeline.apply_committed(_item("remote", 4))
	timeline.merge_history_page([_history("old", 3), _history("remote", 4)], true)
	timeline.merge_history_page([_history("old", 3), _history("remote", 4)], true)
	timeline.reset()
	_eq(_events, [
		"added local", "changed", "updated local status", "changed",
		"updated local client_request_id,history_epoch,server_index,server_uuid", "changed",
		"removed local", "added remote", "changed", "added old", "prepended 1", "changed", "reset", "changed",
	], "only real changes emit fine-grained signals and one aggregate notification per write")


func _record_added(message: Dictionary) -> void:
	_events.append("added " + str(message.get("id", "")))
	message.clear()


func _record_update(id: String, fields: Array[String]) -> void:
	fields.sort()
	_events.append("updated " + id + " " + ",".join(fields))
