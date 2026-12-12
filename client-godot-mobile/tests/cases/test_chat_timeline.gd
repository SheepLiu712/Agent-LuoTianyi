extends "res://tests/support/test_case.gd"

const Fixtures = preload("res://tests/support/test_fixtures.gd")
const ChatTimeline = preload("res://src/history/chat_timeline.gd")
const HistoryApi = preload("res://src/history/history_api.gd")

var _timeline: ChatTimeline


func case_name() -> String:
	return "chat_timeline"


func run() -> void:
	var fixture: Variant = Fixtures.load_json("history.json")
	if not (fixture is Dictionary):
		check(false, "history.json fixture missing")
		return
	var expected: Dictionary = fixture.get("expected", {})
	_test_pages(fixture, expected)
	_test_pending()
	_test_legacy_ack()
	_test_isolation(fixture)
	_test_epoch_change(fixture)


func _test_pages(fixture: Dictionary, expected: Dictionary) -> void:
	_timeline = ChatTimeline.new()
	_timeline.reset("https://srv|alice|char-1", "char-1")
	var applied: Dictionary = _timeline.apply_state(fixture.get("initial_state", {}))
	check(bool(applied.get("ok", false)), "initial state applies")
	check(not bool(applied.get("cleared", false)), "first state does not clear rows")
	equal(_timeline.latest_index(), 9, "state latest index")
	equal(_timeline.epoch(), "epoch-a", "state epoch")

	var latest_page: Dictionary = _page(fixture, "latest_screen")
	var merged: Dictionary = _timeline.merge_page(latest_page)
	check(bool(merged.get("ok", false)), "latest screen merges")
	array_equal(_indexes(), [5, 6, 7, 8, 9], "latest screen order")
	equal(_timeline.items().size(), 5, "latest screen size")
	equal(_timeline.oldest_index(), 5, "oldest index after latest screen")

	_timeline.merge_page(_page(fixture, "older_page"))
	array_equal(
		_indexes(),
		_ints(expected.get("after_initial_and_older", {}).get("indexes", [])),
		"older page prepends without reordering"
	)
	equal(_timeline.oldest_index(), 1, "oldest index after older page")

	var before := _timeline.items().size()
	var replay: Dictionary = _timeline.merge_page(latest_page)
	equal(_timeline.items().size(), before, "replayed page does not duplicate")
	equal(_timeline.latest_index(), 9, "replay keeps latest index")

	var stale: Dictionary = _timeline.merge_page(_page(fixture, "stale_older_page_replay"))
	check(bool(stale.get("ok", false)), "stale page is accepted idempotently")
	equal(_row_by_uuid("uuid-3").get("content", ""), "消息 3", "stale page cannot rewrite content")
	equal(
		_timeline.items().size(),
		before,
		"stale page cannot duplicate rows"
	)
	var stale_timestamp := int(_row_by_uuid("uuid-3").get("timestamp", 0))
	var expected_stamp := int(
		Time.get_unix_time_from_datetime_string("2026-12-13T00:00:03") * 1000.0
	)
	equal(stale_timestamp, expected_stamp, "stale page cannot rewrite timestamp")

	_timeline.merge_page(_page(fixture, "catch_up_after_reconnect"))
	array_equal(
		_indexes(),
		_ints(expected.get("after_catch_up", {}).get("indexes", [])),
		"reconnect catch-up fills the gap"
	)
	equal(_timeline.latest_index(), 13, "catch-up advances the latest index")

	for notice in fixture.get("live_notices", []):
		var frame: Dictionary = notice.get("frame", {})
		_timeline.apply_notice(frame.get("payload", {}))
	array_equal(
		_indexes(),
		_ints(expected.get("after_live_notices", {}).get("indexes", [])),
		"live notices merge in index order"
	)
	equal(
		_row_by_uuid("uuid-5").get("content", ""),
		str(expected.get("after_live_notices", {}).get("content_at_5", "")),
		"live edit replaces content"
	)
	var live_stamp := int(_row_by_uuid("uuid-5").get("timestamp", 0))
	var expected_live_stamp := int(
		Time.get_unix_time_from_datetime_string("2026-12-13T00:00:05") * 1000.0
	)
	equal(live_stamp, expected_live_stamp, "live notice fills the timestamp")
	equal(_timeline.latest_index(), 16, "history.changed advances the target")

	_timeline.merge_page(_page(fixture, "catch_up_after_live_gap"))
	array_equal(
		_indexes(),
		_ints(expected.get("after_reconnect_catch_up", {}).get("indexes", [])),
		"post-notice catch-up converges to the full range"
	)


func _test_pending() -> void:
	_timeline = ChatTimeline.new()
	_timeline.reset("https://srv|alice|char-1", "char-1")
	_timeline.apply_state({"history_epoch": "epoch-a", "latest_index": 0, "character_id": "char-1"})
	_timeline.add_local_pending("c-1", "你好")
	var pending := _timeline.items()
	equal(pending.size(), 1, "local echo is visible")
	check(bool(pending[0].get("pending", false)), "local echo is pending")

	var ack: Dictionary = _timeline.apply_ack(
		"c-1", {"ok": true, "message_uuid": "uuid-1", "index": 1}
	)
	check(bool(ack.get("ok", false)), "positive ack applies")
	equal(_row_at(1).get("uuid", ""), "uuid-1", "local echo becomes the server row")
	check(not bool(_row_at(1).get("pending", true)), "acked echo is no longer pending")

	_timeline.add_local_pending("c-2", "再试一次")
	var committed := _timeline.apply_notice({
		"history_epoch": "epoch-a",
		"event_type": "message.committed",
		"item": {
			"uuid": "uuid-2",
			"index": 2,
			"type": "text",
			"source": "user",
			"content": "再试一次",
			"client_request_id": "c-2",
			"timestamp": "2026-12-13T00:00:02Z",
		},
	})
	equal(int(committed.get("reconciled", 0)), 1, "committed notice reconciles the echo")
	equal(_timeline.items().size(), 2, "reconciliation does not duplicate")
	equal(_row_by_request_id("c-2").get("uuid", ""), "uuid-2", "request id points at the server row")

	_timeline.add_local_pending("c-3", "状态未知")
	_timeline.mark_send_uncertain("c-3", "未收到服务端确认")
	var uncertain := _row_by_request_id("c-3")
	check(bool(uncertain.get("uncertain", false)), "missing ack is uncertain, not failed")
	check(not bool(uncertain.get("failed", true)), "uncertain row is not reported as failed")
	_timeline.apply_notice({
		"history_epoch": "epoch-a",
		"event_type": "message.committed",
		"item": {
			"uuid": "uuid-3",
			"index": 3,
			"type": "text",
			"source": "user",
			"content": "状态未知",
			"client_request_id": "c-3",
			"timestamp": "2026-12-13T00:00:03Z",
		},
	})
	check(
		not bool(_row_by_request_id("c-3").get("uncertain", true)),
		"history reconciliation clears the uncertain state"
	)


func _test_legacy_ack() -> void:
	var timeline := ChatTimeline.new()
	timeline.reset("https://srv|alice|char-1", "char-1")
	timeline.apply_state(
		{"history_epoch": "epoch-a", "latest_index": 0, "character_id": "char-1"}
	)
	timeline.add_local_pending("c-legacy", "旧服务端")
	var legacy: Dictionary = timeline.apply_ack(
		"c-legacy", {"message_uuid": "uuid-legacy", "index": 4}
	)
	check(bool(legacy.get("ok", false)), "an ACK without ok is treated as success")
	var legacy_row := _row_in(timeline, "c-legacy")
	equal(legacy_row.get("uuid", ""), "uuid-legacy", "legacy ACK adopts the server row")
	check(not bool(legacy_row.get("pending", true)), "legacy ACK settles the pending echo")
	check(not bool(legacy_row.get("failed", true)), "legacy ACK is not reported as failed")

	timeline.add_local_pending("c-bad", "被拒绝")
	var rejected: Dictionary = timeline.apply_ack(
		"c-bad", {"ok": false, "code": "REJECTED", "message": "服务端拒绝"}
	)
	check(bool(rejected.get("ok", false)), "a rejection still applies to the row")
	var rejected_row := _row_in(timeline, "c-bad")
	check(not bool(rejected_row.get("pending", true)), "a rejected echo is no longer pending")
	check(bool(rejected_row.get("failed", false)), "an explicit ok=false fails the echo")


func _row_in(timeline: ChatTimeline, request_id: String) -> Dictionary:
	for row in timeline.items():
		if str(row.get("client_request_id", "")) == request_id:
			return row
	return {}


func _test_isolation(fixture: Dictionary) -> void:
	var identity: Dictionary = fixture.get("identity", {})
	for case in fixture.get("isolation_cases", []):
		var payload: Dictionary = case.get("payload", {})
		var expected_code := str(case.get("expected_code", ""))
		var kind := str(case.get("kind", ""))
		if kind == "page":
			_timeline = ChatTimeline.new()
			_timeline.reset("https://srv|alice|char-1", "char-1")
			_timeline.apply_state(fixture.get("initial_state", {}))
			var result: Dictionary = _timeline.merge_page(payload)
			equal(str(result.get("code", "")), expected_code, "%s rejects the page" % case.get("name", ""))
		else:
			equal(
				HistoryApi.identity_matches(
					payload,
					str(identity.get("user_id", "")),
					str(identity.get("character_id", ""))
				),
				false,
				"%s is rejected by identity_matches" % case.get("name", "")
			)


func _test_epoch_change(fixture: Dictionary) -> void:
	_timeline = ChatTimeline.new()
	_timeline.reset("https://srv|alice|char-1", "char-1")
	_timeline.apply_state(fixture.get("initial_state", {}))
	_timeline.merge_page(_page(fixture, "latest_screen"))
	var change: Dictionary = fixture.get("epoch_change", {})
	var state: Dictionary = change.get("state", {})
	var result: Dictionary = _timeline.apply_state(state)
	var expected: Dictionary = change.get("expected", {})
	equal(
		bool(result.get("cleared", false)),
		bool(expected.get("cleared", false)),
		"epoch change clears"
	)
	equal(_timeline.items().size(), 0, "epoch change drops stale rows")
	equal(_timeline.epoch(), str(state.get("history_epoch", "")), "new epoch is stored")
	equal(_timeline.latest_index(), int(state.get("latest_index", 0)), "new latest index is stored")


func _page(fixture: Dictionary, name: String) -> Dictionary:
	for entry in fixture.get("pages", []):
		if str(entry.get("name", "")) == name:
			return entry.get("response", {})
	return {}


func _indexes() -> Array:
	var values: Array = []
	for row in _timeline.items():
		values.append(int(row.get("index", 0)))
	return values


func _ints(values: Array) -> Array:
	var converted: Array = []
	for value in values:
		converted.append(int(value))
	return converted


func _row_at(index: int) -> Dictionary:
	for row in _timeline.items():
		if int(row.get("index", 0)) == index:
			return row
	return {}


func _row_by_uuid(uuid: String) -> Dictionary:
	for row in _timeline.items():
		if str(row.get("uuid", "")) == uuid:
			return row
	return {}


func _row_by_request_id(request_id: String) -> Dictionary:
	for row in _timeline.items():
		if str(row.get("client_request_id", "")) == request_id:
			return row
	return {}
