extends "res://tests/support/test_harness.gd"

const Policy = preload("res://src/session/history_sync_policy.gd")


func _run_all() -> void:
	var original: int = Policy.get_page_size()
	Policy.set_page_size(50)
	_eq(Policy.get_page_size(), 50, "supported upper page size")
	for size: int in [-1, 0, 29, 31, 49, 51, 10000]:
		Policy.set_page_size(size)
		_eq(Policy.get_page_size(), 50, "unsupported page size %d ignored" % size)
	Policy.set_page_size(30)
	_eq(Policy.get_page_size(), 30, "supported lower page size")
	Policy.set_page_size(original)
	for status: int in [408, 429, 500, 599]:
		_check(Policy.is_retryable("", status), "retryable HTTP %d" % status)
	for status: int in [200, 400, 499, 600]:
		_check(not Policy.is_retryable("", status), "non-retryable HTTP %d" % status)
	_check(not Policy.is_retryable("AUTH_REJECTED", 401), "authentication rejection is final")
	_check(Policy.is_retryable("TIMEOUT", 0), "timeout retries without HTTP status")
	_check(Policy.is_retryable("NETWORK_ERROR", 0), "network failure retries")
	var state: Dictionary = {"is_paused": false, "is_joined": false, "has_baseline": true, "next_end": 1}
	_check(Policy.should_continue_catchup(state), "positive cursor and baseline continue")
	for patch: Dictionary in [
		{"is_paused": true}, {"is_joined": true}, {"has_baseline": false}, {"next_end": 0}, {"next_end": -1},
	]:
		var blocked: Dictionary = state.duplicate(true)
		blocked.merge(patch, true)
		_check(not Policy.should_continue_catchup(blocked), "catchup blocked by %s" % str(patch))
	_check(not Policy.should_continue_catchup({}), "empty state cannot catch up")
