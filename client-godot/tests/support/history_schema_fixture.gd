extends RefCounted
const Schema = preload("res://src/storage/history_schema.gd")


static func v101() -> String:
	var schema := Schema.CREATE_SCHEMA.replace("\r\n", "\n")
	for table in ["messages", "sync_state"]:
		schema = _remove_columns(schema, table, ["user_id", "character_id", "history_epoch", "client_request_id", "media_json", "body_json", "latest_index"])
	schema = _remove_columns(schema, "local_messages", ["server_uuid", "server_index", "history_epoch"])
	var added := schema.split("CREATE TABLE history_coverage")[1].split("CREATE TABLE dynamic_posts")[0]
	return schema.replace("CREATE TABLE history_coverage" + added, "")


static func _remove_columns(schema: String, table: String, excluded: Array) -> String:
	var start := schema.find("CREATE TABLE " + table + " (")
	var first_column := schema.find("\n", start) + 1
	var end := schema.find("\n);", first_column)
	var columns := schema.substr(first_column, end - first_column).split("\n")
	var kept: Array[String] = []
	for column in columns:
		if column.strip_edges().get_slice(" ", 0).trim_suffix(",") not in excluded:
			kept.append(column)
	kept[kept.size() - 1] = kept.back().trim_suffix(",")
	return schema.substr(0, first_column) + "\n".join(kept) + schema.substr(end)
