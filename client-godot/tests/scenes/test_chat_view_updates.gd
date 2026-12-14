extends "res://tests/support/test_harness.gd"
## 验证聊天页按行刷新投递状态，正文和顺序变化时重排，并在滚动后显示屏外更新。

const ChatView = preload("res://src/ui/chat_view.gd")
const VirtualMessageList = preload("res://src/ui/virtual_message_list.gd")
const ClientLog = preload("res://src/logging/client_log.gd")
const FakeTransport = preload("res://tests/support/fake_transport.gd")
const HistorySync = preload("res://src/session/history_sync.gd")
const CHAT_SCENE: PackedScene = preload("res://scenes/ui/chat/chat_view.tscn")


class OfflineFetcher extends "res://src/session/history_fetcher.gd":
	func _init() -> void:
		pass

	func cancel() -> void:
		pass


class ObservedSession extends "res://src/session/chat_session.gd":
	var snapshots := 0

	func get_messages_view() -> Array[Dictionary]:
		snapshots += 1
		return super.get_messages_view()


var _transport := FakeTransport.new()
var _history: HistorySync
var _chat: ObservedSession
var _view: ChatView
var _list: VirtualMessageList


func _run_all() -> void:
	var logger := ClientLog.new(_temp_dir("chat-view").path_join("logs"))
	_history = HistorySync.new(OfflineFetcher.new(), null, logger)
	_chat = ObservedSession.new(_transport, logger, null, _history)
	root.add_child(_chat)
	_view = CHAT_SCENE.instantiate() as ChatView
	_view.size = Vector2(640, 820)
	_view.bind_session(_chat)
	root.add_child(_view)
	_list = _view.get_node("%Scroll") as VirtualMessageList
	_check((_view.get_node("%Send") as Button).disabled, "offline send disabled")
	_transport.set_phase("connecting")
	_check((_view.get_node("%ConnectionCancel") as Button).visible, "connecting can cancel")
	_check(not (_view.get_node("%Send") as Button).disabled, "connecting accepts queued text")
	_transport.set_phase("ready")
	_eq((_view.get_node("%Status") as Label).text, "在线", "ready status")
	await _check_delivery()
	await _check_relayout()
	await _check_offscreen()
	_chat.stop()
	await _frames(3)
	_check(_list.is_empty() and _list.get_visible_ids().is_empty(), "session reset clears the list")
	_view.free()
	_chat.free()
	for dialog: Node in get_nodes_in_group(&"error_dialog"):
		dialog.free()
	await _frames(2)
	logger.finish()


func _check_delivery() -> void:
	var first := _chat.send_text("first")
	var second := _chat.send_text("second")
	await _frames(5)
	var ids := _list.get_visible_ids()
	_eq(ids, [first, second], "initial order")
	var count := _chat.snapshots
	var markers := _list._time_markers
	var neighbor := _list._nodes.get(second) as Control
	var target := _list._nodes.get(first) as Control
	var original := neighbor.position
	_transport.send_delivery(first, "sent", "OK")
	await _frames(3)
	_eq(_list._messages[0].get("status", ""), "sent", "receipt updates row")
	_eq(neighbor.position, original, "same-height delivery keeps offsets")
	_eq(_list.get_visible_ids(), ids, "same visible order")
	_transport.send_processing_failed({"client_request_id": first, "code": "SEND_EXPIRED"})
	await _frames(5)
	_check((target.get_node("%FailureActions") as Control).visible, "failure exposes retry and delete")
	_check(neighbor.position.y > original.y, "failure actions push the next row down")
	_check(neighbor.position.y >= target.get_rect().end.y, "failure rows do not overlap")
	_transport.send_processing_failed({"client_request_id": first, "code": "DELIVERY_UNCERTAIN"})
	await _frames(3)
	_eq((target.get_node("%Caption") as Label).text, "发送结果未确认，可能已送达", "code-only update")
	_eq((neighbor.get_node("%Text") as RichTextLabel).text, "second", "neighbor content preserved")
	_eq(_list.get_visible_ids(), ids, "failure preserves order")
	_eq(_chat.snapshots, count, "delivery and failure skip full snapshots")
	_check(is_same(_list._time_markers, markers), "delivery reuses time groups")
	_check(await _chat.delete_message_async(first), "delete failed local message")
	await _frames(4)
	_eq(_list.get_visible_ids(), [second], "deletion updates visible order")


func _check_relayout() -> void:
	_transport.push_agent_reply("reply", "short", {"final": false})
	var tail := _chat.send_text("tail")
	await _frames(5)
	var last := _list._nodes.get(tail) as Control
	var previous := last.position.y
	var count := _chat.snapshots
	var body := "line\n".repeat(6) + "end"
	_transport.push_agent_reply("reply", body)
	_transport.send_delivery(tail, "sent")
	await _frames(6)
	var reply := _list._nodes.get("reply") as Control
	_eq((reply.get_node("%Text") as RichTextLabel).text, body, "streamed body replaced")
	_check(last.position.y > previous and last.position.y >= reply.get_rect().end.y, "longer text reflows")
	_eq(_chat.snapshots, count + 1, "text and delivery in one frame use one snapshot")
	_eq(_list._messages.back().get("status", ""), "sent", "queued refresh includes latest delivery")
	var order := _list.get_visible_ids()
	order.push_front("old")
	order.push_front("older")
	var older: Array[Dictionary] = [
		{"id": "older", "history": true, "text": "earliest", "timestamp": 90},
		{"id": "old", "history": true, "text": "earlier", "timestamp": 100},
	]
	_history.older_page_received.emit(older)
	await _frames(5)
	_eq(_list.get_visible_ids(), order, "older history prepends without reordering existing rows")
	_check((_list._nodes.get("old") as Control).position.y < reply.position.y, "older row above reply")
	older.reverse()
	_history.older_page_received.emit(older)
	await _frames(4)
	_eq(_list.get_visible_ids().slice(0, 2), ["old", "older"], "overlapping page can reorder existing rows")


func _check_offscreen() -> void:
	var id := _chat.send_text("offscreen")
	for index: int in 25:
		_chat.send_text("row %d" % index)
	await _frames(5)
	_check(not _list._nodes.has(id), "old message virtualized")
	var count := _chat.snapshots
	var visible := _list.get_visible_ids()
	_transport.send_delivery(id, "uncertain")
	await _frames(3)
	_eq(_chat.snapshots, count, "offscreen update skips snapshot")
	_eq(_list.get_visible_ids(), visible, "offscreen failure keeps viewport")
	_check(_list.scroll_to_message(id), "find old message")
	await _frames(5)
	var bubble := _list._nodes.get(id) as Control
	_eq((bubble.get_node("%Caption") as Label).text, "发送结果未确认，可能已送达", "remount uses latest status")
