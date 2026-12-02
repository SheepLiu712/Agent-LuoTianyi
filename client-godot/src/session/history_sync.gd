extends Node
const Character = preload("res://src/domain/character.gd")
## 历史同步控制器：本地优先、单请求分页、写失败停游标。
## 只做编排：谁先显示、补到哪停、失败怎么报。落地与网络分别由
## MessagePersistence 与 HistoryFetcher 负责，因此这里既没有 SQL 也没有 HTTP。

signal page_received(messages: Array[Dictionary])
signal older_page_received(messages: Array[Dictionary])
signal local_history_loaded(messages: Array[Dictionary])
signal delivery_reconciled(ids: Array)
signal send_boundary_released
signal state_changed(state: Dictionary)
## 服务端历史状态校验通过、得到（或换成）新的历史版本时发出；stop() 后发出空版本。
## character_id 是这份历史所属的角色，媒体接口要和 history_epoch 一起带上。
signal history_epoch_changed(epoch: String, character_id: String)

const Result = preload("res://src/domain/result.gd")
const Policy = preload("res://src/session/history_sync_policy.gd")
const Fetcher = preload("res://src/session/history_fetcher.gd")
const Contract = preload("res://src/storage/history_page_contract.gd")

const LEGACY_PHASES := {
	"failed": "first_failed",
	"skipped": "skipped",
	"loading": "first_loading",
	"ready": "complete",
}

var _fetcher: Node
var _persistence: RefCounted
var _logger: RefCounted
var _session: Dictionary = {}
var _generation := 0
var _state: Dictionary = {}
var _boundary_released := false
var _next_end := -1
var _oldest_id := ""
var _seen: Dictionary = {}
var _baseline_index := -1
var _join_target := -1
var _open := false
var _older_wanted := false
var _through_index := -1
var _announced_epoch := ""
## 本轮同步是否已因版本冲突自动重新同步过；每轮同步结束（不论成败）、手动重试或停止时复位。
var _conflict_resynced := false
## resync() 已安排、还没开始执行。
var _resync_queued := false


func _init(source: Node, persistence: RefCounted, logger: RefCounted, _legacy_reconcile_source: Node = null) -> void:
	_persistence = persistence
	_logger = logger
	_fetcher = _build_fetcher(source)
	_state = _empty()


func _build_fetcher(source: Node) -> Node:
	var fetcher: Node = source if source.has_method("fetch") else Fetcher.new(source)
	if fetcher.get_parent() == null:
		add_child(fetcher)
	return fetcher


func start(session: Dictionary) -> void:
	stop()
	_session = session.duplicate(true)
	_state.initial = "loading"
	_state.storage = "opening" if _persistence != null else "closed"
	_notify()
	_bootstrap.call_deferred(_generation)


func stop() -> void:
	_generation += 1
	if _fetcher != null:
		_fetcher.cancel()
	_session.clear()
	_seen.clear()
	_next_end = -1
	_oldest_id = ""
	_baseline_index = -1
	_join_target = -1
	_open = false
	_boundary_released = false
	_older_wanted = false
	_through_index = -1
	_conflict_resynced = false
	_resync_queued = false
	_state = _empty()
	_announce_epoch()
	_notify()


func get_state() -> Dictionary:
	var state := _state.duplicate(true)
	state.phase = _legacy_phase()
	state.incomplete = bool(state.has_gap)
	state.start_index = _next_end
	return state


## 当前历史版本；拿到服务端历史状态之前、以及 stop() 之后为空字符串。
func get_history_epoch() -> String:
	return str(_session.get("history_epoch", ""))


## 手动重试：版本冲突的自动重新同步机会也一并恢复。
func retry() -> void:
	_conflict_resynced = false
	if str(_state.code) == "HISTORY_EPOCH_MISMATCH":
		_restart_initial.call_deferred(_generation)
		return
	if _state.initial == "failed":
		_restart_initial.call_deferred(_generation)
		return
	if _state.older == "failed":
		load_older()
		return
	if _state.catchup == "failed":
		_catchup.call_deferred(_generation)


## Server pushed a committed row. Persist it before the visible timeline advances,
## then let the session merge the event into its in-memory window.
func apply_committed(payload: Dictionary) -> Dictionary:
	var item: Dictionary = payload.get("item", {})
	var epoch := str(payload.get("history_epoch", ""))
	if item.is_empty() or epoch.is_empty():
		return _failure("HISTORY_INVALID")
	if str(_session.get("history_epoch", "")) != epoch:
		resync()
		return _failure("HISTORY_EPOCH_MISMATCH")
	item.history_epoch = epoch
	var saved := _storage_unavailable()
	if not _open:
		_state.code = str(saved.code)
	if _open and _persistence != null:
		saved = await _persistence.apply_committed(item, epoch)
		if not saved.ok:
			_state.code = str(saved.code)
			_notify()
			return saved
	_through_index = maxi(_through_index, int(item.get("index", -1)))
	_session.latest_index = maxi(int(_session.get("latest_index", 0)), int(item.get("index", 0)))
	_session.history_epoch = epoch
	_state.history_epoch = epoch
	_state.through_index = _through_index
	var removed: Array = saved.get("data", {}).get("removed", [])
	if not removed.is_empty():
		delivery_reconciled.emit(removed)
	_notify()
	return saved


## 历史已在服务端改变（history.changed、推送或发送被拒时版本不一致）：重新拉历史状态和首屏。
## 同一帧里的多次请求（例如几条排队消息先后被拒）合并成一次，避免两轮同步抢同一个请求通道。
func resync() -> void:
	if _resync_queued:
		return
	_resync_queued = true
	_run_resync.call_deferred(_generation)


func _run_resync(generation: int) -> void:
	_resync_queued = false
	if generation != _generation:
		return
	await _restart_initial(generation)


func skip() -> void:
	if _state.initial != "failed":
		return
	_state.initial = "skipped"
	_state.code = ""
	_notify()
	_release_boundary_once()


## 存储损坏时的显式恢复：重建库后重新拉首屏，不假装旧数据仍在。
func reset_storage() -> void:
	if _persistence == null:
		return
	var generation := _generation
	_state.storage = "resetting"
	_notify()
	var result: Dictionary = await _persistence.reset_scope()
	if generation != _generation:
		return
	if not result.ok:
		_state.storage = "unavailable"
		_state.code = str(result.get("code", "CACHE_RESET_FAILED"))
		_notify()
		return
	_open = false
	_state.storage = "ready"
	_state.code = ""
	var opened := await _open_storage(generation)
	if generation != _generation or not opened:
		return
	await _restart_initial(generation)


func load_older() -> void:
	if _state.initial != "ready" or _state.older == "loading":
		return
	# catchup 与上翻共用 fetcher：先记下意图，等补齐结束后再读本地或发网络页。
	if _state.catchup == "running":
		_older_wanted = true
		return
	_load_older.call_deferred(_generation)


func pause_catchup(paused: bool) -> void:
	_state.paused = paused
	_notify()


func _bootstrap(generation: int) -> void:
	var opened := await _open_storage(generation)
	if generation != _generation:
		return
	# 先展示本地窗口：服务端 state 失败时仍可离线阅读，并保留已有基线。
	if opened:
		await _restore_local(generation)
	var summary := await _refresh_state(generation)
	if generation != _generation:
		return
	if not summary.ok:
		_fail_initial(str(summary.code))
		return
	if generation != _generation:
		return
	await _fetch_initial(generation, false)
	if generation != _generation or _state.initial != "ready":
		return
	await _catchup(generation)


func _restart_initial(generation: int) -> void:
	await _fetch_initial(generation)
	if generation != _generation or _state.initial != "ready":
		return
	await _catchup(generation)


## 存储打不开是降级而不是登录失败：继续走网络首屏。
func _open_storage(generation: int) -> bool:
	if _persistence == null:
		return false
	var root := str(_session.get("history_root", ""))
	var scope := str(_session.get("scope", ""))
	if root.is_empty() or scope.is_empty():
		_state.storage = "unavailable"
		_log_open_failure("INVALID_CONFIG", "history_root or scope missing")
		return false
	var result: Dictionary = await _persistence.open_scope(root, scope)
	if generation != _generation:
		return false
	if not result.ok:
		_state.storage = "unavailable"
		_state.code = str(result.code)
		_log_open_failure(str(result.code), str(result.get("detail", "Local SQLite database failed to open")))
		return false
	# ScopeSession 会复用已打开的连接；游标必须以库里的最新值为准，
	# 不能沿用上一次登录缓存的 open 元数据。
	var state: Dictionary = await _persistence.read_sync_state()
	if generation != _generation:
		return false
	if not state.ok:
		_state.storage = "unavailable"
		_state.code = str(state.code)
		_log_open_failure(str(state.code), "sync state could not be read")
		return false
	_open = true
	_state.storage = "ready"
	_next_end = int(state.data.meta.get("next_end", -1))
	_baseline_index = int(state.data.meta.get("baseline_index", -1))
	_join_target = _baseline_index
	_state.has_baseline = _baseline_index >= 0
	return true


func _log_open_failure(code: String, detail: String) -> void:
	_logger.record_as("storage", "history_storage_unavailable", {
		"scope":"sqlite", "operation":"open_scope", "outcome":"failure", "duration_ms":0,
		"code":code, "phase":"failed", "level":"ERROR", "detail":detail})


func _restore_local(generation: int) -> void:
	var result: Dictionary = await _persistence.read_latest(Policy.get_page_size())
	if generation != _generation or not result.ok:
		return
	var messages: Array = result.data.get("messages", [])
	if messages.is_empty():
		return
	_oldest_id = str(messages[0].id)
	local_history_loaded.emit(_typed(messages))
	# 本地尾部非空不等于服务端基线已知：只有持久化过基线时才允许先发送。
	if _state.has_baseline:
		_release_boundary_once()


func _fetch_initial(generation: int, refresh_state: bool = true) -> void:
	_state.initial = "loading"
	_notify()
	if refresh_state:
		var summary := await _refresh_state(generation)
		if generation != _generation:
			return
		if not summary.ok:
			_fail_initial(str(summary.code))
			return
	var count := Policy.get_page_size()
	var response: Dictionary = await _fetcher.fetch(_session, 0, _through_index, count, "desc")
	if generation != _generation:
		return
	var page := _validated(response, _through_index, count)
	if not page.ok:
		_fail_initial(str(page.code))
		return
	var saved := await _persist(page.data.page, "initial")
	if generation != _generation:
		return
	if not _can_display(saved):
		_fail_initial(str(saved.code))
		return
	_complete_initial(page, saved)


func _complete_initial(page: Dictionary, saved: Dictionary) -> void:
	var previous_baseline := _join_target
	_apply_saved(saved)
	_join_target = previous_baseline
	_next_end = int(page.data.start)
	_state.has_baseline = _baseline_index >= 0
	_state.joined = previous_baseline < 0 or _next_end <= previous_baseline
	_state.has_older = _next_end > 0
	_state.initial = "ready"
	_state.code = "" if saved.ok or not _open else str(saved.code)
	_notify()
	var messages := _messages_of(page.data.rows)
	_remember(messages, true)
	_emit_removed(saved)
	page_received.emit(_typed(messages))
	_release_boundary_once()


func _refresh_state(generation: int) -> Dictionary:
	var response: Dictionary = await _fetcher.fetch_state(_session)
	if generation != _generation or not response.ok:
		return response
	var summary: Dictionary = response.data
	if not _valid_summary(summary):
		return _failure("HISTORY_INVALID")
	var changed := str(_session.get("history_epoch", "")) != str(summary.history_epoch)
	if _open:
		var saved: Dictionary = await _persistence.apply_history_state(summary)
		if generation != _generation or not saved.ok:
			return saved
		changed = bool(saved.data.epoch_changed)
	if changed:
		_reset_epoch_progress()
	_session.merge(summary, true)
	_through_index = int(summary.latest_index)
	_state.history_epoch = str(summary.history_epoch)
	_state.through_index = _through_index
	_announce_epoch()
	return {"ok": true, "code": "OK", "data": summary}


func _announce_epoch() -> void:
	var epoch := get_history_epoch()
	if epoch == _announced_epoch:
		return
	_announced_epoch = epoch
	history_epoch_changed.emit(epoch, str(_session.get("character_id", "")))


func _valid_summary(summary: Dictionary) -> bool:
	for key in ["user_id", "character_id", "history_epoch"]:
		if not summary.get(key) is String or str(summary[key]).strip_edges().is_empty():
			return false
	if str(summary.character_id) != str(_session.get("character_id", Character.DEFAULT_ID)):
		return false
	return Contract.valid_index(summary.get("latest_index"))


func _reset_epoch_progress() -> void:
	_fetcher.cancel()
	var restored := not _oldest_id.is_empty()
	_seen.clear()
	_next_end = -1
	_baseline_index = -1
	_join_target = -1
	_oldest_id = ""
	_state.has_gap = false
	_state.has_baseline = false
	_state.joined = false
	_state.older = "idle"
	_state.catchup = "idle"
	_state.count = 0
	if restored:
		local_history_loaded.emit(_typed([]))


func _fail_initial(code: String) -> void:
	if _resync_on_conflict("initial", code):
		return
	_state.initial = "failed"
	_state.code = code
	_notify()
	# 首屏失败时保持发送等待：只有重试成功或用户显式跳过才释放 boundary，
	# 避免在历史基线未知时先把消息发出去、随后分页无法正确对账。


## 补齐或上翻失败：stage 是 "catchup" 或 "older"。
func _fail_stage(stage: String, code: String) -> void:
	if _resync_on_conflict(stage, code):
		return
	_state[stage] = "failed"
	_state.code = code
	_notify()


## 历史版本冲突（服务端 409，或页内版本与当前版本不一致）：自动重新同步一次。
## 重新同步后仍冲突时只写 ERROR 日志，状态照常标为失败，界面保留手动重试、不弹窗。
## 返回 true 表示已安排重新同步，调用方不再标记失败。
## 返回 false 时这一轮同步就此失败结束（不论原因），自动重新同步的机会随之恢复，
## 否则重新同步因断网等原因失败后，同一会话里之后的冲突都不会再自动重新同步。
func _resync_on_conflict(stage: String, code: String) -> bool:
	if code == "HISTORY_EPOCH_MISMATCH" and not _conflict_resynced:
		_conflict_resynced = true
		# 补齐和上翻不能停在进行中，否则重新同步后 load_older 会一直被挡住。
		if stage != "initial":
			_state[stage] = "idle"
		_restart_initial.call_deferred(_generation)
		return true
	if code == "HISTORY_EPOCH_MISMATCH":
		_log_unresolved_conflict(stage)
	_conflict_resynced = false
	return false


func _log_unresolved_conflict(stage: String) -> void:
	_logger.record_as("business", "history_state", {
		"code":"HISTORY_EPOCH_MISMATCH", "phase":"failed", "level":"ERROR", "outcome":"failure",
		"operation":stage, "reason":"history",
		"detail":"history epoch still conflicts after one automatic resync"})


func _catchup(generation: int) -> void:
	while generation == _generation and Policy.continue_catchup(_catchup_facts()):
		_state.catchup = "running"
		_notify()
		var count := Policy.get_page_size()
		var response: Dictionary = await _fetcher.fetch(_session, 0, _next_end, count, "desc")
		if generation != _generation:
			return
		var page := _validated(response, _next_end, count)
		if not page.ok:
			_fail_stage("catchup", str(page.code))
			return
		var saved := await _persist(page.data.page, "catchup")
		if generation != _generation:
			return
		if not _can_display(saved):
			_fail_stage("catchup", str(saved.code))
			return
		_apply_saved(saved)
		_emit_removed(saved)
		_next_end = int(page.data.start)
		_state.has_older = _next_end > 0
		if _joined(_next_end):
			_state.joined = true
	_settle_catchup()


func _catchup_facts() -> Dictionary:
	return {
		"paused": bool(_state.paused),
		"joined": bool(_state.joined),
		"has_baseline": bool(_state.has_baseline),
		"next_end": _next_end,
	}


## 追平页压住上次基线索引即与既有历史接合。
func _joined(start: int) -> bool:
	return _join_target < 0 or start <= _join_target


func _settle_catchup() -> void:
	if _state.catchup != "failed" and _state.has_baseline and not _state.joined:
		_state.has_gap = true
	_state.catchup = "failed" if _state.catchup == "failed" else "done"
	_conflict_resynced = false
	_notify()
	if _older_wanted and _state.older == "idle":
		_older_wanted = false
		_load_older.call_deferred(_generation)


func _load_older(generation: int) -> void:
	_state.older = "loading"
	_notify()
	var local := await _read_local_older(generation)
	if generation != _generation:
		return
	var messages: Array = local.get("data", {}).get("messages", [])
	if not messages.is_empty():
		_finish_older(messages)
		return
	if _next_end <= 0:
		_exhaust_older()
		return
	await _fetch_older(generation)


## 本地还有连续记录时直接读库；存在缺口时不读本地，避免跨缺口伪装连续。
func _read_local_older(generation: int) -> Dictionary:
	var unusable := not _open or _oldest_id.is_empty()
	if unusable:
		return {"ok": false, "code": "STORAGE_UNAVAILABLE", "data": {}}
	var result: Dictionary = await _persistence.read_before(_oldest_id, Policy.get_page_size())
	return result if generation == _generation else {"ok": false, "code": "CANCELLED", "data": {}}


func _fetch_older(generation: int) -> void:
	var count := Policy.get_page_size()
	var response: Dictionary = await _fetcher.fetch(_session, 0, _next_end, count, "desc")
	if generation != _generation:
		return
	var page := _validated(response, _next_end, count)
	if not page.ok:
		_fail_stage("older", str(page.code))
		return
	var saved := await _persist(page.data.page, "older")
	if generation != _generation:
		return
	if not _can_display(saved):
		_fail_stage("older", str(saved.code))
		return
	_apply_saved(saved)
	_emit_removed(saved)
	_next_end = int(page.data.start)
	_state.has_older = _next_end > 0
	_finish_older(_messages_of(page.data.rows))


func _finish_older(messages: Array) -> void:
	_remember(messages, true)
	if not messages.is_empty() and messages[0].has("index"):
		_next_end = mini(_next_end, int(messages[0].index) - 1)
	_state.has_older = _next_end > 0
	_state.older = "idle" if _state.has_older else "exhausted"
	_notify()
	older_page_received.emit(_typed(messages))


func _exhaust_older() -> void:
	_state.older = "exhausted"
	_state.has_older = false
	_notify()


func _persist(page: Dictionary, direction: String) -> Dictionary:
	if not _open or _persistence == null:
		return _storage_unavailable()
	return await _persistence.save_page(
		page,
		{"direction": direction, "through_index": int(page.covered_range.through_index)}
	)


func _apply_saved(saved: Dictionary) -> void:
	if saved.data.has("baseline_index"):
		_baseline_index = int(saved.data.baseline_index)


func _emit_removed(saved: Dictionary) -> void:
	var removed: Array = saved.get("data", {}).get("removed", [])
	if not removed.is_empty():
		delivery_reconciled.emit(removed)


func _validated(response: Dictionary, end_index: int, count: int = -1) -> Dictionary:
	if not response.ok:
		return _failure(str(response.code))
	var data: Dictionary = response.data
	if str(data.get("history_epoch", "")) != str(_session.get("history_epoch", "")):
		return _failure("HISTORY_EPOCH_MISMATCH")
	var limit := Policy.get_page_size() if count < 0 else count
	if not Contract.valid_page(data, str(_session.history_epoch), end_index, limit):
		return _failure("HISTORY_INVALID")
	var rows: Array = data.items
	if not _valid_rows(rows):
		return _failure("HISTORY_INVALID")
	return {"ok": true, "code": "OK", "data": {"rows": rows, "start": int(data.covered_range.after_index), "page": data}}


func _valid_rows(rows: Array) -> bool:
	for row in rows:
		if not _valid_row(row):
			return false
	return true


func _valid_row(row: Variant) -> bool:
	if not row is Dictionary or not row.get("uuid") is String:
		return false
	if str(row.get("uuid", "")).is_empty():
		return false
	if not str(row.get("source", "")) in ["agent", "user", "system"]:
		return false
	if not str(row.get("type", "")) in ["text", "image", "sing", "cmd", "audio", "call", "voice_call"]:
		return false
	if str(row.get("type")) in ["image", "audio", "call", "voice_call"]:
		return true
	return row.get("content") is String


func _messages_of(rows: Array) -> Array:
	var messages: Array = []
	for row in rows:
		messages.append({
			"id": str(row.uuid),
			"id_source": "server",
			"role": "assistant" if str(row.source) == "agent" else str(row.source),
			"text": "" if str(row.type) == "image" else str(row.get("content", "")),
			"type": str(row.type),
			"timestamp": row.timestamp,
			"history": true,
			"status": "received",
			"code": "",
			"index": int(row.index),
			"history_epoch": str(_session.history_epoch),
			"user_id": str(_session.user_id),
			"character_id": str(_session.character_id),
			"media": row.get("media", []).duplicate(true),
		})
	return messages


func _remember(messages: Array, track_oldest: bool) -> void:
	for message in messages:
		if _seen.has(str(message.id)):
			_state.has_gap = true
		_seen[str(message.id)] = true
	_state.count += messages.size()
	if track_oldest and not messages.is_empty():
		_oldest_id = str(messages[0].id)


func _release_boundary_once() -> void:
	if _boundary_released:
		return
	_boundary_released = true
	send_boundary_released.emit()


func _empty() -> Dictionary:
	return {
		"storage": "closed" if _persistence == null else "opening",
		"initial": "idle", "catchup": "idle", "older": "idle",
		"has_older": false, "has_gap": false, "unsaved": 0, "code": "",
		"paused": false, "joined": false, "has_baseline": false,
		"next_end": -1, "count": 0,
		"history_epoch": "", "through_index": -1,
	}


func _legacy_phase() -> String:
	if _state.initial == "idle":
		return "idle"
	if _state.catchup == "failed" or _state.older == "failed":
		return "failed"
	return str(LEGACY_PHASES.get(str(_state.initial), "complete"))


func _notify() -> void:
	_state.next_end = _next_end
	_logger.record_as("business", "history_state", {
		"storage": _state.storage, "initial": _state.initial,
		"catchup": _state.catchup, "older": _state.older,
		"code": _state.code, "count": _state.count, "next_end": _next_end, "reason":"history",
		"phase":"running", "level":"WARN" if _state.code not in ["", "OK"] else "INFO"})
	state_changed.emit(get_state())


func _typed(messages: Array) -> Array[Dictionary]:
	var typed: Array[Dictionary] = []
	for message in messages:
		if message is Dictionary:
			typed.append(message)
	return typed


func _exit_tree() -> void:
	stop()


static func _failure(code: String) -> Dictionary:
	return Result.fail(code)


func _storage_unavailable() -> Dictionary:
	var result := Result.fail("STORAGE_UNAVAILABLE", "History database is not open")
	result.persisted = false
	return result


func _can_display(saved: Dictionary) -> bool:
	return saved.ok or (not _open and saved.code == "STORAGE_UNAVAILABLE")
