extends RefCounted
## v100 -> v101: widen media kinds while preserving history and the pending queue.
## Later additive upgrades (v2 history and receipt identity) run from the normal chain.
const Schema = preload("res://src/storage/history_schema.gd")


static func migrate(access: RefCounted) -> Dictionary:
	return access.transaction(func(): return _apply(access), "media_schema_upgrade")


static func _apply(access: RefCounted) -> Dictionary:
	var statements := """
ALTER TABLE messages RENAME TO messages_v100;
ALTER TABLE local_messages RENAME TO local_messages_v100;
DROP INDEX messages_server_index;
DROP INDEX local_messages_seq;
CREATE TABLE messages (
  id TEXT PRIMARY KEY,
  server_index INTEGER NOT NULL,
  role TEXT NOT NULL CHECK(role IN ('user','agent','system')),
  kind TEXT NOT NULL CHECK(kind IN ('text','image','sing','cmd','audio','call','voice_call')),
  content TEXT NOT NULL DEFAULT '',
  sent_ts_ms INTEGER NOT NULL,
  created_at_ms INTEGER NOT NULL
);
CREATE UNIQUE INDEX messages_server_index ON messages(server_index);
CREATE TABLE local_messages (
  id TEXT PRIMARY KEY,
  local_seq INTEGER NOT NULL,
  role TEXT NOT NULL CHECK(role IN ('user','agent','system')),
  kind TEXT NOT NULL CHECK(kind IN ('text','image','sing','cmd','audio','call','voice_call')),
  content TEXT NOT NULL DEFAULT '',
  sent_ts_ms INTEGER NOT NULL,
  state TEXT NOT NULL CHECK(state IN
    ('waiting_history','pending','sending','sent','failed','received')),
  error_code TEXT NOT NULL DEFAULT '',
  stream_complete INTEGER NOT NULL DEFAULT 1,
  payload_json TEXT NOT NULL DEFAULT '',
  attempts INTEGER NOT NULL DEFAULT 0,
  created_at_ms INTEGER NOT NULL,
  updated_at_ms INTEGER NOT NULL
);
CREATE UNIQUE INDEX local_messages_seq ON local_messages(local_seq);
INSERT INTO messages(id,server_index,role,kind,content,sent_ts_ms,created_at_ms)
SELECT id,server_index,role,kind,content,sent_ts_ms,created_at_ms FROM messages_v100;
INSERT INTO local_messages(id,local_seq,role,kind,content,sent_ts_ms,state,error_code,
  stream_complete,payload_json,attempts,created_at_ms,updated_at_ms)
SELECT id,local_seq,role,kind,content,sent_ts_ms,state,error_code,
  stream_complete,payload_json,attempts,created_at_ms,updated_at_ms FROM local_messages_v100;
DROP TABLE messages_v100;
DROP TABLE local_messages_v100;
"""
	var result: Dictionary = access.execute_block(statements)
	if not result.ok:
		return result
	return access.execute(Schema.SET_VERSION % 101)
