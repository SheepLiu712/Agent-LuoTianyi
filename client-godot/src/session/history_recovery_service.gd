extends RefCounted
## 每次登录独立持有恢复目标和最近通知。只有已核对过的存储代次可以重建。

const Database = preload("res://src/storage/local_cache_database.gd")
const MessagePersistence = preload("res://src/session/message_persistence.gd")
const Result = preload("res://src/domain/result.gd")
const OUTCOME_REBUILT := Database.OUTCOME_REBUILT
const OUTCOME_REBUILD_FAILED := Database.OUTCOME_REBUILD_FAILED
const STORAGE_ERRORS: Array[String] = ["CACHE_CONFIG_FAILED", "CACHE_RESET_FAILED", "STORAGE_UNAVAILABLE"]

var _persistence: MessagePersistence
var _root := ""
var _scope := ""
var _epoch := -1
var _notice: Dictionary = {}
var _error := ""


func _init(persistence: MessagePersistence) -> void:
	_persistence = persistence


func observe_open(root: String, scope: String, result: Dictionary) -> void:
	_root = root
	_scope = scope
	_epoch = _persistence.reset_epoch(root, scope)
	_record_result(result)


func record_storage_error(code: String) -> void:
	_error = code


func can_recover(code: String) -> bool:
	if _epoch < 0 or (_error.is_empty() and code not in STORAGE_ERRORS):
		return false
	return _epoch == _persistence.reset_epoch(_root, _scope)


func get_state(code: String) -> Dictionary:
	var storage_code := _error
	if storage_code.is_empty() and code in STORAGE_ERRORS:
		storage_code = code
	return {
		"can_recover": can_recover(code),
		"storage_code": storage_code,
		"recovery_notice": _notice.duplicate(true),
	}


## OP_RESET_SCOPE 在同一工作线程命令内关闭、归档、重建并返回新连接的同步元数据。
func recover_async(code: String, on_started: Callable = Callable()) -> Dictionary:
	if not can_recover(code):
		return Result.fail("STALE_SCOPE" if _epoch >= 0 else "STORAGE_UNAVAILABLE")
	var epoch := _epoch
	_epoch = -1
	if on_started.is_valid() and not on_started.call():
		return Result.fail("CANCELLED")
	var result := await _persistence.reset_scope_async(epoch)
	if result.get("code", "") != "STALE_SCOPE":
		_epoch = _persistence.reset_epoch(_root, _scope)
	_record_result(result)
	return result


func _record_result(result: Dictionary) -> void:
	_error = "" if result.get("ok", false) else str(result.get("code", "CACHE_RESET_FAILED"))
	var notice: Dictionary = result.get("data", {}).get("recovery", {})
	if not notice.is_empty() and notice.get("scope", "") == _scope:
		_notice = Database.consume_last_recovery_notice(_scope, notice)
