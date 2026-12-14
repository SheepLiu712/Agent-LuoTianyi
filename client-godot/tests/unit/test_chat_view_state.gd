extends "res://tests/support/test_harness.gd"
## 验证连接、同步和缓存恢复快照对应的提示与可用操作。

const ChatViewState = preload("res://src/ui/chat_view_state.gd")
const HistorySync = preload("res://src/session/history_sync.gd")
const Recovery = preload("res://src/session/history_recovery_service.gd")
const VirtualMessageList = preload("res://src/ui/virtual_message_list.gd")


func _run_all() -> void:
	_check_connection()
	_check_history()
	_check_storage()


func _check_connection() -> void:
	for phase: String in ["idle", "auth_rejected", "auth_config_error", "unknown"]:
		var offline := ChatViewState.new({"phase": phase})
		_check(not offline.can_send and not offline.is_connecting, phase + " disables sending")
		_eq(offline.status_text, "离线", phase + " offline label")
	for phase: String in ["connecting", "authenticating", "initializing", "reconnecting"]:
		var pending := ChatViewState.new({"phase": phase})
		_check(pending.can_send and pending.is_connecting, phase + " accepts queued messages")
		_check(pending.can_retry_connection, phase + " allows reconnect")
	var cancelled := ChatViewState.new({"phase": "idle", "code": "CANCELLED"})
	_check(cancelled.can_retry_connection and not cancelled.can_send, "cancelled can retry")
	_eq(cancelled.status_text, "连接已取消，可重试", "cancelled label")
	var online := ChatViewState.new({"phase": "ready", "thinking": true, "speaking": true})
	_check(online.can_send and not online.is_connecting, "ready can send")
	_eq(online.status_text, "天依正在想一想… · 正在播放语音", "thinking and playback coexist")


func _check_history() -> void:
	var history := {"phase": HistorySync.HistoryPhase.FIRST_LOADING}
	var state := ChatViewState.new({"history": history})
	_check(state.is_loading_history and not state.can_show_welcome, "initial load hides welcome")
	_check(not state.can_retry_history and not state.can_skip_history, "initial load has no actions")
	history["phase"] = HistorySync.HistoryPhase.FIRST_FAILED
	state = ChatViewState.new({"history": history})
	_check(state.can_retry_history and state.can_skip_history, "first failure allows retry and skip")
	history["phase"] = HistorySync.HistoryPhase.FAILED
	state = ChatViewState.new({"history": history})
	_check(state.can_retry_history and not state.can_skip_history, "later failure allows retry only")
	history["phase"] = HistorySync.HistoryPhase.COMPLETE
	history["older"] = "loading"
	state = ChatViewState.new({"history": history})
	_eq(state.older_state, VirtualMessageList.OlderState.LOADING, "older loading")
	history["older"] = "exhausted"
	state = ChatViewState.new({"history": history})
	_eq(state.older_state, VirtualMessageList.OlderState.EXHAUSTED, "older exhausted")
	_check(state.can_show_welcome and not state.can_retry_history, "empty completed history can show welcome")


func _check_storage() -> void:
	var history := {
		"phase": HistorySync.HistoryPhase.FIRST_FAILED, "storage": "unavailable",
		"storage_code": "CACHE_RESET_FAILED", "can_recover": false,
	}
	var state := ChatViewState.new({"history": history})
	_check(state.is_storage_broken and not state.can_recover_cache, "code alone cannot authorize reset")
	_check(state.history_text.contains("CACHE_RESET_FAILED"), "unavailable code is visible")
	history["can_recover"] = true
	state = ChatViewState.new({"history": history})
	_check(state.can_recover_cache and not state.can_retry_history and not state.can_skip_history,
		"recovery replaces retry and skip when authorized")
	history["can_recover"] = false
	history["storage"] = "resetting"
	state = ChatViewState.new({"history": history})
	_check(state.is_resetting_storage and not state.can_recover_cache, "reset in progress")
	_check(not state.can_retry_history and not state.can_skip_history, "reset blocks history actions")
	_eq(state.history_text, "正在重建本地缓存…", "reset takes precedence over prior failure")
	var notice := {"outcome": Recovery.OUTCOME_REBUILT, "backup_id": "backup-1"}
	state = ChatViewState.new({"history": {"recovery_notice": notice}})
	_check(state.recovery_succeeded() and state.recovery_text().contains("backup-1"), "backup location")
	var failed := {"outcome": Recovery.OUTCOME_REBUILD_FAILED, "backup_id": "backup-2", "code": "DISK_FULL"}
	state = ChatViewState.new({"history": {"recovery_notice": failed}})
	_check(not state.recovery_succeeded() and state.recovery_text().contains("DISK_FULL"), "rebuild failure")
