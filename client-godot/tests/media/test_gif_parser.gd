extends SceneTree
const Parser = preload("res://addons/gif_parser/gif_parser.gd")
const SAMPLE := "R0lGODlhAgACAIEAAP8AAAAAAAAAAAAAACH/C05FVFNDQVBFMi4wAwEAAAAh+QQICgAAACwAAAAAAgACAAAIBgABCAQQEAAh+QQIFAAAACwAAAAAAgACAIEAAP8AAAAAAAAAAAAIBgABCAQQEAA7"
var failures: Array[String] = []


func _initialize() -> void:
	_run.call_deferred()


func _run() -> void:
	var result: Dictionary = Parser.decode(Marshalls.base64_to_raw(SAMPLE))
	_check(result.ok, "GIF sample decodes")
	_check(result.get("frames", []).size() == 2, "both frames are decoded")
	var durations: PackedFloat32Array = result.get("durations", PackedFloat32Array())
	_check(durations.size() == 2 and is_equal_approx(durations[0], 0.1) and is_equal_approx(durations[1], 0.2), "frame delays are preserved")
	var first: Image = result.frames[0]
	var second: Image = result.frames[1]
	_check(first.get_pixel(0,0).is_equal_approx(Color(1,0,0,1)), "first frame keeps its color")
	_check(second.get_pixel(0,0).is_equal_approx(Color(0,0,1,1)), "second frame keeps its color")
	print("GIF parser: ", "PASS" if failures.is_empty() else "FAIL")
	quit(0 if failures.is_empty() else 1)


func _check(value: bool, label: String) -> void:
	if not value:
		failures.append(label)
		print("FAIL: ", label)
