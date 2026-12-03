extends RefCounted
## v102 -> v103：持久化本地发送回执对应的服务器身份。
## 纯增量：逐列判存后再补，在途本地队列必须原样存活。

const Schema = preload("res://src/storage/local_database_schema.gd")
const Installer = preload("res://src/storage/local_database_installer.gd")
const SqliteStatementExecutor = preload("res://src/storage/sqlite_statement_executor.gd")


static func migrate(access: SqliteStatementExecutor) -> Dictionary:
	return access.transaction(func() -> Dictionary: return _apply(access), "history_receipt_upgrade")


static func _apply(access: SqliteStatementExecutor) -> Dictionary:
	var columns: Dictionary = Installer.ensure_columns(
		access, "local_messages", Schema.LOCAL_MESSAGES_RECEIPT_COLUMNS
	)
	if not columns.ok:
		return columns
	return Installer.set_version(access, Schema.VERSION_V103)
