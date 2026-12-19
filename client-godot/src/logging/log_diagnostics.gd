extends Node
## Incremental diagnostics: receives new entries only; never reads log archives.

const ClientLog = preload("res://src/logging/client_log.gd")
const SAMPLE_INTERVAL_SECONDS := 30.0
const SAMPLE_WINDOW_MS := int(SAMPLE_INTERVAL_SECONDS * 1000.0)

var _log
var _facts: Callable
var _started_msec: int
var _timer: Timer
var _http_count: int = 0
var _http_total: int = 0
var _http_maximum: int = 0
var _http_bytes: int = 0
var _http_failures: int = 0

func _init(logger, facts: Callable = Callable(), started_msec: int = 0) -> void:
	_log = logger
	_facts = facts
	_started_msec = started_msec
	_reset_http_window()
	_log.entry_added.connect(_on_entry_added)

func start_sampling() -> void:
	if _timer != null:
		return
	_timer = Timer.new()
	_timer.wait_time = SAMPLE_INTERVAL_SECONDS
	_timer.timeout.connect(_on_sampling_timeout)
	add_child(_timer)
	_timer.start()

func summarize_http() -> void:
	if _http_count == 0:
		return
	var window := {
		"count": _http_count, "total": _http_total, "maximum": _http_maximum,
		"bytes": _http_bytes, "failures": _http_failures,
	}
	_reset_http_window()
	_log.record_as("network", "network_http_summary", {
		"operation": "http_summary", "outcome": "success", "duration_ms": int(window.get("maximum", 0)),
		"count": int(window.get("count", 0)),
		"avg_ms": roundi(float(window.get("total", 0)) / float(window.get("count", 1))),
		"max_ms": int(window.get("maximum", 0)), "bytes": int(window.get("bytes", 0)),
		"failures": int(window.get("failures", 0)), "window_ms": SAMPLE_WINDOW_MS,
		"channel": "http", "route": "/aggregate", "code": "OK",
	})

func pause() -> void:
	if _timer != null:
		_timer.stop()

func stop() -> void:
	pause()
	summarize_http()
	if _log.entry_added.is_connected(_on_entry_added):
		_log.entry_added.disconnect(_on_entry_added)

func _on_entry_added(entry: Dictionary) -> void:
	if entry.get("category") != "network" or entry.get("event") != "network_http":
		return
	var duration := int(entry.get("duration_ms", 0))
	_http_count += 1
	_http_total += duration
	_http_maximum = maxi(_http_maximum, duration)
	_http_bytes += int(entry.get("bytes", 0))
	if entry.get("outcome") == "failure":
		_http_failures += 1

func _on_sampling_timeout() -> void:
	var uptime := Time.get_ticks_msec() - _started_msec
	_log.record_as("system", "system_resource_sample", {
		"operation": "resource_sample", "outcome": "success", "duration_ms": 0,
		"memory_bytes": int(Performance.get_monitor(Performance.MEMORY_STATIC)),
		"objects": int(Performance.get_monitor(Performance.OBJECT_COUNT)),
		"draw_calls": int(Performance.get_monitor(Performance.RENDER_TOTAL_DRAW_CALLS_IN_FRAME)),
		"fps": int(Performance.get_monitor(Performance.TIME_FPS)), "uptime_ms": uptime,
	})
	var facts_value: Variant = _facts.call() if _facts.is_valid() else {}
	var facts: Dictionary = facts_value if facts_value is Dictionary else {}
	_log.record_as("system", "system_queue_depth", {
		"operation": "queue_depth", "outcome": "success", "duration_ms": 0,
		"queue_depth": int(facts.get("queue_depth", 0)), "count": int(facts.get("unsaved", 0)),
		"uptime_ms": uptime,
	})
	summarize_http()

func _reset_http_window() -> void:
	_http_count = 0
	_http_total = 0
	_http_maximum = 0
	_http_bytes = 0
	_http_failures = 0
