extends SceneTree
## 历史时间戳回归：服务端 ISO 时间可能带小数秒，不能因此拒绝整页。

const Validator = preload("res://src/storage/history_page_validator.gd")

var _failures := 0


func _initialize() -> void:
	call_deferred("_run")


func _check(ok: bool, message: String) -> void:
	if ok:
		print("PASS: ", message)
		return
	_failures += 1
	print("FAIL: ", message)


func _run() -> void:
	_check(
		Validator.is_valid_timestamp("2026-12-03 14:45:42"),
		"second-precision timestamp is accepted",
	)
	_check(
		Validator.is_valid_timestamp("2026-12-03 14:45:42.123456"),
		"timestamp with microseconds is accepted",
	)
	_check(
		Validator.is_valid_timestamp("2026-12-03T14:45:42.1"),
		"timestamp with short fraction is accepted",
	)
	_check(
		not Validator.is_valid_timestamp("2026-02-30 14:45:42"),
		"invalid calendar day is rejected",
	)
	_check(
		not Validator.is_valid_timestamp("2026-12-03 14:45:42.1234567"),
		"over-precise fraction is rejected",
	)
	var page := {
		"history_epoch": "epoch-1",
		"snapshot_latest_index": 1,
		"items": [
			{
				"index": 1,
				"timestamp": "2026-12-03 14:45:42.123456",
				"uuid": "uuid-1",
				"source": "agent",
				"type": "text",
				"content": "hello",
				"media": [],
			},
		],
		"covered_range": {"after_index": 0, "through_index": 1},
		"has_more": false,
		"next_boundary": null,
	}
	_check(
		Validator.is_valid_page(page, "epoch-1", 1, 30),
		"history page with fractional timestamp is valid",
	)
	print("RESULT: ", "PASS" if _failures == 0 else "FAIL")
	quit(0 if _failures == 0 else 1)
