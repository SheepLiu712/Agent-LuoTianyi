extends RefCounted
## v100 -> v101：重建聊天表以扩宽媒体类型，保留历史行与在途队列。
## 后续增量升级（正式序号与回执身份）由正常迁移链继续执行。

const Schema = preload("res://src/storage/local_database_schema.gd")
const Installer = preload("res://src/storage/local_database_installer.gd")
const SqliteStatementExecutor = preload("res://src/storage/sqlite_statement_executor.gd")


static func migrate(access: SqliteStatementExecutor) -> Dictionary:
	return access.transaction(func() -> Dictionary: return _apply(access), "media_schema_upgrade")


static func _apply(access: SqliteStatementExecutor) -> Dictionary:
	var result: Dictionary = access.execute_block(Schema.UPGRADE_MEDIA_SCHEMA)
	if not result.ok:
		return result
	return Installer.set_version(access, Schema.VERSION_V101)
