extends SceneTree
## Headless suite for the chat.v1 mobile core.
## Run: godot --headless --path client-godot-mobile --script res://tests/test_runner.gd

const CASES := [
	preload("res://tests/cases/test_server_address.gd"),
	preload("res://tests/cases/test_password_encryption.gd"),
	preload("res://tests/cases/test_chat_timeline.gd"),
	preload("res://tests/cases/test_chat_protocol.gd"),
	preload("res://tests/cases/test_account_history_flow.gd"),
	preload("res://tests/cases/test_mobile_layout.gd"),
]


var _started := false


func _initialize() -> void:
	pass


func _process(_delta: float) -> bool:
	if not _started:
		_started = true
		_run_all()
	return false


func _run_all() -> void:
	var total_checks := 0
	var total_failures := 0
	print("chat.v1 mobile suite")
	for case_script in CASES:
		var test_case = case_script.new()
		await test_case.run()
		total_checks += int(test_case.checks)
		total_failures += int(test_case.failures.size())
		print(
			"  %s: %d checks, %d failures"
			% [test_case.case_name(), test_case.checks, test_case.failures.size()]
		)
		for failure in test_case.failures:
			printerr("    - %s: %s" % [test_case.case_name(), failure])
	if total_failures == 0:
		print("PASS (%d checks)" % total_checks)
		quit(0)
		return
	printerr("FAIL (%d failures / %d checks)" % [total_failures, total_checks])
	quit(1)
