extends SceneTree
const Policy = preload("res://src/storage/cache_pruner.gd")
const Store = preload("res://src/storage/godot_settings_store.gd")
const AccountScope = preload("res://src/domain/account_scope.gd")

var failures: Array[String] = []
var _root := ""
var _cache_directory := ""
var _app_directory := ""
var _settings_path := ""
var _scope := ""


func _initialize() -> void:
	run.call_deferred()


func check(ok: bool, label: String) -> void:
	if not ok:
		failures.append(label)
		print("FAIL: ", label)


func _check_contract(page: Control) -> void:
	var capacity: OptionButton = page.get_node_or_null("%CacheCapacity")
	check(capacity is OptionButton, "cache page owns a capacity selector")
	if capacity != null:
		check(capacity.item_count == 4, "capacity selector offers four tiers")
		check(not capacity.disabled, "capacity selector is usable before a scan")
		check(int(capacity.get_item_metadata(1)) == 512 and capacity.selected == 1,
			"capacity defaults to 512 MiB")
	var mode: OptionButton = page.get_node_or_null("%CleanupMode")
	check(mode is OptionButton, "cache page owns a cleanup mode selector")
	if mode != null:
		check(mode.item_count == 5, "cleanup mode offers 1/3/6 months, all media and all cache")
		check(str(mode.get_item_metadata(4).get("kind", "")) == Policy.MODE_ALL_CACHE,
			"last cleanup mode is all cache")
	for name in ["CacheStatsTotal", "CacheStatsMessages", "CacheStatsDatabase",
			"CacheStatsImages", "CacheStatsUserAudio", "CacheStatsAssistantTts"]:
		check(page.get_node_or_null("%" + name) is Label, "statistics label exists: " + name)
	check(page.get_node_or_null("%PreviewClear") is Button, "cache page can preview release size")
	check(page.get_node_or_null("%ReleasePreview") is Label, "cache page shows the preview text")
	check(page.get_node("%ClearCache") is Button, "cache page owns the confirm action")
	check(page.get_node("%ClearCache").text == "清理缓存…", "cleanup action covers the whole cache")
	check(page.get_node("%CacheStatsTotal").text.contains("尚未统计"),
		"statistics stay unscanned until the user asks")
	var column: VBoxContainer = page.get_node("Column")
	check(column.get_node("StorageCard").get_index() < column.get_node("ImportCard").get_index()
		and column.get_node("ImportCard").get_index() < column.get_node("CleanupCard").get_index(),
		"cards follow storage, import, cleanup order")


func _check_dialog_fit(window: Window, dialog: Window) -> void:
	if DisplayServer.get_name() == "headless":
		return
	check(Rect2i(Vector2i.ZERO, window.size).encloses(Rect2i(dialog.position, dialog.size)),
		"confirmation fits inside owner")
	check(Rect2(Vector2.ZERO, Vector2(dialog.size)).encloses(dialog.get_cancel_button().get_global_rect()),
		"cancel button remains reachable")
	await RenderingServer.frame_post_draw
	window.get_texture().get_image().save_png("res://artifacts/audio-settings-confirm.png")


func _make_window(store: Resource, clear_cache: Callable) -> Window:
	var window = load("res://scenes/ui/windows/settings_window.tscn").instantiate()
	window.setup(null, null, null, clear_cache, null, _cache_directory, _app_directory, store, _scope)
	root.add_child(window)
	window.open()
	window.select_page("audio")
	return window


func run() -> void:
	_root = "user://audio-settings-%s" % Time.get_ticks_usec()
	_cache_directory = _root.path_join("audio")
	_app_directory = _root.path_join("app")
	_settings_path = _app_directory.path_join("settings.cfg")
	_scope = "https://audio-settings.test\nalice"
	DirAccess.make_dir_recursive_absolute(_cache_directory)
	DirAccess.make_dir_recursive_absolute(_app_directory)
	var key := AccountScope.key("https://audio-settings.test", "alice")
	var image_directory := _app_directory.path_join("images").path_join(key)
	var history_directory := _app_directory.path_join("history").path_join(key)
	DirAccess.make_dir_recursive_absolute(image_directory)
	DirAccess.make_dir_recursive_absolute(history_directory)
	var now := int(Time.get_unix_time_from_system())
	var tts_path := _write_pair(_cache_directory, "tts", 30, {"purpose": "assistant_tts", "last_used": now})
	var user_path := _write_pair(_cache_directory, "user", 20, {"purpose": "user_audio", "last_used": now})
	var pinned_path := _write_pair(_cache_directory, "pinned", 10,
		{"purpose": "user_audio", "pinned": true, "last_used": 1})
	var image_path := _write_file(image_directory.path_join("sample.image"), 15)
	var database_path := _write_file(history_directory.path_join("history.db"), 8)
	var store := Store.new(_settings_path)
	store.load_settings()
	var clear_calls: Array[int] = []
	var clear_stub := func(days: int) -> Error:
		clear_calls.append(days)
		return OK
	var outbox_path := _write_file(_app_directory.path_join("outbox.json"), 4)
	var credential_path := _write_file(_app_directory.path_join("credential.bin"), 4)
	var draft_path := _write_file(_app_directory.path_join("draft.txt"), 4)
	var window := _make_window(store, clear_stub)
	await process_frame
	await process_frame
	var page = window.get_node("%AudioPage")
	_check_contract(page)
	check(page.get_node("%MigrateMedia").disabled, "media import stays disabled until a service is wired")
	check(page.get_node("%CacheStatsAssistantTts").text.contains("尚未统计"),
		"TTS statistics are not fabricated before a scan")
	page.get_node("%CacheCapacity").select(3)
	page.get_node("%CacheCapacity").item_selected.emit(3)
	check(int(store.get_value("storage", "cache_limit_mib", 0)) == 2048,
		"capacity selection is persisted")
	var reopened := _make_window(store, clear_stub)
	await process_frame
	await process_frame
	check(reopened.get_node("%AudioPage").get_node("%CacheCapacity").selected == 3,
		"persisted capacity is restored")
	reopened.queue_free()
	await process_frame

	page.get_node("%CleanupMode").select(4)
	page.get_node("%CleanupMode").item_selected.emit(4)
	await process_frame
	page.get_node("%PreviewClear").pressed.emit()
	await process_frame
	check(page.get_node("%ReleasePreview").text.contains("预计释放"), "preview reports the release size")
	check(FileAccess.file_exists(user_path) and FileAccess.file_exists(image_path),
		"preview does not delete cache files")
	check(FileAccess.file_exists(tts_path) and FileAccess.file_exists(pinned_path),
		"preview leaves protected and pinned files untouched")

	page.get_node("%ClearCache").pressed.emit()
	await create_timer(0.3).timeout
	var dialog: Window = page.get_node("%ClearDialog")
	await _check_dialog_fit(window, dialog)
	check(dialog.visible, "cleanup requires confirmation")
	check(dialog.dialog_text.contains("预计释放") and dialog.dialog_text.contains("受保护 TTS"),
		"confirmation repeats the preview and the protected set")
	check(FileAccess.file_exists(user_path) and FileAccess.file_exists(image_path),
		"opening confirmation does not delete cache files")
	dialog.get_ok_button().pressed.emit()
	await create_timer(0.1).timeout
	check(not FileAccess.file_exists(user_path), "confirmed full clear removes user audio")
	check(not FileAccess.file_exists(image_path), "confirmed full clear removes images")
	check(FileAccess.file_exists(tts_path), "confirmed full clear preserves assistant_tts")
	check(FileAccess.file_exists(pinned_path), "confirmed full clear preserves pinned entries")
	check(FileAccess.file_exists(database_path), "confirmed full clear preserves the message database")
	check(clear_calls == [0], "all-cache cleanup asks the storage service to clear history")
	check(FileAccess.file_exists(outbox_path) and FileAccess.file_exists(credential_path)
		and FileAccess.file_exists(draft_path) and FileAccess.file_exists(_settings_path),
		"all-cache cleanup preserves outbox, credentials, drafts and settings")
	check(page.get_node("%CacheStatus").text.contains("已清理"), "page reports the cleanup result")
	check(page.get_node("%CacheStatsAssistantTts").text.contains("30 bytes"),
		"statistics still show the protected TTS bytes")
	check(page.get_node("%CacheStatsImages").text.contains("0 bytes"),
		"statistics refresh after cleanup")
	check(page.get_node("%CacheStatsDatabase").text.contains("8 bytes"),
		"statistics report the message database")
	window.queue_free()
	await process_frame
	remove_folder(_root)
	print("Audio settings: ", "PASS" if failures.is_empty() else "FAIL")
	quit(0 if failures.is_empty() else 1)


func _write_pair(directory: String, id: String, size: int, metadata: Dictionary) -> String:
	var stem := id.sha256_text()
	var path := _write_file(directory.path_join(stem + ".audio"), size)
	var manifest := FileAccess.open(directory.path_join(stem + ".json"), FileAccess.WRITE)
	manifest.store_string(JSON.stringify(metadata))
	manifest.close()
	return path


func _write_file(path: String, size: int) -> String:
	var file := FileAccess.open(path, FileAccess.WRITE)
	var bytes := PackedByteArray()
	bytes.resize(size)
	bytes.fill(1)
	file.store_buffer(bytes)
	file.close()
	return path


func remove_folder(path: String) -> void:
	if not DirAccess.dir_exists_absolute(path):
		return
	for folder in DirAccess.get_directories_at(path):
		remove_folder(path.path_join(folder))
	for file in DirAccess.get_files_at(path):
		DirAccess.remove_absolute(path.path_join(file))
	DirAccess.remove_absolute(path)
