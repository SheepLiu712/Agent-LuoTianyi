extends RefCounted
## v101 -> v102：服务器历史改用正式序号。
## 保留本地待发队列，清空服务器历史并重建覆盖表，之后由同步层重新拉取。

const Schema = preload("res://src/storage/local_database_schema.gd")
const Installer = preload("res://src/storage/local_database_installer.gd")
const SqliteStatementExecutor = preload("res://src/storage/sqlite_statement_executor.gd")


static func migrate(access: SqliteStatementExecutor) -> Dictionary:
	return access.transaction(func() -> Dictionary: return _apply(access), "history_v2_upgrade")


static func _apply(access: SqliteStatementExecutor) -> Dictionary:
	var messages: Dictionary = Installer.ensure_columns(
		access, "messages", Schema.MESSAGES_V2_COLUMNS
	)
	if not messages.ok:
		return messages
	var sync_state: Dictionary = Installer.ensure_columns(
		access, "sync_state", Schema.SYNC_STATE_V2_COLUMNS
	)
	if not sync_state.ok:
		return sync_state
	var reset: Dictionary = access.execute(Schema.RESET_SYNC_PROGRESS)
	if not reset.ok:
		return reset
	var cleared: Dictionary = access.execute(Schema.DELETE_ALL_SERVER_MESSAGES)
	if not cleared.ok:
		return cleared
	if not access.has_table("history_coverage"):
		var created: Dictionary = access.execute_block(Schema.CREATE_HISTORY_COVERAGE)
		if not created.ok:
			return created
	return Installer.set_version(access, Schema.VERSION_V102)
