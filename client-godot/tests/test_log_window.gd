extends SceneTree
const APP_SCENE := "res://scenes/main.tscn"
const Log = preload("res://src/logging/client_log.gd")
var failures: Array[String] = []
func check(value: bool, text: String) -> void:
	if not value:
		failures.append(text)
		print("FAIL: ",text)
func _initialize() -> void:
	_run.call_deferred()
func _run() -> void:
	check(ResourceLoader.exists(APP_SCENE),"application scene exists")
	if not ResourceLoader.exists(APP_SCENE):
		print("Log window: ","FAIL")
		quit(1)
		return
	var directory := "user://log-window-test-%s" % Time.get_ticks_usec()
	DirAccess.make_dir_recursive_absolute(directory)
	await _check_application(directory)
	await _check_viewer(directory)
	await _check_render_cap(directory)
	await _check_drop_status(directory)
	_cleanup(directory)
	print("Log window: ","PASS" if failures.is_empty() else "FAIL")
	quit(0 if failures.is_empty() else 1)

func _check_application(directory: String) -> void:
	var security = ClassDB.instantiate("WindowsSecurity")
	var logger = load("res://tests/support/recording_logger.gd").new()
	var account = load("res://src/session/account_session.gd").new(load("res://src/network/account_api.gd").new(security, 15.0, logger), load("res://src/storage/godot_storage_service.gd").new(directory+"/account.cfg", load("res://src/storage/credential_store.gd").new(security,directory+"/accounts", logger)), logger)
	var app = load(APP_SCENE).instantiate()
	app.setup(account,directory+"/layout.cfg")
	root.add_child(app)
	await process_frame
	app.get_login_page().get_node("%MenuButton").pressed.emit()
	var open_button: Button = app.get_login_page().get_node("%Logs")
	check(open_button != null,"login has open logs action")
	if open_button != null:
		open_button.pressed.emit()
		await process_frame
		var windows: Array = app.find_children("*","Window",true,false).filter(func(w): return w.title.contains("日志"))
		_check_one_nonmodal_log_window_opens(windows)
		if windows.size() == 1:
			var window: Window = windows[0]
			_check_late_opening_retains_first_startup_entry(window)
			open_button.pressed.emit()
			window.close_requested.emit()
			check(not window.visible,"close hides log window")
			open_button.pressed.emit()
			check(window.visible,"reopen retains same window")
	push_warning("synthetic engine detail is expected in diagnostic archive")
	await process_frame
	await process_frame
	app.queue_free()
	await process_frame
	var observer = Log.new(directory+"/logs")
	var runs: Array = observer.list_runs() if observer.has_method("list_runs") else []
	_check_application_exit_closes_startup_archive(runs)
	if runs.size() == 1:
		var data := JSON.stringify(observer.read_entries(runs[0].id))
		_check_engine_warning_captured_with_detail(data)
		check(data.contains("ui_access") and data.contains("logs"), "application access is logged")

func _check_viewer(directory: String) -> void:
	var logger = Log.new(directory+"/logs")
	logger.set_debug_enabled(true)
	logger.record_as("business", "app_started", {"phase":"starting", "reason":"normal", "uptime_ms":0, "pid":1})
	if not ResourceLoader.exists("res://scenes/ui/windows/log_window.tscn"):
		check(false,"log window scene available")
		logger.finish()
		quit(1)
		return
	var viewer = load("res://scenes/ui/windows/log_window.tscn").instantiate()
	viewer.setup(logger)
	root.add_child(viewer)
	viewer.open()
	await process_frame
	await process_frame
	_check_filter_widths(viewer)
	_check_origin_filter(viewer)
	logger.record_as("business", "audio_frames_received",{"level":"DEBUG", "frames":42, "phase":"receiving"})
	await process_frame
	check(_log_text(viewer).contains("audio_frames_received"),"visible window appends live entries")
	var live_rows: Control = viewer.get_node("%LogRows")
	var live_row: Node = live_rows.get_child(live_rows.get_child_count() - 1)
	live_row.set_expanded(true)
	await process_frame
	check(_log_text(live_row).contains("42"),"expanded row keeps live metrics")
	var search: LineEdit = viewer.find_children("*","LineEdit",true,false).filter(func(n): return n.placeholder_text.begins_with("搜索"))[0]
	search.text = "audio_frames_received"
	search.text_changed.emit(search.text)
	await create_timer(0.3).timeout
	_check_search_filters_display(viewer)
	check(logger.read_entries().size() == 2,"filter does not discard archive entries")
	viewer.queue_free()
	await process_frame
	logger.finish()

func _check_render_cap(directory: String) -> void:
	var logger = Log.new(directory+"/cap")
	for index in range(1100):
		logger.record_as("business", "message_queued", {"phase":"queued", "count":index})
	var viewer = load("res://scenes/ui/windows/log_window.tscn").instantiate()
	viewer.setup(logger)
	root.add_child(viewer)
	viewer.open()
	await process_frame
	await process_frame
	var rows: Control = viewer.get_node("%LogRows")
	check(rows.get_child_count() == 500, "large run renders only the newest 500 matching entries")
	var status: Label = viewer.get_node("%Status")
	check(status.text.contains("显示最新 500 条"), "render cap is announced in status")
	viewer.queue_free()
	await process_frame
	logger.finish()

func _check_drop_status(directory: String) -> void:
	var logger = Log.new(directory+"/drops", 8 * 1024 * 1024, null, 5)
	for index in range(7):
		logger.record_as("business", "message_queued", {"phase":"queued", "count":index})
	var viewer = load("res://scenes/ui/windows/log_window.tscn").instantiate()
	viewer.setup(logger)
	root.add_child(viewer)
	viewer.open()
	await process_frame
	await process_frame
	var dropped: Label = viewer.get_node("%Dropped")
	check(logger.get_stats().dropped_limit == 2 and dropped.text.contains("有 2 条日志未能保留")
		and dropped.tooltip_text.contains("容量限制 2"), "dropped entries are visible in status")
	viewer.queue_free()
	await process_frame
	logger.finish()

func _cleanup(directory: String) -> void:
	for file in DirAccess.get_files_at(directory+"/logs"):
		DirAccess.remove_absolute(directory+"/logs/"+file)
	DirAccess.remove_absolute(directory+"/logs")
	if DirAccess.dir_exists_absolute(directory+"/cap"):
		for file in DirAccess.get_files_at(directory+"/cap"):
			DirAccess.remove_absolute(directory+"/cap/"+file)
		DirAccess.remove_absolute(directory+"/cap")
	if DirAccess.dir_exists_absolute(directory+"/drops"):
		for file in DirAccess.get_files_at(directory+"/drops"):
			DirAccess.remove_absolute(directory+"/drops/"+file)
		DirAccess.remove_absolute(directory+"/drops")
	DirAccess.remove_absolute(directory)
func _check_late_opening_retains_first_startup_entry(viewer: Variant) -> void:
	var rows: Control = viewer.get_node("%LogRows")
	check(rows.get_child_count() >= 1, "late opening renders the first startup entry")
	if rows.get_child_count() >= 1:
		check(_log_text(rows.get_child(0)).contains("客户端启动"), "late opening retains first startup entry")

func _check_one_nonmodal_log_window_opens(windows: Variant) -> void:
	check(windows.size() == 1 and windows[0].visible,"one nonmodal log window opens")

func _check_engine_warning_captured_with_detail(data: Variant) -> void:
	check(data.contains("ENGINE_WARNING") and data.contains("synthetic engine detail"),"engine warning captured with sanitized detail")

func _check_application_exit_closes_startup_archive(runs: Variant) -> void:
	check(runs.size() == 1 and runs[0].closed,"application exit closes startup archive")

func _check_search_filters_display(viewer: Variant) -> void:
	var text := _log_text(viewer)
	check(text.contains("audio_frames_received") and not text.contains("app_started"),"search filters display")

func _log_text(root_node: Node) -> String:
	var parts: Array[String] = []
	for label in root_node.find_children("*", "RichTextLabel", true, false):
		parts.append(label.get_parsed_text())
	return "\n".join(parts)

func _check_filter_widths(viewer: Variant) -> void:
	for control in viewer.find_children("*","Button",true,false):
		if control.has_method("get_selected_id") and control.is_visible_in_tree():
			var caption_width: float = control.get_theme_font("font").get_string_size(control.text,HORIZONTAL_ALIGNMENT_LEFT,-1,control.get_theme_font_size("font_size")).x
			check(control.size.x >= caption_width+12,"current log filter remains readable")

func _check_origin_filter(viewer: Variant) -> void:
	var origin = viewer.get_node_or_null("%OriginDropdown")
	check(origin != null, "log window exposes a fault origin filter")
	if origin != null:
		origin.set_selected_id("client")
		check(origin.get_selected_id() == "client", "origin filter accepts a concrete value")
		origin.set_selected_id("all")
