extends "res://tests/support/test_harness.gd"

const HistorySync = preload("res://src/session/history_sync.gd")
const ClientLog = preload("res://src/logging/client_log.gd")
const CONFLICT: String = "HISTORY_EPOCH_MISMATCH"

class FakeFetcher extends "res://src/session/history_fetcher.gd":
	var state_calls: int = 0
	var page_calls: int = 0
	var cancel_calls: int = 0
	var state_results: Array[Dictionary] = []
	var page_results: Array[Dictionary] = []
	var delay_next_page: int = 0

	func _init() -> void:
		pass

	func cancel() -> void:
		cancel_calls += 1

	func fetch_state_async(session: Dictionary) -> Dictionary:
		state_calls += 1
		if not state_results.is_empty():
			return state_results.pop_front()
		return {"ok": true, "data": {
			"user_id": "test-user", "character_id": str(session.get("character_id", "")),
			"history_epoch": "epoch-1", "latest_index": 1,
		}}

	func fetch_async(
		_session: Dictionary, _after_index: int, through_index: int,
		_count: int = -1, _direction: String = "desc"
	) -> Dictionary:
		page_calls += 1
		var response: Dictionary = {"ok": true, "data": {
			"history_epoch": "epoch-1", "snapshot_latest_index": through_index,
			"covered_range": {"after_index": 0, "through_index": through_index},
			"has_more": false, "next_boundary": null, "items": [],
		}}
		if not page_results.is_empty():
			response = page_results.pop_front()
		var delay: int = delay_next_page
		delay_next_page = 0
		for frame: int in range(delay):
			await get_tree().process_frame
		return response

var _fetcher: FakeFetcher
var _history: HistorySync
var _pages: Array[Array] = []


func _run_all() -> void:
	_fetcher = FakeFetcher.new()
	_history = HistorySync.new(_fetcher, null, ClientLog.new("user://logs-test"))
	_history.page_received.connect(_record_page)
	root.add_child(_history)
	_history.start({"server": "http://127.0.0.1", "username": "test-user", "character_id": "test-character"})
	await _frames(4)
	_eq(_history.get_state().get("initial", -1), HistorySync.HistoryPhase.COMPLETE, "initial scripted fetch succeeds")
	await _same_round_conflicts()
	await _settle_restores_opportunity()
	await _retry_restores_opportunity()
	await _stale_generation_page()
	_history.queue_free()
	await _frames(2)


func _record_page(messages: Array[Dictionary]) -> void:
	_pages.append(messages.duplicate(true))


func _same_round_conflicts() -> void:
	var before: int = _fetcher.state_calls
	var before_pages: int = _fetcher.page_calls
	_check(_history._resync_on_conflict("catchup", CONFLICT), "first conflict schedules automatic resync")
	_check(not _history._resync_on_conflict("catchup", CONFLICT), "second conflict in round cannot schedule resync")
	await _frames(4)
	_eq(_fetcher.state_calls, before + 1, "two consecutive conflicts trigger one state fetch")
	_eq(_fetcher.page_calls, before_pages + 1, "two consecutive conflicts trigger one page fetch")


func _settle_restores_opportunity() -> void:
	var before: int = _fetcher.state_calls
	_check(_history._resync_on_conflict("catchup", CONFLICT), "new round gets first automatic resync")
	_check(_history._has_conflict_resynced, "first conflict consumes resync opportunity")
	_history._settle_catchup()
	_check(not _history._has_conflict_resynced, "settle must reset conflict resync flag (M3)")
	_check(_history._resync_on_conflict("catchup", CONFLICT), "conflict AFTER settle must trigger resync (M3)")
	await _frames(4)
	_eq(_fetcher.state_calls, before + 1, "after-settle conflict fetches new state; superseded generation is ignored")
	_check(not _history._has_conflict_resynced, "successful catchup also restores automatic resync opportunity")


func _retry_restores_opportunity() -> void:
	_fetcher.state_results.append({"ok": false, "code": CONFLICT, "status": 409})
	_fetcher.state_results.append({"ok": false, "code": CONFLICT, "status": 409})
	var before: int = _fetcher.state_calls
	_history.resync()
	await _frames(6)
	_eq(_fetcher.state_calls, before + 2, "two scripted 409 responses stop after one automatic retry")
	_eq(_history.get_state().get("initial", -1), HistorySync.HistoryPhase.FIRST_FAILED, "repeated 409 is visible failure")
	_history._has_conflict_resynced = true
	_history.retry()
	_check(not _history._has_conflict_resynced, "manual retry immediately restores conflict opportunity")
	_check(_history._resync_on_conflict("initial", CONFLICT), "conflict after retry can automatically resync again")
	await _frames(4)
	_eq(_fetcher.state_calls, before + 3, "manual retry and new conflict run only latest generation")
	_eq(
		_history.get_state().get("initial", -1), HistorySync.HistoryPhase.COMPLETE,
		"retry recovers with successful response"
	)


func _stale_generation_page() -> void:
	_fetcher.page_results.append({"ok": true, "data": {
		"history_epoch": "epoch-1", "snapshot_latest_index": 1,
		"covered_range": {"after_index": 0, "through_index": 1},
		"has_more": false, "next_boundary": null, "items": [{
			"uuid": "stale-page-message", "index": 1, "source": "user", "type": "text",
			"content": "must never appear", "timestamp": 1700000000, "media": [],
		}],
	}})
	_fetcher.delay_next_page = 8
	var before: int = _fetcher.page_calls
	var received_before: int = _pages.size()
	_history.resync()
	await _frames(2)
	_eq(_fetcher.page_calls, before + 1, "old generation page request is suspended")
	_history.resync()
	await _frames(12)
	_eq(_fetcher.page_calls, before + 2, "new generation also fetches page")
	_eq(_pages.size(), received_before + 1, "only latest generation emits a history page")
	for page: Array in _pages:
		for message: Dictionary in page:
			_ne(message.get("id", ""), "stale-page-message", "old generation late page is discarded")
	_eq(_history.get_state().get("count", -1), 0, "stale page cannot increment remembered history count")
