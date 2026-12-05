extends RefCounted
## 新库初始化：只负责「把空库变成可用的目标版本库」。
## 事务归属在调用方：本类不开事务，调用方必须把 install/set_version 包在同一个事务里。
## user_version 最后写，避免建表中途崩溃留下「版本已标记、结构却不完整」的坏库。

const Schema = preload("res://src/storage/local_database_schema.gd")
const SqliteStatementExecutor = preload("res://src/storage/sqlite_statement_executor.gd")


## 建聊天、覆盖/媒体与动态表，并写入绑定 scope 的单行状态。
static func install(
		access: SqliteStatementExecutor,
		scope: String,
		target_version: int = Schema.VERSION) -> Dictionary:
	var created: Dictionary = access.execute_block(Schema.CREATE_SCHEMA)
	if not created.ok:
		return created
	var chat: Dictionary = access.execute(Schema.INSTALL_CHAT_STATE, [scope])
	if not chat.ok:
		return chat
	var dynamics: Dictionary = access.execute(Schema.INSTALL_DYNAMICS_STATE, [scope])
	if not dynamics.ok:
		return dynamics
	return set_version(access, target_version)


## user_version 是最后一道写入：结构没建全之前不宣称已完成迁移。
static func set_version(access: SqliteStatementExecutor, target_version: int) -> Dictionary:
	return access.execute(Schema.SET_VERSION % target_version)


## SQLite 没有 ADD COLUMN IF NOT EXISTS：逐列判存后再补，兼容已经部分升级过的库。
static func ensure_columns(
		access: SqliteStatementExecutor,
		table: String,
		columns: Dictionary) -> Dictionary:
	var present: Array = access.get_column_names(table)
	for column in columns:
		if present.has(column):
			continue
		var altered: Dictionary = access.execute(
			Schema.ADD_COLUMN % [table, column, columns[column]]
		)
		if not altered.ok:
			return altered
	return SqliteStatementExecutor.make_success()
