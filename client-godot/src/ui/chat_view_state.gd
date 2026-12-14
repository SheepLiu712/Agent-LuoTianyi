extends RefCounted
## 将会话快照映射为聊天页的一次展示状态。恢复权限由历史服务决定。

const ChatSession = preload("res://src/session/chat_session.gd")
const HistorySync = preload("res://src/session/history_sync.gd")
const Recovery = preload("res://src/session/history_recovery_service.gd")
const VirtualMessageList = preload("res://src/ui/virtual_message_list.gd")
const HistoryPhase = HistorySync.HistoryPhase
const CONNECTION_LABELS := {
	ChatSession.PHASE_CONNECTING: "正在连接…",
	ChatSession.PHASE_AUTHENTICATING: "正在验证账户…",
	ChatSession.PHASE_INITIALIZING: "账户已验证，正在初始化聊天…",
	ChatSession.PHASE_READY: "在线",
	ChatSession.PHASE_RECONNECTING: "连接已断开，正在重试",
}
const HISTORY_LABELS := {
	HistoryPhase.FIRST_LOADING: "正在同步最近聊天记录…",
	HistoryPhase.FIRST_FAILED: "历史同步失败，可重试或跳过。",
	HistoryPhase.FAILED: "部分历史加载失败，已加载内容保留。",
}

var phase: String
var code: String
var can_send: bool
var is_connecting: bool
var can_retry_connection: bool
var is_speaking: bool
var is_thinking: bool
var status_text: String
var history_phase: HistorySync.HistoryPhase
var is_loading_history: bool
var can_retry_history: bool
var can_skip_history: bool
var older_state := VirtualMessageList.OlderState.IDLE
var history_text: String
var is_history_incomplete: bool
var is_epoch_mismatch: bool
var can_show_welcome: bool
var is_storage_broken: bool
var is_resetting_storage: bool
var can_recover_cache: bool
var storage_error_code: String
var recovery_notice: Dictionary


func _init(state: Dictionary = {}) -> void:
	phase = str(state.get("phase", ChatSession.PHASE_IDLE))
	code = str(state.get("code", ""))
	can_send = ChatSession.can_send_in_phase(phase)
	is_connecting = phase in ChatSession.CONNECTING_PHASES
	can_retry_connection = is_connecting or code == ChatSession.CODE_CANCELLED
	is_thinking = bool(state.get("thinking", false))
	is_speaking = bool(state.get("speaking", false))
	status_text = CONNECTION_LABELS.get(phase, "离线")
	if phase == ChatSession.PHASE_IDLE and code == ChatSession.CODE_CANCELLED:
		status_text = "连接已取消，可重试"
	if is_thinking:
		status_text = "天依正在想一想…"
	if is_speaking:
		status_text += " · 正在播放语音"
	var history: Variant = state.get("history", {})
	_read_history(history if history is Dictionary else {})


func _read_history(history: Dictionary) -> void:
	history_phase = history.get("phase", HistoryPhase.IDLE)
	is_loading_history = history_phase == HistoryPhase.FIRST_LOADING
	is_history_incomplete = bool(history.get("incomplete", false))
	is_epoch_mismatch = history.get("code", "") == HistorySync.CODE_HISTORY_EPOCH_MISMATCH
	can_show_welcome = history_phase in [HistoryPhase.COMPLETE, HistoryPhase.SKIPPED, HistoryPhase.IDLE]
	match history.get(HistorySync.STAGE_OLDER, HistorySync.STATUS_IDLE):
		HistorySync.STATUS_LOADING:
			older_state = VirtualMessageList.OlderState.LOADING
		HistorySync.STATUS_EXHAUSTED:
			older_state = VirtualMessageList.OlderState.EXHAUSTED
	var storage := str(history.get("storage", ""))
	storage_error_code = str(history.get("storage_code", ""))
	is_storage_broken = storage == HistorySync.STATUS_UNAVAILABLE or not storage_error_code.is_empty()
	is_resetting_storage = storage == HistorySync.STATUS_RESETTING
	can_recover_cache = bool(history.get("can_recover", false))
	recovery_notice = history.get("recovery_notice", {})
	var allow_retry := not can_recover_cache and not is_resetting_storage
	can_retry_history = allow_retry and history_phase in [HistoryPhase.FIRST_FAILED, HistoryPhase.FAILED]
	can_skip_history = allow_retry and history_phase == HistoryPhase.FIRST_FAILED
	history_text = _history_status_text()


func _history_status_text() -> String:
	if is_resetting_storage:
		return "正在重建本地缓存…"
	var reason := "（%s）" % storage_error_code if not storage_error_code.is_empty() else ""
	if can_recover_cache:
		return "本地聊天缓存异常%s，可尝试重建本地缓存。" % reason
	if is_storage_broken:
		return "本地聊天缓存不可用%s。" % reason
	return HISTORY_LABELS.get(history_phase, "")


func recovery_succeeded() -> bool:
	return recovery_notice.get("outcome", "") == Recovery.OUTCOME_REBUILT


func recovery_text() -> String:
	var backup_id := str(recovery_notice.get("backup_id", ""))
	var error := str(recovery_notice.get("code", ""))
	var location := "在设置 → 存储与缓存 → 恢复备份中查看 %s。" % backup_id if not backup_id.is_empty() else ""
	if recovery_succeeded():
		return "已备份并重建本地聊天缓存。" + location
	if recovery_notice.get("outcome", "") == Recovery.OUTCOME_REBUILD_FAILED:
		return "本地缓存已备份，重建失败（%s）。" % error + location
	return "原本地库或日志已保留（%s）。" % error + location
