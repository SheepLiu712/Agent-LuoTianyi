extends RefCounted
## Minimal assertion base for the headless suite.

var checks := 0
var failures: Array[String] = []


func case_name() -> String:
	return "test"


func run() -> void:
	pass


func check(condition: bool, message: String) -> void:
	checks += 1
	if not condition:
		failures.append(message)


func equal(actual: Variant, expected: Variant, message: String) -> void:
	check(actual == expected, "%s (expected %s, got %s)" % [message, expected, actual])


func array_equal(actual: Array, expected: Array, message: String) -> void:
	check(str(actual) == str(expected), "%s (expected %s, got %s)" % [message, expected, actual])
