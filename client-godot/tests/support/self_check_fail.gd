extends "res://tests/support/test_harness.gd"


func _run_all() -> void:
	_check(false, "intentional failure for runner self-check")
