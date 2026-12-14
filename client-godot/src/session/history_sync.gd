extends Node
## 历史同步控制器：本地优先、单请求分页、写失败停游标。
## 只做编排：谁先显示、补到哪停、失败怎么报。落地与网络分别由
## MessagePersistence 与 HistoryFetcher 负责，因此这里既没有 SQL 也没有 HTTP。

signal page_received(messages: Array[Dictionary])
signal older_page_received(messages: Array[Dictionary])
signal local_history_loaded(messages: Array[Dictionary])
signal delivery_reconciled(ids: Array[String])
signal send_boundary_released
signal state_changed(state: Dictionary)
## 服务端历史状态校验通过、得到（或换成）新的历史版本时发出；stop() 后发出空版本。
## character_id 是这份历史所属的角色，媒体接口要和 history_epoch 一起带上。
signal history_epoch_changed(epoch: String, character_id: String)

enum HistoryPhase { IDLE, FIRST_LOADING, FIRST_FAILED, SKIPPED, COMPLETE, FAILED }

const Character = preload("res://src/domain/character.gd")
const JsonNumber = preload("res://src/domain/json_number.gd")
const MessagePersistence = preload("res://src/session/message_persistence.gd")
const HistoryRecoveryService = preload("res://src/session/history_recovery_service.gd")
const ClientLog = preload("res://src/logging/client_log.gd")
const ModuleLogger = preload("res://src/logging/module_logger.gd")
const STAGE_INITIAL := "initial"
const STAGE_CATCHUP := "catchup"
const STAGE_OLDER := "older"
const MESSAGE_SOURCES: Array[String] = ["agent", "user", "system"]
const MESSAGE_TYPES: Array[String] = ["text", "image", "sing", "cmd", "audio", "call", "voice_call"]
const MEDIA_TYPES: Array[String] = ["image", "audio", "call", "voice_call"]
const Result = preload("res://src/domain/result.gd")
const Policy = preload("res://src/session/history_sync_policy.gd")
const Fetcher = preload("res://src/session/history_fetcher.gd")
const Validator = preload("res://src/storage/history_page_validator.gd")

const INITIAL_WAIT_PHASES: Array[int] = [
	HistoryPhase.IDLE,
	HistoryPhase.FIRST_LOADING,
	HistoryPhase.FIRST_FAILED,
	HistoryPhase.SKIPPED,
]

const CODE_CACHE_RESET_FAILED := "CACHE_RESET_FAILED"
const CODE_CANCELLED := "CANCELLED"
const CODE_HISTORY_EPOCH_MISMATCH := "HISTORY_EPOCH_MISMATCH"
const CODE_HISTORY_INVALID := "HISTORY_INVALID"
const CODE_INVALID_CONFIG := "INVALID_CONFIG"
const CODE_OK := "OK"
const CODE_STORAGE_UNAVAILABLE := "STORAGE_UNAVAILABLE"

const STATUS_IDLE := "idle"
const STATUS_OPENING := "opening"
const STATUS_CLOSED := "closed"
const STATUS_READY := "ready"
const STATUS_UNAVAILABLE := "unavailable"
const STATUS_RESETTING := "resetting"
const STATUS_RUNNING := "running"
const STATUS_FAILED := "failed"
const STATUS_DONE := "done"
const STATUS_LOADING := "loading"
const STATUS_EXHAUSTED := "exhausted"

var _fetcher: Fetcher
var _persistence: MessagePersistence
var _recovery: HistoryRecoveryService
var _logger: ClientLog
var _session: Dictionary = {}
var _generation := 0
var _state: Dictionary = {}
var _has_boundary_released := false
var _next_end := -1
var _oldest_id := ""
var _seen: Dictionary[String, bool] = {}
var _baseline_index := -1
var _join_target := -1
var _is_open := false
var _is_older_wanted := false
var _through_index := -1
# 实时消息可能跳过离线缺口，不能用见过的最大序号代替已经核对过的连续上界。
var _checked_index := -1
var _revisit_after := -1
var _check_pending := false
var _checking := false
var _check_failed := false
var _announced_epoch := ""
var _is_exiting := false
# 本轮同步是否已因版本冲突自动重新同步过；每轮同步结束（不论成败）、手动重试或停止时复位。
var _has_conflict_resynced := false
# resync() 已安排、还没开始执行。
var _is_resync_queued := false


func _init(fetcher: Fetcher, persistence: MessagePersistence, logger: ClientLog) -> void:
	_persistence = persistence
	_recovery = HistoryRecoveryService.new(persistence)
	_logger = logger
	_fetcher = fetcher
	if fetcher.get_parent() == null:
		add_child(fetcher)
	_state = _empty()


func _exit_tree() -> void:
	_is_exiting = true
	stop()


static func _failure(code: String) -> Dictionary:
	return Result.fail(code)


func start(session: Dictionary) -> void:
	stop()
	_session = session.duplicate(true)
	_state[STAGE_INITIAL] = HistoryPhase.FIRST_LOADING
	_state["storage"] = STATUS_OPENING if _persistence != null else STATUS_CLOSED
	_notify()
	_bootstrap_async.call_deferred(_generation)


func stop() -> void:
	_generation += 1
	_recovery = HistoryRecoveryService.new(_persistence)
	if _fetcher != null:
		_fetcher.cancel()
	_session.clear()
	_seen.clear()
	_next_end = -1
	_oldest_id = ""
	_baseline_index = -1
	_join_target = -1
	_is_open = false
	_has_boundary_released = false
	_is_older_wanted = false
	_through_index = -1
	_checked_index = -1
	_revisit_after = -1
	_check_pending = false
	_checking = false
	_check_failed = false
	_has_conflict_resynced = false
	_is_resync_queued = false
	_state = _empty()
	_announce_epoch()
	_notify()


func get_state() -> Dictionary:
	var state := _state.duplicate(true)
	state.merge(_recovery.get_state(str(state.get("code", ""))))
	state["phase"] = (
		HistoryPhase.FAILED
		if _state.get(STAGE_CATCHUP) == STATUS_FAILED or _state.get(STAGE_OLDER) == STATUS_FAILED
		else _state.get(STAGE_INITIAL, HistoryPhase.IDLE)
	)
	state["incomplete"] = bool(state.get("has_gap"))
	return state


## 当前历史版本；拿到服务端历史状态之前、以及 stop() 之后为空字符串。
func get_history_epoch() -> String:
	return str(_session.get("history_epoch", ""))


## 手动重试：版本冲突的自动重新同步机会也一并恢复。
func retry() -> void:
	if _state.get("storage", "") == STATUS_RESETTING:
		return
	_has_conflict_resynced = false
	if _check_failed:
		check_latest()
		return
	if str(_state.get("code")) == CODE_HISTORY_EPOCH_MISMATCH:
		_restart_initial_async.call_deferred(_begin_sync_round())
		return
	if _state.get(STAGE_INITIAL) == HistoryPhase.FIRST_FAILED:
		_restart_initial_async.call_deferred(_begin_sync_round())
		return
	if _state.get(STAGE_OLDER) == STATUS_FAILED:
		load_older()
		return
	if _state.get(STAGE_CATCHUP) == STATUS_FAILED:
		_catchup_async.call_deferred(_begin_sync_round())


## Server pushed a committed row. Persist it before the visible timeline advances,
## then let the session merge the event into its in-memory window.
func apply_committed_async(payload: Dictionary) -> Dictionary:
	var raw_item: Variant = payload.get("item")
	if not raw_item is Dictionary:
		return _failure(CODE_HISTORY_INVALID)
	var item: Dictionary = raw_item.duplicate(true)
	var generation := _generation
	var epoch := str(payload.get("history_epoch", ""))
	if (
		item.is_empty()
		or epoch.is_empty()
		or JsonNumber.parse_index(item.get("index")) < 0
		or not Validator.is_valid_timestamp(item.get("timestamp"))
	):
		return _failure(CODE_HISTORY_INVALID)
	if not _is_current(generation):
		return _failure(CODE_CANCELLED)
	if str(_session.get("history_epoch", "")) != epoch:
		resync()
		return _failure(CODE_HISTORY_EPOCH_MISMATCH)
	item["history_epoch"] = epoch
	var saved := _storage_unavailable()
	if not _is_open:
		_state["code"] = str(saved.get("code"))
	if _is_open and _persistence != null:
		saved = await _persistence.apply_committed_async(item, epoch)
		if not _is_current(generation) or get_history_epoch() != epoch:
			return _failure(CODE_CANCELLED)
		if not saved.get("ok", false):
			_state["code"] = str(saved.get("code"))
			_notify()
			return saved
	_through_index = maxi(_through_index, JsonNumber.parse_index(item.get("index")))
	_session["latest_index"] = _through_index
	_session["history_epoch"] = epoch
	_state["history_epoch"] = epoch
	_state["through_index"] = _through_index
	var removed: Array[String] = []
	removed.assign(saved.get("data", {}).get("removed", []))
	if not removed.is_empty():
		delivery_reconciled.emit(removed)
	_notify()
	return saved


## 写入正式消息不代表气泡已经显示。逐句播放中的回复只有上屏后才能推进连续边界。
func mark_presented(index: int) -> void:
	if index == _checked_index + 1:
		_checked_index = index


## 历史页已覆盖但等待播放的回复，在断线清空播放队列后需要再次补取。
func revisit_unshown(index: int) -> void:
	if index > 0:
		# 当前在途页仍可能推进连续边界，留到下次串行检查开始时回退。
		_revisit_after = index - 1 if _revisit_after < 0 else mini(_revisit_after, index - 1)


## 首次就绪、重连及回到前台共用一次检查。正在读首屏、补缺或上翻时，等请求通道空闲再核对。
func check_latest() -> void:
	if _session.is_empty() or _state[STAGE_INITIAL] == HistoryPhase.IDLE or _check_pending:
		return
	_check_pending = true
	_check_latest_async.call_deferred(_generation)


func _busy() -> bool:
	return (
		_checking or _is_resync_queued or _state[STAGE_INITIAL] == HistoryPhase.FIRST_LOADING
		or _state[STAGE_OLDER] == STATUS_LOADING or _state[STAGE_CATCHUP] == STATUS_RUNNING
		or _state.storage == STATUS_RESETTING
	)


func _check_latest_async(generation: int) -> void:
	if not _is_current(generation) or not _check_pending or _busy():
		return
	_check_pending = false
	if _state[STAGE_INITIAL] != HistoryPhase.COMPLETE:
		resync()
		return
	_checking = true
	var epoch := get_history_epoch()
	var response := await _refresh_state_async(generation)
	if not _is_current(generation):
		return
	if response.ok and get_history_epoch() != epoch:
		_checking = false
		await _fetch_initial_async(generation, false)
		if _is_current(generation) and _state[STAGE_INITIAL] == HistoryPhase.COMPLETE:
			await _catchup_async(generation)
		return
	if response.ok:
		response = await _append_latest_async(generation, int(response.data.latest_index))
	if not _is_current(generation):
		return
	_checking = false
	if not response.ok:
		_check_failed = true
		_fail_stage(STAGE_CATCHUP, str(response.code))
		return
	if _check_failed:
		_state[STAGE_CATCHUP] = STATUS_DONE
		_state.code = ""
		_check_failed = false
	_notify()
	if _is_older_wanted:
		_is_older_wanted = false
		load_older()


# 每页只取离线期间缺失的区间，不移动用户正在上翻的游标。实时消息由会话按 UUID 合并。
func _append_latest_async(generation: int, latest: int) -> Dictionary:
	if _revisit_after >= 0:
		_checked_index = mini(_checked_index, _revisit_after)
		_revisit_after = -1
	while _checked_index < latest:
		var end := mini(latest, _checked_index + Policy.get_page_size())
		var page := await _load_page_async(end, "latest", generation, _checked_index)
		if not _is_current(generation) or not page.ok:
			return page
		_checked_index = maxi(_checked_index, end)
		_apply_saved(page.saved)
		_emit_removed(page.saved)
		var messages := _messages_of(page.data.rows)
		_remember(messages, _oldest_id.is_empty(), true)
		page_received.emit(_typed(messages))
	return {"ok": true}


## 历史已在服务端改变（history.changed、推送或发送被拒时版本不一致）：重新拉历史状态和首屏。
## 同一帧里的多次请求（例如几条排队消息先后被拒）合并成一次，避免两轮同步抢同一个请求通道。
func resync() -> void:
	if _is_resync_queued or _session.is_empty() or not is_inside_tree() or _state.get("storage", "") == STATUS_RESETTING:
		return
	# 首次登录尚未建立历史身份时，不可取消正在打开的本地库。
	if get_history_epoch().is_empty() and _state[STAGE_INITIAL] == HistoryPhase.FIRST_LOADING:
		check_latest()
		return
	var generation := _begin_sync_round()
	_is_resync_queued = true
	_run_resync_async.call_deferred(generation)


func skip() -> void:
	if _state.get(STAGE_INITIAL) != HistoryPhase.FIRST_FAILED:
		return
	_state[STAGE_INITIAL] = HistoryPhase.SKIPPED
	_state["code"] = ""
	_notify()
	_release_boundary_once()


## 清理只影响本机。避免与首屏、翻页和补缺争用同一批数据。
func clear_history_async(scope: String) -> Error:
	if not _is_open or _persistence == null or scope != _session.get("scope", ""):
		return ERR_UNCONFIGURED
	if _busy():
		return ERR_BUSY
	var generation := _generation
	_state[STAGE_OLDER] = STATUS_LOADING
	var result := await _persistence.clear_history_async()
	if not _is_current(generation):
		return ERR_SKIP
	_state[STAGE_OLDER] = STATUS_IDLE
	if not result.ok:
		return ERR_FILE_CANT_WRITE
	_is_older_wanted = false
	_reset_epoch_progress()
	_checked_index = _through_index
	_next_end = _through_index
	_state["has_older"] = _next_end > 0
	_notify()
	return OK


## 存储损坏时的显式恢复：重建库后重新拉首屏，不假装旧数据仍在。
func reset_storage_async() -> void:
	var code := str(_state.get("code", ""))
	if not _is_current(_generation) or not _recovery.can_recover(code):
		return
	var generation := _begin_sync_round()
	var result := await _recovery.recover_async(code, _begin_recovery.bind(generation))
	if not _is_current(generation):
		return
	if not result.get("ok", false):
		_state["storage"] = STATUS_UNAVAILABLE
		_state["code"] = str(result.get("code", CODE_CACHE_RESET_FAILED))
		if _state.get(STAGE_INITIAL, HistoryPhase.IDLE) == HistoryPhase.FIRST_LOADING:
			_state[STAGE_INITIAL] = HistoryPhase.FIRST_FAILED
		_notify()
		return
	_apply_storage_metadata(result.get("data", {}))
	_state["code"] = ""
	await _restart_initial_async(generation)


func _begin_recovery(generation: int) -> bool:
	_is_open = false
	_state["storage"] = STATUS_RESETTING
	_notify()
	return _is_current(generation)


func load_older() -> void:
	if _state.get("storage", "") == STATUS_RESETTING:
		return
	if _state.get(STAGE_INITIAL) != HistoryPhase.COMPLETE or _state.get(STAGE_OLDER) == STATUS_LOADING:
		return
	# catchup 与上翻共用 fetcher：先记下意图，等补齐结束后再读本地或发网络页。
	if _checking or _state.get(STAGE_CATCHUP) == STATUS_RUNNING:
		_is_older_wanted = true
		return
	_load_older_async.call_deferred(_generation)


func pause_catchup(is_paused: bool) -> void:
	_state["is_paused"] = is_paused
	_notify()


func _run_resync_async(generation: int) -> void:
	if not _is_current(generation):
		return
	_is_resync_queued = false
	await _restart_initial_async(generation)


func _bootstrap_async(generation: int) -> void:
	if not _is_current(generation):
		return
	var is_opened: bool = await _open_storage_async(generation)
	if not _is_current(generation):
		return
	# 先展示本地窗口：服务端 state 失败时仍可离线阅读，并保留已有基线。
	if is_opened:
		await _restore_local_async(generation)
	if not _is_current(generation):
		return
	var summary := await _refresh_state_async(generation)
	if not _is_current(generation):
		return
	if not summary.get("ok"):
		_fail_initial(str(summary.get("code")))
		return
	await _fetch_initial_async(generation, false)
	if not _is_current(generation) or _state.get(STAGE_INITIAL) != HistoryPhase.COMPLETE:
		return
	await _catchup_async(generation)


func _restart_initial_async(generation: int) -> void:
	if not _is_current(generation):
		return
	await _fetch_initial_async(generation)
	if not _is_current(generation) or _state.get(STAGE_INITIAL) != HistoryPhase.COMPLETE:
		return
	await _catchup_async(generation)


# 存储打不开是降级而不是登录失败：继续走网络首屏。
func _open_storage_async(generation: int) -> bool:
	if not _is_current(generation):
		return false
	if _persistence == null:
		return false
	var root := str(_session.get("history_root", ""))
	var scope := str(_session.get("scope", ""))
	if root.is_empty() or scope.is_empty():
		_state["storage"] = STATUS_UNAVAILABLE
		_recovery.record_storage_error(CODE_INVALID_CONFIG)
		_log_open_failure(CODE_INVALID_CONFIG, "history_root or scope missing")
		return false
	var result: Dictionary = await _persistence.open_scope_async(root, scope)
	if not _is_current(generation):
		return false
	_recovery.observe_open(root, scope, result)
	if not result.get("ok"):
		_state["storage"] = STATUS_UNAVAILABLE
		_state["code"] = str(result.get("code"))
		_log_open_failure(str(result.get("code")), str(result.get("detail", "Local SQLite database failed to open")))
		return false
	# ScopeSession 会复用已打开的连接；游标必须以库里的最新值为准，
	# 不能沿用上一次登录缓存的 open 元数据。
	var state: Dictionary = await _persistence.read_sync_state_async()
	if not _is_current(generation):
		return false
	if not state.get("ok"):
		_state["storage"] = STATUS_UNAVAILABLE
		_state["code"] = str(state.get("code"))
		_recovery.record_storage_error(str(state.get("code", CODE_STORAGE_UNAVAILABLE)))
		_log_open_failure(str(state.get("code")), "sync state could not be read")
		return false
	_apply_storage_metadata(state.get("data", {}).get("meta", {}))
	return true


func _apply_storage_metadata(meta: Dictionary) -> void:
	_is_open = true
	_state["storage"] = STATUS_READY
	_next_end = JsonNumber.parse_index(meta.get("next_end", -1))
	_baseline_index = JsonNumber.parse_index(meta.get("baseline_index", -1))
	_join_target = _baseline_index
	_state["has_baseline"] = _baseline_index >= 0


func _log_open_failure(code: String, detail: String) -> void:
	_logger.record_as(
		"storage",
		"history_storage_unavailable",
		{
			"scope": "sqlite",
			"operation": "open_scope",
			"outcome": "failure",
			"duration_ms": 0,
			"code": code,
			"phase": STATUS_FAILED,
			"level": ModuleLogger.LEVEL_ERROR,
			"detail": detail
		}
	)


func _restore_local_async(generation: int) -> void:
	if not _is_current(generation):
		return
	var result: Dictionary = await _persistence.read_latest_async(Policy.get_page_size())
	if not _is_current(generation) or not result.get("ok"):
		return
	var messages: Array = result.get("data", {}).get("messages", [])
	if messages.is_empty():
		return
	_oldest_id = str(messages[0].get("id"))
	local_history_loaded.emit(_typed(messages))
	# 本地尾部非空不等于服务端基线已知：只有持久化过基线时才允许先发送。
	if _state.get("has_baseline"):
		_release_boundary_once()


func _fetch_initial_async(generation: int, should_refresh_state: bool = true) -> void:
	if not _is_current(generation):
		return
	_state[STAGE_INITIAL] = HistoryPhase.FIRST_LOADING
	_notify()
	if should_refresh_state:
		var summary := await _refresh_state_async(generation)
		if not _is_current(generation):
			return
		if not summary.get("ok", false):
			_fail_initial(str(summary.get("code", CODE_HISTORY_INVALID)))
			return
	var page := await _load_page_async(_through_index, STAGE_INITIAL, generation)
	if not _is_current(generation):
		return
	if not page.get("ok", false):
		_fail_initial(str(page.get("code", CODE_HISTORY_INVALID)))
		return
	_complete_initial(page, page.get("saved", {}))


func _complete_initial(page: Dictionary, saved: Dictionary) -> void:
	_checked_index = int(page.data.page.covered_range.through_index)
	var previous_baseline := _join_target
	_apply_saved(saved)
	_join_target = previous_baseline
	_next_end = int(page.get("data", {}).get("start"))
	_state["has_baseline"] = _baseline_index >= 0
	_state["is_joined"] = previous_baseline < 0 or _next_end <= previous_baseline
	_state["has_older"] = _next_end > 0
	_state[STAGE_INITIAL] = HistoryPhase.COMPLETE
	_state["code"] = "" if saved.get("ok") or not _is_open else str(saved.get("code"))
	_notify()
	var messages := _messages_of(page.get("data", {}).get("rows"))
	_remember(messages, true)
	_emit_removed(saved)
	page_received.emit(_typed(messages))
	_release_boundary_once()


func _refresh_state_async(generation: int) -> Dictionary:
	if not _is_current(generation):
		return _failure(CODE_CANCELLED)
	var response: Dictionary = await _fetcher.fetch_state_async(_session)
	if not _is_current(generation) or not response.get("ok"):
		return response
	var summary: Dictionary = response.get("data", {})
	if not _valid_summary(summary):
		return _failure(CODE_HISTORY_INVALID)
	var has_changed: bool = str(_session.get("history_epoch", "")) != str(summary.get("history_epoch"))
	if _is_open:
		var saved: Dictionary = await _persistence.apply_history_state_async(summary)
		if not _is_current(generation) or not saved.get("ok"):
			return saved
		has_changed = bool(saved.get("data", {}).get("epoch_changed"))
	if has_changed:
		_reset_epoch_progress()
	_session.merge(summary, true)
	var latest := int(summary.get("latest_index"))
	_through_index = latest if has_changed else maxi(_through_index, latest)
	_session["latest_index"] = _through_index
	_state["history_epoch"] = str(summary.get("history_epoch"))
	_state["through_index"] = _through_index
	_announce_epoch()
	return {"ok": true, "code": CODE_OK, "data": summary}


func _announce_epoch() -> void:
	if _is_exiting:
		return
	var epoch := get_history_epoch()
	if epoch == _announced_epoch:
		return
	_announced_epoch = epoch
	history_epoch_changed.emit(epoch, str(_session.get("character_id", "")))


func _valid_summary(summary: Dictionary) -> bool:
	for key in ["user_id", "character_id", "history_epoch"]:
		if not summary.get(key) is String or str(summary[key]).strip_edges().is_empty():
			return false
	if _session.has("user_id") and summary.user_id != _session.user_id:
		return false
	if str(summary.get("character_id")) != str(_session.get("character_id", Character.DEFAULT_ID)):
		return false
	return Validator.is_valid_index(summary.get("latest_index"))


func _reset_epoch_progress() -> void:
	_fetcher.cancel()
	var has_restored := not _oldest_id.is_empty() or _checked_index >= 0
	_checked_index = -1
	_revisit_after = -1
	_check_failed = false
	_seen.clear()
	_next_end = -1
	_baseline_index = -1
	_join_target = -1
	_oldest_id = ""
	_state["has_gap"] = false
	_state["has_baseline"] = false
	_state["is_joined"] = false
	_state[STAGE_OLDER] = STATUS_IDLE
	_state[STAGE_CATCHUP] = STATUS_IDLE
	_state["count"] = 0
	if has_restored:
		local_history_loaded.emit(_typed([]))


func _fail_initial(code: String) -> void:
	if _resync_on_conflict(STAGE_INITIAL, code):
		return
	_state[STAGE_INITIAL] = HistoryPhase.FIRST_FAILED
	_state["code"] = code
	_notify()
	# 首屏失败时保持发送等待：只有重试成功或用户显式跳过才释放 boundary，
	# 避免在历史基线未知时先把消息发出去、随后分页无法正确对账。


# 补齐或上翻失败：stage 是 STAGE_CATCHUP 或 STAGE_OLDER。
func _fail_stage(stage: String, code: String) -> void:
	if _resync_on_conflict(stage, code):
		return
	_state[stage] = STATUS_FAILED
	_state["code"] = code
	_notify()


# 历史版本冲突（服务端 409，或页内版本与当前版本不一致）：自动重新同步一次。
# 重新同步后仍冲突时只写 ERROR 日志，状态照常标为失败，界面保留手动重试、不弹窗。
# 返回 true 表示已安排重新同步，调用方不再标记失败。
# 返回 false 时这一轮同步就此失败结束（不论原因），自动重新同步的机会随之恢复，
# 否则重新同步因断网等原因失败后，同一会话里之后的冲突都不会再自动重新同步。
func _resync_on_conflict(stage: String, code: String) -> bool:
	if code == CODE_HISTORY_EPOCH_MISMATCH and not _has_conflict_resynced:
		_has_conflict_resynced = true
		# 补齐和上翻不能停在进行中，否则重新同步后 load_older 会一直被挡住。
		if stage != STAGE_INITIAL:
			_state[stage] = STATUS_IDLE
		_restart_initial_async.call_deferred(_begin_sync_round())
		return true
	if code == CODE_HISTORY_EPOCH_MISMATCH:
		_log_unresolved_conflict(stage)
	_has_conflict_resynced = false
	return false


func _log_unresolved_conflict(stage: String) -> void:
	_logger.record_as(
		"business",
		"history_state",
		{
			"code": CODE_HISTORY_EPOCH_MISMATCH,
			"phase": STATUS_FAILED,
			"level": ModuleLogger.LEVEL_ERROR,
			"outcome": "failure",
			"operation": stage,
			"reason": "history",
			"detail": "history epoch still conflicts after one automatic resync"
		}
	)


func _catchup_async(generation: int) -> void:
	while _is_current(generation) and Policy.should_continue_catchup(_catchup_facts()):
		_state[STAGE_CATCHUP] = STATUS_RUNNING
		_notify()
		var page := await _load_page_async(_next_end, STAGE_CATCHUP, generation)
		if not _is_current(generation):
			return
		if not page.get("ok", false):
			_fail_stage(STAGE_CATCHUP, str(page.get("code", CODE_HISTORY_INVALID)))
			return
		var saved: Dictionary = page.get("saved", {})
		_apply_saved(saved)
		_emit_removed(saved)
		_next_end = int(page.get("data", {}).get("start", 0))
		_state["has_older"] = _next_end > 0
		if _joined(_next_end):
			_state["is_joined"] = true
	if _is_current(generation):
		_settle_catchup()


func _catchup_facts() -> Dictionary:
	return {
		"is_paused": bool(_state.get("is_paused")),
		"is_joined": bool(_state.get("is_joined")),
		"has_baseline": bool(_state.get("has_baseline")),
		"next_end": _next_end,
	}


# 追平页压住上次基线索引即与既有历史接合。
func _joined(start: int) -> bool:
	return _join_target < 0 or start <= _join_target


func _settle_catchup() -> void:
	if _state.get(STAGE_CATCHUP) != STATUS_FAILED and _state.get("has_baseline") and not _state.get("is_joined"):
		_state["has_gap"] = true
	_state[STAGE_CATCHUP] = STATUS_FAILED if _state.get(STAGE_CATCHUP) == STATUS_FAILED else STATUS_DONE
	_has_conflict_resynced = false
	_notify()
	if _is_older_wanted and _state.get(STAGE_OLDER) == STATUS_IDLE:
		_is_older_wanted = false
		_load_older_async.call_deferred(_generation)


func _load_older_async(generation: int) -> void:
	if not _is_current(generation):
		return
	if _checking:
		_is_older_wanted = true
		return
	_state[STAGE_OLDER] = STATUS_LOADING
	_notify()
	var local := await _read_local_older_async(generation)
	if not _is_current(generation):
		return
	var messages: Array = local.get("data", {}).get("messages", [])
	if not messages.is_empty():
		_finish_older(messages)
		return
	if _next_end <= 0:
		_exhaust_older()
		return
	await _fetch_older_async(generation)


# 本地还有连续记录时直接读库；存在缺口时不读本地，避免跨缺口伪装连续。
func _read_local_older_async(generation: int) -> Dictionary:
	if not _is_current(generation):
		return _failure(CODE_CANCELLED)
	var is_unusable := not _is_open or _oldest_id.is_empty()
	if is_unusable:
		return {"ok": false, "code": CODE_STORAGE_UNAVAILABLE, "data": {}}
	var result: Dictionary = await _persistence.read_before_async(_oldest_id, Policy.get_page_size())
	return result if _is_current(generation) else {"ok": false, "code": CODE_CANCELLED, "data": {}}


func _fetch_older_async(generation: int) -> void:
	var page := await _load_page_async(_next_end, STAGE_OLDER, generation)
	if not _is_current(generation):
		return
	if not page.get("ok", false):
		_fail_stage(STAGE_OLDER, str(page.get("code", CODE_HISTORY_INVALID)))
		return
	var saved: Dictionary = page.get("saved", {})
	_apply_saved(saved)
	_emit_removed(saved)
	_next_end = int(page.get("data", {}).get("start", 0))
	_state["has_older"] = _next_end > 0
	_finish_older(_messages_of(page.get("data", {}).get("rows", [])))


func _load_page_async(end_index: int, direction: String, generation: int, after: int = 0) -> Dictionary:
	if not _is_current(generation):
		return _failure(CODE_CANCELLED)
	var count := Policy.get_page_size()
	var response: Dictionary = await _fetcher.fetch_async(_session.duplicate(true), after, end_index, count, "desc")
	if not _is_current(generation):
		return _failure(CODE_CANCELLED)
	var page := _validated(response, end_index, count, after)
	if not page.get("ok", false):
		return page
	var saved := await _persist_async(page.data.page, direction, count, after)
	if not _is_current(generation):
		return _failure(CODE_CANCELLED)
	if not _can_display(saved):
		return saved
	page["saved"] = saved
	return page


func _finish_older(messages: Array) -> void:
	_remember(messages, true)
	if not messages.is_empty() and messages[0].has("index"):
		_next_end = mini(_next_end, int(messages[0].get("index")) - 1)
	_state["has_older"] = _next_end > 0
	_state[STAGE_OLDER] = STATUS_IDLE if _state.get("has_older") else STATUS_EXHAUSTED
	_notify()
	older_page_received.emit(_typed(messages))


func _exhaust_older() -> void:
	_state[STAGE_OLDER] = STATUS_EXHAUSTED
	_state["has_older"] = false
	_notify()


func _persist_async(page: Dictionary, direction: String, page_size: int, after: int) -> Dictionary:
	if not _is_open or _persistence == null:
		return _storage_unavailable()
	return await (
		_persistence
		. save_page_async(
			page,
			{
				"direction": direction,
				"after_index": after,
				"through_index": int(page.get("covered_range", {}).get("through_index")),
				"page_size": page_size,
			}
		)
	)


func _apply_saved(saved: Dictionary) -> void:
	if saved.get("data", {}).has("baseline_index"):
		_baseline_index = int(saved.get("data", {}).get("baseline_index"))


func _emit_removed(saved: Dictionary) -> void:
	var removed: Array[String] = []
	removed.assign(saved.get("data", {}).get("removed", []))
	if not removed.is_empty():
		delivery_reconciled.emit(removed)


func _validated(response: Dictionary, end_index: int, count: int = -1, after: int = 0) -> Dictionary:
	if not response.get("ok"):
		return _failure(str(response.get("code")))
	var data: Dictionary = response.get("data", {})
	if str(data.get("history_epoch", "")) != str(_session.get("history_epoch", "")):
		return _failure(CODE_HISTORY_EPOCH_MISMATCH)
	var limit := Policy.get_page_size() if count < 0 else count
	if not Validator.is_valid_page(data, str(_session.get("history_epoch")), end_index, limit, after):
		return _failure(CODE_HISTORY_INVALID)
	var rows: Array = data.get("items")
	if not _valid_rows(rows):
		return _failure(CODE_HISTORY_INVALID)
	return {
		"ok": true,
		"code": CODE_OK,
		"data": {"rows": rows, "start": int(data.get("covered_range", {}).get("after_index")), "page": data}
	}


func _valid_rows(rows: Array) -> bool:
	for row in rows:
		if not _valid_row(row):
			return false
	return true


func _valid_row(row: Variant) -> bool:
	if not row is Dictionary or not row.get("uuid") is String:
		return false
	if str(row.get("uuid", "")).is_empty() or not Validator.is_valid_timestamp(row.get("timestamp")):
		return false
	if not str(row.get("source", "")) in MESSAGE_SOURCES:
		return false
	if not str(row.get("type", "")) in MESSAGE_TYPES:
		return false
	if str(row.get("type")) in MEDIA_TYPES:
		return true
	return row.get("content") is String


func _messages_of(rows: Array) -> Array:
	var messages: Array = []
	for row in rows:
		(
			messages
			. append(
				{
					"id": str(row.get("uuid")),
					"id_source": "server",
					"role": "assistant" if str(row.get("source")) == "agent" else str(row.get("source")),
					"text": "" if str(row.get("type")) == "image" else str(row.get("content", "")),
					"type": str(row.get("type")),
					"timestamp": row.get("timestamp", 0),
					"history": true,
					"status": "received",
					"code": "",
					"index": int(row.get("index")),
					"history_epoch": str(_session.get("history_epoch")),
					"user_id": str(_session.get("user_id")),
					"character_id": str(_session.get("character_id")),
					"media": row.get("media", []).duplicate(true),
				}
			)
		)
	return messages


func _remember(messages: Array, should_track_oldest: bool, allow_overlap: bool = false) -> void:
	for message in messages:
		if _seen.has(str(message.get("id"))) and not allow_overlap:
			_state["has_gap"] = true
		_seen[str(message.get("id", ""))] = true
	_state["count"] = _seen.size()
	if should_track_oldest and not messages.is_empty():
		_oldest_id = str(messages[0].get("id"))


func _release_boundary_once() -> void:
	if _has_boundary_released:
		return
	_has_boundary_released = true
	send_boundary_released.emit()


func _empty() -> Dictionary:
	return {
		"storage": STATUS_CLOSED if _persistence == null else STATUS_OPENING,
		STAGE_INITIAL: HistoryPhase.IDLE,
		STAGE_CATCHUP: STATUS_IDLE,
		STAGE_OLDER: STATUS_IDLE,
		"has_older": false,
		"has_gap": false,
		"code": "",
		"is_paused": false,
		"is_joined": false,
		"has_baseline": false,
		"next_end": -1,
		"count": 0,
		"history_epoch": "",
		"through_index": -1,
	}


func _notify() -> void:
	if _is_exiting:
		return
	_state["next_end"] = _next_end
	_logger.record_as(
		"business",
		"history_state",
		{
			"storage": _state.get("storage"),
			STAGE_INITIAL: HistoryPhase.keys()[int(_state.get(STAGE_INITIAL, HistoryPhase.IDLE))].to_lower(),
			STAGE_CATCHUP: _state.get(STAGE_CATCHUP),
			STAGE_OLDER: _state.get(STAGE_OLDER),
			"code": _state.get("code"),
			"count": _state.get("count"),
			"next_end": _next_end,
			"reason": "history",
			"phase": STATUS_RUNNING,
			"level": ModuleLogger.LEVEL_WARN if _state.get("code") not in ["", CODE_OK] else ModuleLogger.LEVEL_INFO
		}
	)
	state_changed.emit(get_state())
	if _check_pending and not _busy():
		_check_latest_async.call_deferred(_generation)


func _typed(messages: Array) -> Array[Dictionary]:
	var typed: Array[Dictionary] = []
	for message in messages:
		if message is Dictionary:
			typed.append(message)
	return typed


func _storage_unavailable() -> Dictionary:
	var result := Result.fail(CODE_STORAGE_UNAVAILABLE, "History database is not open")
	result["persisted"] = false
	return result


func _can_display(saved: Dictionary) -> bool:
	return saved.get("ok") or (not _is_open and saved.get("code") == CODE_STORAGE_UNAVAILABLE)


func _is_current(generation: int) -> bool:
	return generation == _generation and is_inside_tree() and not _session.is_empty()


func _begin_sync_round() -> int:
	_generation += 1
	_fetcher.cancel()
	_is_resync_queued = false
	_checking = false
	_check_failed = false
	_state[STAGE_OLDER] = STATUS_IDLE
	_state[STAGE_CATCHUP] = STATUS_IDLE
	return _generation
