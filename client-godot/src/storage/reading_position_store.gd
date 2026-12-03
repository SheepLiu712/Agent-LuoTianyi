extends RefCounted
const AccountScope = preload("res://src/domain/account_scope.gd")
const ServerAddress = preload("res://src/domain/server_address.gd")
const AtomicFileWriter = preload("res://src/storage/atomic_file_writer.gd")
const HistorySync = preload("res://src/session/history_sync.gd")
const KEY_UUID := "uuid"
const KEY_PENDING := "pending"
const KEY_MANUAL := "manual"
const KEY_LOCATED := "located"
const KEY_TARGET_ID := "target_id"
const KEY_REASON := "reason"
const CODE_NOT_FOUND := "NOT_FOUND"
const CODE_SAVE_FAILED := "SAVE_FAILED"
var _root: String
var _path := ""
var _messages: Array[Dictionary] = []
var _saved_id := ""
var _target_id := ""
var _pending := true
var _manual := false
var _located := false
var _reason := ""
func _init(root: String = "user://reading") -> void:
	_root = root
	start_for_scope("", "")
func start_for_scope(server: String, username: String) -> void:
	_messages = []
	_path = ""
	_saved_id = ""
	_target_id = ""
	_pending = true
	_manual = false
	_located = false
	_reason = ""
	var base := ServerAddress.normalize(server)
	if base.is_empty() or username.is_empty():
		return
	var scope_key := AccountScope.compute_key(server, username)
	if scope_key.is_empty():
		return
	_path = _root.path_join(scope_key + ".json")
	if FileAccess.file_exists(_path):
		var data: Variant = JSON.parse_string(FileAccess.get_file_as_string(_path))
		if data is Dictionary and data.get("uuid") is String:
			_saved_id = str(data.get(KEY_UUID, ""))


func update_messages(messages: Array, history_state: Dictionary) -> void:
	_messages.clear()
	for message in messages:
		if message is Dictionary:
			_messages.append(message.duplicate(true))
	if not _pending or history_state.get("phase") in HistorySync.INITIAL_WAIT_PHASES:
		return
	if not _saved_id.is_empty():
		var index: int = _index(_saved_id)
		if index >= 0:
			if index + 1 < messages.size():
				_target_id = str(messages[index + 1].get("id", ""))
		elif history_state.get("phase") != HistorySync.HistoryPhase.COMPLETE:
			return
		else:
			_reason = CODE_NOT_FOUND
	if _target_id.is_empty() and _saved_id.is_empty() and not messages.is_empty():
		_target_id = str(messages[-1].get("id", ""))
	_pending = false


func get_state() -> Dictionary:
	return {
		KEY_PENDING: _pending, KEY_MANUAL: _manual, KEY_LOCATED: _located,
		KEY_TARGET_ID: _target_id, KEY_REASON: _reason,
	}


func note_interaction() -> void:
	_manual = true


func note_located() -> void:
	if not _pending:
		_located = true
## 显式回到最新后消费未读目标：保留已读锚点，但不再提供“定位未读”。
func dismiss() -> void:
	_manual = true
	_located = true
	_target_id = ""


func report_visible(ids: Array, foreground: bool) -> Error:
	if not foreground or _pending or not _located or _path.is_empty():
		return OK
	var candidate := _visible_candidate(ids)
	if candidate == _saved_id:
		return OK
	var error := _save_candidate(candidate)
	if error == OK:
		_saved_id = candidate
	else:
		_reason = CODE_SAVE_FAILED
	return error


func _index(id: String) -> int:
	for index in _messages.size():
		if _messages[index].get("id", "") == id:
			return index
	return -1


func _visible_candidate(ids: Array) -> String:
	var candidate: String = _saved_id
	var previous := _index(candidate)
	for id in ids:
		var index := _index(id)
		if index <= previous or index < 0:
			continue
		var message: Dictionary = _messages[index]
		if (message.get("history", false) or message.get("role") == "assistant") and not message.get("is_ephemeral", false):
			candidate = id
			previous = index
	return candidate

func _save_candidate(candidate: String) -> Error:
	return AtomicFileWriter.write_text(_path, JSON.stringify({KEY_UUID: candidate}))
