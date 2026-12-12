extends "res://tests/support/test_harness.gd"

const Policy = preload("res://src/storage/cache_policy.gd")


func _run_all() -> void:
	_test_protected_and_lru()
	_test_month_cutoff()
	_test_recovery()


func _test_protected_and_lru() -> void:
	var root: String = _temp_dir("unit-cache")
	_write_text(root.path_join("tts.audio"), "tts")
	_write_text(root.path_join("tts.json"), JSON.stringify({"purpose": "assistant_tts", "last_used": 1}))
	_write_text(root.path_join("user.audio"), "user")
	_write_text(root.path_join("user.json"), JSON.stringify({"purpose": "user_audio", "last_used": 20}))
	_write_text(root.path_join("history.db"), "not a real database")
	var scanned: Dictionary = Policy.scan(root, "", root)
	var entries: Array[Dictionary] = []
	entries.assign(scanned.get("entries", []))
	_eq(entries.size(), 3, "scan discovers two audio entries and database")
	for entry: Dictionary in entries:
		var category: String = str(entry.get("category", ""))
		if category in ["assistant_tts", "database"]:
			_eq(entry.get("protected", false), true, "scan derives protection for %s" % category)
	entries.append({"path": "new.image", "category": "images", "bytes": 5, "last_used": 30})
	entries.append({"path": "old.image", "category": "images", "bytes": 5, "last_used": 10})
	entries.append({"path": "unknown.image", "category": "images", "bytes": 5, "last_used": 0})
	var within: Dictionary = Policy.create_capacity_plan(entries, 19)
	_eq(within.count, 0, "images and user audio share one budget excluding TTS and the database")
	var over: Dictionary = Policy.create_capacity_plan(entries, 14)
	_eq(over.files.size(), 1, "only the oldest shared entry needs eviction")
	_eq(over.files[0].path, "old.image", "eviction ordered across both media types")
	var plan: Dictionary = Policy.create_capacity_plan(entries, 0)
	var files: Array[Dictionary] = []
	files.assign(plan.get("files", []))
	_eq(files.size(), 4, "only user media evicted")
	var paths: Array[String] = []
	for entry: Dictionary in files:
		paths.append(str(entry.get("path", "")))
		_check(entry.get("category", "") in ["user_audio", "images"], "eviction contains only media")
	_eq(paths, ["old.image", root.path_join("user.audio"), "new.image", "unknown.image"],
		"LRU order puts missing last_used last")
	_check(not paths.has(root.path_join("tts.audio")), "assistant_tts never evicted")
	_check(not paths.has(root.path_join("history.db")), "database never evicted")
	_eq(plan.get("protected_bytes", 0), 22, "protected audio and database bytes counted")
	var cleanup: Dictionary = Policy.create_cleanup_plan(entries, Policy.create_all_cache_mode(), 1, 0)
	_eq(cleanup.get("protected_count", 0), 2, "cleanup protects derived TTS and database entries")
	_eq(cleanup.get("count", 0), 4, "all-cache cleanup includes only user media")
	_remove_tree(root)


func _test_month_cutoff() -> void:
	var now: int = int(Time.get_unix_time_from_datetime_string("2024-03-31T12:34:56"))
	var cutoff: int = int(Time.get_unix_time_from_datetime_string("2024-02-29T12:34:56"))
	var entries: Array[Dictionary] = [
		{"path": "before", "category": "images", "last_used": cutoff - 1, "bytes": 2},
		{"path": "equal", "category": "images", "last_used": cutoff, "bytes": 2},
		{"path": "after", "category": "images", "last_used": cutoff + 1, "bytes": 2},
		{"path": "unknown", "category": "images", "last_used": 0, "bytes": 2},
		{"path": "pinned", "category": "images", "last_used": 1, "pinned": true, "bytes": 3},
	]
	var plan: Dictionary = Policy.create_cleanup_plan(entries, Policy.create_months_mode(1), now, 0)
	_eq(plan.get("cutoff", 0), cutoff, "natural month clamps March 31 to leap February 29")
	var files: Array[Dictionary] = []
	files.assign(plan.get("files", []))
	_eq(files.size(), 1, "only positive timestamps strictly before cutoff")
	if files.size() == 1:
		_eq(files[0].get("path", ""), "before", "correct old entry selected")
	_eq(plan.get("pinned_count", 0), 1, "pinned file protected")
	_eq(plan.get("skipped_count", 0), 1, "skip accounting includes pinned file")


func _test_recovery() -> void:
	var entries: Array[Dictionary] = []
	for created: int in [2, 5, 1, 4, 3]:
		entries.append({"category": "recovery", "created_at": created, "bytes": 10, "backup_id": str(created)})
	var plan: Dictionary = Policy.create_recovery_cleanup_plan(entries, 3)
	_eq(plan.get("kept_count", 0), 3, "three newest backups retained")
	_eq(plan.get("kept_bytes", 0), 30, "retained byte accounting")
	_eq(plan.get("count", 0), 2, "two old backups removed")
	var removed: Array[Dictionary] = []
	removed.assign(plan.get("groups", []))
	var created_at: Array[int] = []
	for entry: Dictionary in removed:
		created_at.append(int(entry.get("created_at", 0)))
	_eq(created_at, [2, 1], "old recovery groups ordered newest first")
