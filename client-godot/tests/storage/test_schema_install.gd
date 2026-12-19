extends "res://tests/support/test_harness.gd"

const Database = preload("res://src/storage/local_cache_database.gd")
const Schema = preload("res://src/storage/local_database_schema.gd")
const SCOPE: String = "1111111111111111111111111111111111111111111111111111111111111111"


func _run_all() -> void:
	var expected: Array[String] = [
		"PRAGMA auto_vacuum=INCREMENTAL",
		"PRAGMA application_id=1280591961",
		"PRAGMA journal_mode=WAL",
		"PRAGMA synchronous=FULL",
		"PRAGMA busy_timeout=3000",
		"PRAGMA journal_size_limit=16777216",
		"PRAGMA foreign_keys=ON",
	]
	_eq(Schema.PRAGMAS.size(), expected.size(), "complete PRAGMA contract")
	_check(not Schema.PRAGMAS.is_empty(), "PRAGMAS must not be empty")
	if not Schema.PRAGMAS.is_empty():
		_eq(Schema.PRAGMAS[0], expected[0], "auto_vacuum must initialize the header first")
	for index: int in range(mini(Schema.PRAGMAS.size(), expected.size())):
		_eq(Schema.PRAGMAS[index], expected[index], "PRAGMA at position %d" % index)
	var root: String = _temp_dir("storage-schema")
	var database: Database = Database.new()
	_check(database.open(root, SCOPE).get("ok", false), "install fresh database")
	var original: Dictionary = database.metadata().get("data", {}).duplicate(true)
	_eq(database.close(), OK, "close fresh database")
	var path: String = root.path_join(SCOPE).path_join("history.db")
	_check(FileAccess.file_exists(path), "root is parent of scope directory")
	_read_pragmas(path)
	_check(database.open(root, SCOPE).get("ok", false), "reopen existing database")
	_eq(database.metadata().get("data", {}), original, "opening twice preserves metadata")
	_eq(database.close(), OK, "close reopened database")
	database = null
	_remove_tree(root)
	_check(not DirAccess.dir_exists_absolute(root), "temporary database removed")


func _read_pragmas(path: String) -> void:
	var sqlite: Object = ClassDB.instantiate("SQLite")
	sqlite.set("path", path)
	sqlite.set("verbosity_level", 0)
	_check(sqlite.open_db(), "open independent SQLite reader")
	var values: Dictionary = {
		"application_id": 1280591961, "user_version": 103, "journal_mode": "wal", "auto_vacuum": 2,
	}
	for key: String in values:
		_check(sqlite.query_with_bindings("PRAGMA " + key, []), "read PRAGMA " + key)
		var rows: Array[Dictionary] = sqlite.get("query_result")
		_check(not rows.is_empty(), "PRAGMA returned a row: " + key)
		if not rows.is_empty():
			_eq(rows[0].get(key, null), values.get(key, null), "persisted " + key)
	_check(sqlite.close_db(), "close independent SQLite reader")
	sqlite = null
