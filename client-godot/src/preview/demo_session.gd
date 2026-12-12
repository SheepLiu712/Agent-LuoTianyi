extends RefCounted
## 离线消息夹具；消息类型与投递状态沿用真实会话的线值。

signal messages_changed

const MessageDelivery = preload("res://src/session/message_delivery.gd")
const SCENARIO_CONVERSATION := "conversation"
const SCENARIO_EMPTY := "empty"
const SCENARIO_DISCONNECTED := "disconnected"
const SCENARIO_ERROR := "error"
const SCENARIO_THINKING := "thinking"
const SCENARIOS: Array[String] = [
	SCENARIO_CONVERSATION, SCENARIO_EMPTY, SCENARIO_DISCONNECTED, SCENARIO_ERROR, SCENARIO_THINKING,
]
const TYPE_TEXT := "text"
const TYPE_IMAGE := "image"
const STATUS_RECEIVED := "received"
const FIXTURE_IMAGE_PATH := "res://assets/ui/bg2.jpg"

var _messages: Array[Dictionary] = []
var _scenario := SCENARIO_EMPTY
var _next_id := 0


func select_scenario(name: String) -> bool:
	if name not in SCENARIOS:
		return false
	_scenario = name
	_messages.clear()
	if name in [SCENARIO_CONVERSATION, SCENARIO_THINKING]:
		_messages = [
			{
				"id": "fixture-1", "role": "system", "type": TYPE_TEXT,
				"text": "今天  14:32 · 以下为界面演示内容", "status": STATUS_RECEIVED,
			},
			{
				"id": "fixture-2", "role": "assistant", "type": TYPE_TEXT,
				"text": "你回来啦。今天过得怎么样？", "status": STATUS_RECEIVED,
			},
			{
				"id": "fixture-3", "role": "user", "type": TYPE_TEXT,
				"text": "终于忙完了，想在这里休息一会儿。", "status": MessageDelivery.STATUS_SENT,
			},
			{
				"id": "fixture-4", "role": "assistant", "type": TYPE_TEXT,
				"text": "那就慢慢来吧，不用急着说些什么。\n我在这里，陪你把今天的心情一点点放下来。", "status": STATUS_RECEIVED,
			},
			{
				"id": "fixture-5", "role": "user", "type": TYPE_IMAGE,
				"text": "给你看看今天的小角落。", "status": MessageDelivery.STATUS_SENT,
				"image": FIXTURE_IMAGE_PATH,
			},
			{
				"id": "fixture-6", "role": "user", "type": TYPE_TEXT,
				"text": "这条用来看看发送中的样子。", "status": MessageDelivery.STATUS_SENDING,
			},
			{
				"id": "fixture-7", "role": "user", "type": TYPE_TEXT,
				"text": "这条是发送失败的示例，文字仍然保留。", "status": MessageDelivery.STATUS_FAILED,
			},
		]
	messages_changed.emit()
	return true


func get_messages() -> Array[Dictionary]:
	return _messages.duplicate(true)


func submit_text(text: String) -> String:
	if text.strip_edges().is_empty():
		return ""
	return _submit_message(TYPE_TEXT, text)


func submit_image() -> String:
	return _submit_message(TYPE_IMAGE, "")


func settle(id: String, is_successful: bool) -> bool:
	for message in _messages:
		if str(message.get("id", "")) == id and message.get("status", "") == MessageDelivery.STATUS_SENDING:
			message["status"] = MessageDelivery.STATUS_SENT if is_successful else MessageDelivery.STATUS_FAILED
			messages_changed.emit()
			return true
	return false


func _submit_message(type: String, text: String) -> String:
	if _scenario in [SCENARIO_DISCONNECTED, SCENARIO_ERROR]:
		return ""
	_next_id += 1
	var id := "local-%s" % _next_id
	_messages.append({
		"id": id, "role": "user", "type": type, "text": text, "status": MessageDelivery.STATUS_SENDING,
	})
	messages_changed.emit()
	return id
