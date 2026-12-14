extends RefCounted
## 独占当前窗口的消息、顺序和身份索引，合并历史、回执与实时回复。查询返回副本或只读视图。

signal timeline_changed
signal message_added(message: Dictionary)
signal message_updated(id: String, fields: Array[String])
signal message_removed(id: String)
signal history_prepended(count: int)
signal timeline_reset
signal committed_presented(index: int)

const ChatMessage = preload("res://src/domain/chat_message.gd")
const DeliveryState = preload("res://src/domain/delivery_state.gd")
const MessageIdentity = preload("res://src/domain/message_identity.gd")
const MAX_DEFERRED := 64

var _order: Array[String] = []
var _by_id: Dictionary[String, Dictionary] = {}
var _local_by_uuid: Dictionary[String, String] = {}
var _local_by_request: Dictionary[String, String] = {}
var _deferred_committed: Dictionary[String, ChatMessage] = {}


func size() -> int:
	return _by_id.size()


func has_message(id: String) -> bool:
	return _by_id.has(id)


func get_message(id: String) -> Dictionary:
	return _by_id.get(id, {}).duplicate(true)


func get_message_view(id: String) -> Dictionary:
	var row: Dictionary = _by_id.get(id, {})
	if not row.is_read_only():
		_freeze(row)
	return row


func get_messages() -> Array[Dictionary]:
	var result: Array[Dictionary] = []
	for id in _order:
		result.append(get_message(id))
	return result


## 流式刷新复用只读行。写入时替换整行，已交给 UI 的旧视图也保持稳定。
func get_messages_view() -> Array[Dictionary]:
	var result: Array[Dictionary] = []
	for id in _order:
		result.append(get_message_view(id))
	return result


static func _freeze(value: Variant) -> void:
	if value is Dictionary:
		for key: Variant in value:
			_freeze(value[key])
		value.make_read_only()
	elif value is Array:
		for element: Variant in value:
			_freeze(element)
		value.make_read_only()


func local_id_for(uuid: String, request_id: String) -> String:
	return _local_by_uuid.get(uuid, _local_by_request.get(request_id, ""))


func is_local(id: String) -> bool:
	return _by_id.get(id, {}).get("id_source", "") == MessageIdentity.LOCAL


func confirmed_ids() -> Array[String]:
	var ids: Array[String] = []
	for id in _order:
		var message := _by_id[id]
		var completed: bool = message.get("status") in [DeliveryState.SENT, DeliveryState.RECEIVED]
		if not is_local(id) or (completed and message.get("stream_complete", true)):
			ids.append(id)
	return ids


func reset() -> void:
	_clear()
	timeline_reset.emit()
	timeline_changed.emit()


func _clear() -> void:
	_order.clear()
	_by_id.clear()
	_local_by_uuid.clear()
	_local_by_request.clear()
	clear_deferred()


func clear_deferred() -> void:
	_deferred_committed.clear()


func _index_local(message: Dictionary) -> void:
	var identity := MessageIdentity.from_dict(message)
	if not identity.is_local():
		return
	_local_by_request[identity.client_request_id] = identity.id
	if not identity.server_uuid.is_empty():
		_local_by_uuid[identity.server_uuid] = identity.id


func _unindex_local(message: Dictionary) -> void:
	var identity := MessageIdentity.from_dict(message)
	if _local_by_request.get(identity.client_request_id, "") == identity.id:
		_local_by_request.erase(identity.client_request_id)
	if _local_by_uuid.get(identity.server_uuid, "") == identity.id:
		_local_by_uuid.erase(identity.server_uuid)


func append_local(message: Dictionary) -> bool:
	var local := ChatMessage.from_dict(message)
	var id := local.identity.id
	if id.is_empty() or _by_id.has(id) or not local.identity.is_local():
		return false
	var row := local.to_dict()
	var position := _order.size()
	# 只排序连续的本地尾部，保留历史锚点之间已有的气泡位置。
	while position > 0 and is_local(_order[position - 1]):
		var previous := _by_id[_order[position - 1]]
		if not _earlier_local(row, previous):
			break
		position -= 1
	_order.insert(position, id)
	_by_id[id] = row
	_index_local(row)
	message_added.emit(get_message(id))
	timeline_changed.emit()
	return true


static func _earlier_local(left: Dictionary, right: Dictionary) -> bool:
	var time := int(left.get("timestamp_ms", 0))
	var other := int(right.get("timestamp_ms", 0))
	if time != other:
		return time < other
	if not left.has("local_seq") or not right.has("local_seq"):
		return false
	return int(left.get("local_seq")) < int(right.get("local_seq"))


func remove_message(id: String) -> bool:
	if not _by_id.has(id):
		return false
	_erase(id)
	timeline_changed.emit()
	return true


func remove_messages(ids: Array[String], local_only: bool = false) -> void:
	var changed := false
	for id in ids:
		if _by_id.has(id) and (not local_only or is_local(id)):
			_erase(id)
			changed = true
	if changed:
		timeline_changed.emit()


func _erase(id: String) -> void:
	_unindex_local(_by_id[id])
	_by_id.erase(id)
	_order.erase(id)
	_deferred_committed.erase(id)
	message_removed.emit(id)


## 传输结果只能推进投递。手动重试和服务端处理失败各有独立入口。
func apply_delivery_status(id: String, state: DeliveryState) -> void:
	if not is_local(id):
		return
	var current := str(_by_id[id].get("status", ""))
	if current == DeliveryState.FAILED and _by_id[id].get("code") == DeliveryState.CODE_UNCERTAIN:
		if state.status == DeliveryState.SENT:
			_set_state(id, state)
		return
	if current not in [DeliveryState.PENDING, DeliveryState.WAITING_HISTORY, DeliveryState.SENDING]:
		return
	if state.status == DeliveryState.WAITING_HISTORY and current == DeliveryState.PENDING:
		_set_state(id, state)
	elif state.status in [DeliveryState.SENDING, DeliveryState.SENT, DeliveryState.FAILED]:
		_set_state(id, state)


func begin_retry(id: String, waiting: bool) -> void:
	if is_local(id) and ChatMessage.from_dict(_by_id[id]).can_retry():
		_set_state(id, DeliveryState.queued(waiting))


func processing_failed(id: String, code: String) -> void:
	if is_local(id):
		_set_state(id, DeliveryState.new(DeliveryState.FAILED, code))


func _set_state(id: String, state: DeliveryState) -> void:
	var patch: Dictionary = {}
	state.write_to(patch)
	if _update(id, patch):
		timeline_changed.emit()


func apply_receipt(id: String, receipt: Dictionary) -> void:
	if not is_local(id):
		return
	var row := _by_id[id]
	var identity := MessageIdentity.from_dict(row)
	identity.apply_receipt(receipt)
	# 缺少 request_id 的旧协议正式行可能先于回执到达。
	if identity.server_uuid != id and _by_id.has(identity.server_uuid) and not is_local(identity.server_uuid):
		remove_message(id)
		return
	var patch := identity.to_dict()
	patch["server_index"] = int(receipt.get("index", row.get("server_index", -1)))
	patch["history_epoch"] = str(receipt.get("history_epoch", row.get("history_epoch", "")))
	_unindex_local(row)
	_index_local(patch)
	if _update(id, patch):
		timeline_changed.emit()


func _update(id: String, patch: Dictionary) -> bool:
	var row := _by_id[id]
	var fields: Array[String] = []
	for key: String in patch:
		if not row.has(key) or row[key] != patch[key]:
			fields.append(key)
	if fields.is_empty():
		return false
	_by_id[id] = row.merged(patch, true)
	message_updated.emit(id, fields)
	return true


## SQLite 已按服务端序号和本地序号给出窗口顺序。保留读取期间新产生的本地尾部。
func restore_local(messages: Array[Dictionary]) -> void:
	var window: Array[Dictionary] = []
	var seen: Dictionary[String, bool] = {}
	for message in messages:
		var id := str(message.get("id", ""))
		if id.is_empty() or seen.has(id):
			continue
		seen[id] = true
		var row := get_message(id)
		if row.is_empty() or (is_local(id) and message.get("id_source") == MessageIdentity.SERVER):
			row = ChatMessage.from_dict(message).to_dict()
		else:
			ChatMessage.from_dict(message).merge_into(row)
		window.append(row)
	for id in _order:
		if is_local(id) and not seen.has(id):
			window.append(_by_id[id])
	_clear()
	for row in window:
		var id := str(row.get("id", ""))
		_order.append(id)
		_by_id[id] = row
		_index_local(row)
	for row in window:
		_remove_echo(row)
	timeline_reset.emit()
	timeline_changed.emit()


func _remove_echo(row: Dictionary) -> bool:
	if row.get("id_source") != MessageIdentity.SERVER or row.get("role") != "user":
		return false
	var uuid := str(row.get("id", ""))
	var local := local_id_for(uuid, str(row.get("client_request_id", "")))
	if local.is_empty() and is_local(uuid):
		local = uuid
	if local.is_empty():
		return false
	_erase(local)
	return true


## 未知行贴在下一个已知锚点之前。补取页的尾部也不能越过更晚到达的实时正式行。
func merge_history_page(messages: Array[Dictionary], older: bool = false) -> void:
	var page: Array[String] = []
	var added: Array[String] = []
	var changed := false
	for message in messages:
		var id := str(message.get("id", ""))
		if id.is_empty() or page.has(id):
			continue
		page.append(id)
		if _remove_echo(message):
			changed = true
		if _by_id.has(id):
			var row := get_message(id)
			ChatMessage.from_dict(message).merge_into(row)
			if _update(id, row):
				changed = true
		else:
			_by_id[id] = ChatMessage.from_dict(message).to_dict()
			_index_local(_by_id[id])
			added.append(id)
		_deferred_committed.erase(id)
	var reordered := false
	if older:
		var rest: Array[String] = _order.filter(func(id: String) -> bool: return not page.has(id))
		var next_order := page + rest
		reordered = _order != next_order
		_order = next_order
	else:
		_insert_at_anchors(page, added)
	for id in added:
		message_added.emit(get_message(id))
	if older and not added.is_empty():
		history_prepended.emit(added.size())
	elif reordered:
		# 重叠页可能只改变已有行的顺序，没有新增或字段更新。
		timeline_reset.emit()
	if changed or reordered or not added.is_empty():
		timeline_changed.emit()


func _insert_at_anchors(page: Array[String], added: Array[String]) -> void:
	var pending: Array[String] = []
	for id in page:
		if added.has(id):
			pending.append(id)
		elif not pending.is_empty():
			_insert(pending, _order.find(id))
			pending.clear()
	if not pending.is_empty():
		_insert(pending, _latest_tail(int(_by_id[pending.back()].get("index", -1))))


func _insert(ids: Array[String], position: int) -> void:
	for id in ids:
		_order.insert(position, id)
		position += 1


func _latest_tail(last_index: int, before_local_tail: bool = true) -> int:
	var has_server := false
	for i in _order.size():
		var id := _order[i]
		if is_local(id):
			continue
		has_server = true
		if last_index >= 0 and int(_by_id[id].get("index", -1)) > last_index:
			return i
	return 0 if before_local_tail and not has_server else _order.size()


func apply_committed(item: Dictionary, awaiting_presentation: bool = false) -> void:
	var confirmed := ChatMessage.from_history(item)
	var id := confirmed.identity.id
	if id.is_empty() or confirmed.server_index < 0:
		return
	if awaiting_presentation or (not has_message(id) and confirmed.role != ChatMessage.Role.USER):
		if not _deferred_committed.has(id) and _deferred_committed.size() >= MAX_DEFERRED:
			_deferred_committed.erase(_deferred_committed.keys()[0])
		_deferred_committed[id] = confirmed
		return
	var row := confirmed.to_dict()
	var changed := _remove_echo(row)
	if has_message(id):
		row = get_message(id)
		confirmed.merge_into(row, false)
		changed = _update(id, row) or changed
	else:
		_order.insert(_latest_tail(confirmed.server_index, false), id)
		_by_id[id] = row
		message_added.emit(get_message(id))
		changed = true
	committed_presented.emit(confirmed.server_index)
	if changed:
		timeline_changed.emit()


func upsert_reply(id: String, reply: Dictionary) -> Dictionary:
	var row := ChatMessage.from_reply(id, reply, _by_id.get(id, {})).to_dict()
	var confirmed: ChatMessage = _deferred_committed.get(id)
	if confirmed != null:
		_deferred_committed.erase(id)
		confirmed.merge_into(row, false)
	var changed := true
	if has_message(id):
		changed = _update(id, row)
	else:
		_order.append(id)
		_by_id[id] = row
		message_added.emit(get_message(id))
	if confirmed != null:
		committed_presented.emit(confirmed.server_index)
	if changed:
		timeline_changed.emit()
	return get_message(id)
