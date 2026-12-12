extends "res://tests/support/test_case.gd"

const MobileApp = preload("res://src/ui/mobile_app.gd")


func case_name() -> String:
	return "mobile_layout"


func run() -> void:
	equal(
		MobileApp._ime_bottom_inset(0, 2400, 2400, 640),
		0,
		"hidden keyboard adds no inset"
	)
	equal(
		MobileApp._ime_bottom_inset(1200, 2400, 2400, 640),
		320,
		"full-height window gets the scaled IME inset"
	)
	equal(
		MobileApp._ime_bottom_inset(1200, 2400, 1200, 640),
		0,
		"adjustResize window already excludes the IME"
	)
	check(not MobileApp._is_upward_top_scroll(0.0, 0.0), "first render does not page")
	check(not MobileApp._is_upward_top_scroll(0.0, 400.0), "scrolling down does not page")
	check(not MobileApp._is_upward_top_scroll(400.0, 120.0), "upward but not top does not page")
	check(MobileApp._is_upward_top_scroll(400.0, 20.0), "upward to top pages once")
	check(not MobileApp._is_upward_top_scroll(20.0, 600.0), "prepend preserves position")
	check(not MobileApp._is_upward_top_scroll(20.0, 20.0), "no movement does not page")
