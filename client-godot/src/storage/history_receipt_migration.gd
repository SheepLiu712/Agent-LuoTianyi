extends RefCounted
## v102 -> v103: persist the server identity attached to a local send receipt.
## Additive only: the in-flight local queue must survive the upgrade.

const Installer = preload("res://src/storage/history_schema_installer.gd")


static func migrate(access: RefCounted) -> Dictionary:
	return access.transaction(func(): return _apply(access), "history_receipt_upgrade")


static func _apply(access: RefCounted) -> Dictionary:
	var statements := """
ALTER TABLE local_messages ADD COLUMN server_uuid TEXT NOT NULL DEFAULT '';
ALTER TABLE local_messages ADD COLUMN server_index INTEGER NOT NULL DEFAULT -1;
ALTER TABLE local_messages ADD COLUMN history_epoch TEXT NOT NULL DEFAULT '';
"""
	var result: Dictionary = access.execute_block(statements)
	if not result.ok:
		return result
	return Installer.set_version(access)
