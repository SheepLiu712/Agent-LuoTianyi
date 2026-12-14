extends "res://tests/support/test_harness.gd"

const Formatter = preload("res://src/ui/chat_time_formatter.gd")
const Reading = preload("res://src/storage/reading_position_store.gd")
const Scope = preload("res://src/domain/account_scope.gd")
const History = preload("res://src/session/history_sync.gd")
const DynamicsWindow = preload("res://src/ui/dynamics_window.gd")


func _run_all() -> void:
	_test_time()
	_test_reading_watermark()
	_test_history_origin_watermark()
	_test_unread_cap()


func _test_time() -> void:
	var messages: Array[Dictionary] = [
		{"id": "first", "timestamp": "2024-01-02 12:00:00"},
		{"id": "second", "timestamp": "2024-01-02 12:04:59"},
	]
	var markers: Dictionary = Formatter.build_markers(messages)
	_check(markers.has("first"), "first valid message has time marker")
	_check(not markers.has("second"), "299 seconds remains in same group")
	messages[1]["timestamp"] = "2024-01-02 12:05:00"
	markers = Formatter.build_markers(messages)
	_check(markers.has("second"), "exactly 300 seconds starts new group")
	messages.append_array([
		{"id": "system", "role": "system", "timestamp": "2024-01-02 12:15:00"},
		{"id": "", "timestamp": "2024-01-02 12:15:00"}, {"id": "bad", "timestamp": "bogus"},
	])
	_eq(Formatter.build_markers(messages).size(), 2, "system, empty ID and invalid time ignored")
	var now: float = float(Time.get_unix_time_from_datetime_string("2024-01-02T12:00:00"))
	_eq(Formatter.format_relative_label(now - 59.0, now), "刚刚", "relative under one minute")
	_eq(Formatter.format_relative_label(now - 300.0, now), "5 分钟前", "relative minutes")
	_eq(Formatter.format_relative_label(now - 10800.0, now), "3 小时前", "relative same-day hours")
	_eq(Formatter.format_relative_label(now - 86400.0, now), "昨天 12:00", "previous natural day")
	var midnight: float = float(Time.get_unix_time_from_datetime_string("2024-01-02T00:30:00"))
	_eq(Formatter.format_relative_label(midnight - 7200.0, midnight), "昨天 22:30", "cross-midnight hours")


func _test_reading_watermark() -> void:
	var root: String = _temp_dir("unit-reading")
	var path: String = root.path_join(Scope.compute_key("http://127.0.0.1", "fixture") + ".json")
	_write_text(path, '{"uuid":"anchor"}')
	var store: Reading = Reading.new(root)
	store.start_for_scope(Scope.compute_key("http://127.0.0.1", "fixture"))
	_eq(store.get_state().get("pending", false), true, "reading starts pending")
	var messages: Array[Dictionary] = [
		{"id": "anchor", "history": true}, {"id": "next", "history": true},
		{"id": "ephemeral", "role": "assistant", "is_ephemeral": true},
		{"id": "local", "role": "user"}, {"id": "assistant", "role": "assistant"},
	]
	store.update_messages(messages, {"phase": History.HistoryPhase.FIRST_LOADING})
	_eq(store.get_state().get("pending", false), true, "loading cannot resolve unread target")
	store.update_messages(messages, {"phase": History.HistoryPhase.COMPLETE})
	_eq(store.get_state().get("target_id", ""), "next", "unread target immediately follows saved anchor")
	store.report_visible(["next"], true)
	_eq(_json(path), {"uuid": "anchor"}, "unlocated view cannot move watermark")
	store.note_located()
	store.report_visible(["next"], false)
	_eq(_json(path), {"uuid": "anchor"}, "background view cannot move watermark")
	_eq(store.report_visible(["next", "ephemeral", "local"], true), OK, "foreground watermark saved")
	_eq(_json(path), {"uuid": "next"}, "ephemeral and local user messages do not advance watermark")
	store.report_visible(["assistant", "anchor", "next"], true)
	_eq(_json(path), {"uuid": "assistant"}, "watermark moves forward regardless of visible ID order")
	store.report_visible(["anchor"], true)
	_eq(_json(path), {"uuid": "assistant"}, "watermark never regresses")
	store.dismiss()
	_eq(store.get_state().get("target_id", "missing"), "", "dismiss consumes unread target")
	_eq(store.get_state().get("manual", false), true, "dismiss records manual interaction")
	var reopened: Reading = Reading.new(root)
	reopened.start_for_scope(Scope.compute_key("http://127.0.0.1", "fixture"))
	reopened.update_messages(messages, {"phase": History.HistoryPhase.COMPLETE})
	_eq(reopened.get_state().get("target_id", "missing"), "", "persisted last-message anchor has no unread")
	_remove_tree(root)


func _test_history_origin_watermark() -> void:
	var directory := _temp_dir("history-origin")
	var store := Reading.new(directory)
	store.start_for_scope("fixture")
	var messages: Array[Dictionary] = [
		{"id": "restored", "role": "user", "origin": "history"},
		{"id": "temporary", "role": "assistant", "origin": "history", "is_ephemeral": true},
		{"id": "draft", "role": "user", "origin": "local", "history": true},
	]
	store.update_messages(messages, {"phase": History.HistoryPhase.COMPLETE})
	store.note_located()
	_eq(store.report_visible(["restored", "temporary", "draft"], true), OK, "save visible history")
	_eq(_json(directory.path_join("fixture.json")), {"uuid": "restored"}, "origin takes precedence over legacy flag")
	store.start_for_scope("fixture")
	store.update_messages(messages, {"phase": History.HistoryPhase.COMPLETE})
	_eq(store.get_state().get("target_id", ""), "temporary", "reopen after last visible history user row")


func _test_unread_cap() -> void:
	var window: DynamicsWindow = DynamicsWindow.new()
	var chip: PanelContainer = PanelContainer.new()
	var label: Label = Label.new()
	var notice_wrap: MarginContainer = MarginContainer.new()
	var notice: Label = Label.new()
	window.set("_unread_chip", chip)
	window.set("_unread", label)
	window.set("_notice_wrap", notice_wrap)
	window.set("_notice", notice)
	window.call("_update_unread", {"unread": 99})
	_eq(label.text, "99 条未读", "99 is displayed exactly")
	window.call("_update_unread", {"unread": 100})
	_eq(label.text, "99+ 条未读", "100 uses capped unread label")
	window.call("_update_unread", {"unread": 10000})
	_eq(label.text, "99+ 条未读", "large unread counts remain capped")
	window.call("_update_unread", {"unread": 0})
	_check(not chip.visible, "zero unread hides chip")
	window.free()
	chip.free()
	label.free()
	notice_wrap.free()
	notice.free()
