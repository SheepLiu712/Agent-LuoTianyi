extends RefCounted
## v101 的 offset 不能转换为正式序号：保留旧行与待发队列，清除分页基线后重拉。
const Installer = preload("res://src/storage/history_schema_installer.gd")
const Schema = preload("res://src/storage/history_schema.gd")


static func migrate(access: RefCounted) -> Dictionary:
	return access.transaction(func(): return _apply(access), "history_v2_upgrade")


static func _apply(access: RefCounted) -> Dictionary:
	var statements := """
ALTER TABLE messages ADD COLUMN user_id TEXT NOT NULL DEFAULT '';
ALTER TABLE messages ADD COLUMN character_id TEXT NOT NULL DEFAULT '';
ALTER TABLE messages ADD COLUMN history_epoch TEXT NOT NULL DEFAULT '';
ALTER TABLE messages ADD COLUMN client_request_id TEXT NOT NULL DEFAULT '';
ALTER TABLE messages ADD COLUMN media_json TEXT NOT NULL DEFAULT '[]';
ALTER TABLE messages ADD COLUMN body_json TEXT NOT NULL DEFAULT '{}';
ALTER TABLE sync_state ADD COLUMN user_id TEXT NOT NULL DEFAULT '';
ALTER TABLE sync_state ADD COLUMN character_id TEXT NOT NULL DEFAULT '';
ALTER TABLE sync_state ADD COLUMN history_epoch TEXT NOT NULL DEFAULT '';
ALTER TABLE sync_state ADD COLUMN latest_index INTEGER NOT NULL DEFAULT 0;
ALTER TABLE local_messages ADD COLUMN server_uuid TEXT NOT NULL DEFAULT '';
ALTER TABLE local_messages ADD COLUMN server_index INTEGER NOT NULL DEFAULT -1;
ALTER TABLE local_messages ADD COLUMN history_epoch TEXT NOT NULL DEFAULT '';
UPDATE sync_state SET next_end=-1,baseline_index=-1,revision=revision+1;
DELETE FROM messages;
"""
	var tables := Schema.CREATE_SCHEMA.split("CREATE TABLE history_coverage")[1].split("CREATE TABLE dynamic_posts")[0]
	var result: Dictionary = access.execute_block(statements + "CREATE TABLE history_coverage" + tables)
	if not result.ok:
		return result
	return Installer.set_version(access)
