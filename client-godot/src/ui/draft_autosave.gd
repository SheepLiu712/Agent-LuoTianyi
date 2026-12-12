extends RefCounted
## 绑定单个编辑器与账号草稿；重复 bind 不重复订阅，宿主退出时在 flush 后 dispose。

const DraftStore = preload("res://src/storage/draft_store.gd")

const SAVE_DELAY := 0.3

var _store: DraftStore
var _scope := ""
var _key := ""
var _editor: TextEdit
var _timer: Timer
var _has_failed := false
var _is_bound := false


func bind(editor: TextEdit, store: DraftStore, scope: String, key: String, should_restore: bool = true) -> void:
	if _is_bound:
		return
	if editor == null or store == null or scope.is_empty() or key.is_empty():
		return
	_editor = editor
	_store = store
	_scope = scope
	_key = key
	if should_restore:
		var restored := _store.read_text(_scope, _key)
		if not restored.is_empty():
			_editor.text = restored
	_timer = Timer.new()
	_timer.one_shot = true
	_timer.wait_time = SAVE_DELAY
	_timer.timeout.connect(_on_timer_timeout)
	_editor.add_child(_timer)
	_editor.text_changed.connect(_on_editor_text_changed)
	_is_bound = true


## 未绑定或编辑器已销毁时返回 false，不能将其视为保存成功。
func flush() -> bool:
	if is_instance_valid(_timer):
		_timer.stop()
	return _save()


## 清空已保存草稿，保留绑定以便后续输入继续自动保存；不修改编辑器内容。
func clear() -> void:
	if is_instance_valid(_timer):
		_timer.stop()
	if not _is_bound:
		return
	_has_failed = _store.clear_text(_scope, _key) != OK


func has_failure() -> bool:
	return _has_failed


## 仅解除订阅，不隐式保存或删除草稿；可重复调用，之后允许重新绑定。
func dispose() -> void:
	if is_instance_valid(_editor) and _editor.text_changed.is_connected(_on_editor_text_changed):
		_editor.text_changed.disconnect(_on_editor_text_changed)
	if is_instance_valid(_timer):
		_timer.stop()
		if _timer.timeout.is_connected(_on_timer_timeout):
			_timer.timeout.disconnect(_on_timer_timeout)
		_timer.queue_free()
	_timer = null
	_editor = null
	_store = null
	_scope = ""
	_key = ""
	_is_bound = false
	_has_failed = false


func _on_editor_text_changed() -> void:
	if is_instance_valid(_timer) and _timer.is_inside_tree():
		_timer.start()


func _on_timer_timeout() -> void:
	_save()


func _save() -> bool:
	if not _is_bound or not is_instance_valid(_editor):
		return false
	var text := _editor.text
	var error := _store.write_text(_scope, _key, "" if text.strip_edges().is_empty() else text)
	_has_failed = error != OK
	return not _has_failed
