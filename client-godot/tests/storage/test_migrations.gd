extends "res://tests/support/test_harness.gd"

const Database = preload("res://src/storage/local_cache_database.gd")
const Access = preload("res://src/storage/sqlite_statement_executor.gd")
const Schema = preload("res://src/storage/local_database_schema.gd")
const Installer = preload("res://src/storage/local_database_installer.gd")
const MediaMigration = preload("res://src/storage/history_media_migrator.gd")
const V2Migration = preload("res://src/storage/history_v2_migrator.gd")
const ReceiptMigration = preload("res://src/storage/history_receipt_migrator.gd")
const SCOPE: String = "5555555555555555555555555555555555555555555555555555555555555555"
const LEGACY_SCHEMA: String = """
CREATE TABLE messages (
 id TEXT PRIMARY KEY, server_index INTEGER NOT NULL, role TEXT NOT NULL,
 kind TEXT NOT NULL CHECK(kind IN ('text','image','sing','cmd')),
 content TEXT NOT NULL DEFAULT '', sent_ts_ms INTEGER NOT NULL, created_at_ms INTEGER NOT NULL
);
CREATE UNIQUE INDEX messages_server_index ON messages(server_index);
CREATE TABLE local_messages (
 id TEXT PRIMARY KEY, local_seq INTEGER NOT NULL, role TEXT NOT NULL,
 kind TEXT NOT NULL CHECK(kind IN ('text','image','sing','cmd')),
 content TEXT NOT NULL DEFAULT '', sent_ts_ms INTEGER NOT NULL, state TEXT NOT NULL,
 error_code TEXT NOT NULL DEFAULT '', stream_complete INTEGER NOT NULL DEFAULT 1,
 payload_json TEXT NOT NULL DEFAULT '', attempts INTEGER NOT NULL DEFAULT 0,
 created_at_ms INTEGER NOT NULL, updated_at_ms INTEGER NOT NULL
);
CREATE UNIQUE INDEX local_messages_seq ON local_messages(local_seq);
CREATE TABLE sync_state (
 id INTEGER PRIMARY KEY CHECK(id=1), scope_key TEXT NOT NULL,
 next_end INTEGER NOT NULL DEFAULT -1, baseline_index INTEGER NOT NULL DEFAULT -1,
 revision INTEGER NOT NULL DEFAULT 1
);
"""


class FailingAccess:
	extends Access
	func execute(sql: String, bindings: Array[Variant] = []) -> Dictionary:
		if sql == Schema.DELETE_ALL_SERVER_MESSAGES:
			return Access.make_failure("TEST_MIGRATION_ABORT")
		return super.execute(sql, bindings)


func _run_all() -> void:
	var root: String = _temp_dir("storage-migration")
	for version: int in [100, 101, 102]:
		_check_upgrade(root.path_join(str(version)), version)
	_check_rollback(root.path_join("rollback"))
	_remove_tree(root)
	_check(not DirAccess.dir_exists_absolute(root), "temporary migration databases and archives removed")


func _seed(root: String) -> Object:
	var directory: String = root.path_join(SCOPE)
	_eq(DirAccess.make_dir_recursive_absolute(directory), OK, "make legacy directory")
	var sqlite: Object = ClassDB.instantiate("SQLite")
	sqlite.set("path", directory.path_join("history.db"))
	sqlite.set("verbosity_level", 0)
	_check(sqlite.open_db(), "open v100 fixture")
	var access: Access = Access.new(sqlite)
	for pragma: String in Schema.PRAGMAS:
		_check(access.execute(pragma).get("ok", false), "configure v100 fixture")
	_check(access.execute("PRAGMA foreign_keys=OFF").get("ok", false), "seed legacy tables")
	_check(access.execute_block(LEGACY_SCHEMA).get("ok", false), "create v100 chat tables")
	for statement: String in Schema.split_statements(Schema.CREATE_SCHEMA):
		if statement.begins_with("CREATE TABLE dynamic_") or statement.begins_with("CREATE INDEX dynamic_"):
			_check(access.execute(statement).get("ok", false), "create legacy dynamics schema")
		if statement.begins_with("CREATE TABLE message_media"):
			_check(access.execute(statement).get("ok", false), "create media metadata table")
	_check(access.execute(Schema.INSTALL_CHAT_STATE, [SCOPE]).get("ok", false), "install legacy chat identity")
	_check(access.execute(Schema.INSTALL_DYNAMICS_STATE, [SCOPE]).get("ok", false), "install dynamics identity")
	_check(access.execute(
		"INSERT INTO local_messages VALUES('pending-1',1,'user','text','keep me',1700000000000,"
		+ "'pending','',1,'{\"event\":\"send\"}',2,1700000000000,1700000000000)"
	).get("ok", false), "seed pending delivery payload")
	_check(access.execute("INSERT INTO messages VALUES('old-server',1,'user','text','old',1,1)")
		.get("ok", false), "seed obsolete server history")
	_check(Installer.set_version(access, 100).get("ok", false), "set real v100 header")
	access = null
	return sqlite


func _check_upgrade(root: String, start_version: int) -> void:
	var sqlite: Object = _seed(root)
	var access: Access = Access.new(sqlite)
	if start_version >= 101:
		_check(MediaMigration.migrate(access).get("ok", false), "100 -> 101 migration")
		_eq(_version(access), 101, "media migration advances version last")
	if start_version >= 102:
		_check(V2Migration.migrate(access).get("ok", false), "101 -> 102 migration")
		_eq(_version(access), 102, "history migration advances version last")
		_check(access.has_table("history_coverage"), "migration creates missing coverage table")
		_check(ReceiptMigration.migrate(access).get("ok", false), "102 -> 103 migration")
		_eq(_version(access), 103, "receipt migration advances version last")
		_check(Installer.set_version(access, 102).get("ok", false), "exercise already-present receipt columns")
	access = null
	_check(sqlite.close_db(), "close legacy fixture")
	sqlite = null
	var database: Database = Database.new()
	var opened: Dictionary = database.open(root, SCOPE)
	_check(opened.get("ok", false), "repository migrates v%d: %s" % [start_version, opened])
	var rows: Array[Dictionary] = []
	rows.assign(database.execute("read_latest", {"scope": SCOPE, "limit": 10}).get("data", {}).get("messages", []))
	_eq(rows.size(), 1, "pending queue retained and obsolete server history cleared")
	if rows.size() == 1:
		_eq(rows[0].get("id", ""), "pending-1", "pending identity retained")
		_eq(rows[0].get("content", ""), "keep me", "pending content retained")
		_eq(rows[0].get("state", ""), "pending", "pending delivery state retained")
		_eq(rows[0].get("attempts", -1), 2, "pending attempts retained")
		_eq(JSON.parse_string(str(rows[0].get("payload_json", ""))), {"event": "send"}, "send payload retained")
	if start_version == 100:
		_check_rebuild(database, root)
	_eq(database.close(), OK, "close upgraded database")
	database = null
	_verify_header(root.path_join(SCOPE).path_join("history.db"))


func _check_rollback(root: String) -> void:
	var sqlite: Object = _seed(root)
	var access: Access = Access.new(sqlite)
	_check(MediaMigration.migrate(access).get("ok", false), "prepare failed v101 migration")
	_check(access.execute("UPDATE sync_state SET next_end=9,baseline_index=10").get("ok", false), "seed progress")
	var failing: FailingAccess = FailingAccess.new(sqlite)
	var result: Dictionary = V2Migration.migrate(failing)
	_eq(result.get("code", ""), "TEST_MIGRATION_ABORT", "controlled failure reaches real migrator")
	_eq(result.get("transaction", {}).get("phase", ""), "rolled_back", "failed migration rolls back")
	_eq(_version(access), 101, "failed migration does not advance user_version")
	_check(not access.get_column_names("messages").has("history_epoch"), "added columns rolled back")
	_eq(access.get_first_row(access.query("SELECT next_end FROM sync_state")).get("next_end", -1), 9,
		"progress update rolled back")
	_eq(access.get_rows(access.query("SELECT * FROM local_messages")).size(), 1, "pending queue survives rollback")
	failing = null
	access = null
	_check(sqlite.close_db(), "close rolled-back fixture")
	sqlite = null
	var database: Database = Database.new()
	_check(database.open(root, SCOPE).get("ok", false), "repository retries migration after rollback")
	_eq(database.close(), OK, "close retried migration")
	database = null


func _check_rebuild(database: Database, root: String) -> void:
	var rebuilt: Dictionary = database.execute("reset_scope", {"scope": SCOPE})
	_check(rebuilt.get("ok", false), "explicit reset rebuilds cache")
	var recovery: Dictionary = rebuilt.get("data", {}).get("recovery", {})
	_eq(recovery.get("outcome", ""), "rebuilt", "rebuild outcome")
	_eq(recovery.get("archived", false), true, "original database archived")
	var backup: String = root.path_join(SCOPE).path_join(str(recovery.get("backup_id", "")))
	_check(FileAccess.file_exists(backup.path_join("metadata.json")), "recovery metadata persisted")
	_eq(Database.consume_last_recovery_notice(SCOPE), recovery, "rebuild notice matches return value")
	_eq(Database.consume_last_recovery_notice(SCOPE), {}, "notice consumed once")
	_eq(database.execute("read_latest", {"scope": SCOPE}).get("data", {}).get("messages", [1]), [],
		"rebuilt database is empty")


func _version(access: Access) -> int:
	return int(access.get_first_row(access.query("PRAGMA user_version")).get("user_version", -1))


func _verify_header(path: String) -> void:
	var sqlite: Object = ClassDB.instantiate("SQLite")
	sqlite.set("path", path)
	sqlite.set("verbosity_level", 0)
	_check(sqlite.open_db(), "open migrated header")
	var access: Access = Access.new(sqlite)
	_eq(_version(access), 103, "repository completed migration to 103")
	access = null
	_check(sqlite.close_db(), "close migrated header")
	sqlite = null
