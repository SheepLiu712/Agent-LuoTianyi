extends SceneTree
## JSON 序号判断：Godot 的 JSON 解析把所有数字都解析成 float，序号必须按值判断。

const JsonNumber = preload("res://src/domain/json_number.gd")

var failures: Array[String] = []


func _initialize() -> void:
	_run.call_deferred()


func _run() -> void:
	_case_parsed_numbers()
	_case_rejected_values()
	print("JSON number: ", "PASS" if failures.is_empty() else "FAIL")
	quit(0 if failures.is_empty() else 1)


func _check(condition: bool, label: String) -> void:
	if not condition:
		failures.append(label)
		print("FAIL: ", label)


func _case_parsed_numbers() -> void:
	var parsed: Variant = JSON.parse_string('{"index": 5, "zero": 0, "large": 9007199254740991}')
	_check(parsed is Dictionary and parsed.index is float, "JSON.parse_string yields float numbers")
	_check(JsonNumber.parse_index(parsed.index) == 5, "parsed whole number is an index")
	_check(JsonNumber.parse_index(parsed.zero) == 0, "parsed zero is an index")
	_check(JsonNumber.parse_index(parsed.large) == 9007199254740991, "largest exact float integer is an index")
	_check(JsonNumber.parse_index(7) == 7, "int literal is an index")


func _case_rejected_values() -> void:
	var parsed: Variant = JSON.parse_string('{"fraction": 5.5, "negative": -1, "text": "5", "flag": true, "nothing": null}')
	for key in ["fraction", "negative", "text", "flag", "nothing"]:
		_check(JsonNumber.parse_index(parsed[key]) == -1, "parsed %s is rejected" % key)
	_check(JsonNumber.parse_index(-3) == -1, "negative int is rejected")
	_check(JsonNumber.parse_index(INF) == -1, "infinity is rejected")
	_check(JsonNumber.parse_index(NAN) == -1, "NaN is rejected")
	_check(JsonNumber.parse_index(9007199254740992.0) == -1, "float beyond exact integer range is rejected")
	_check(JsonNumber.parse_index({}) == -1, "non-number is rejected")
