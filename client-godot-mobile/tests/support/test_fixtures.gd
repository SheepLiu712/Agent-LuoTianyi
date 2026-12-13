extends RefCounted
## Loads the shared chat.v1 fixtures without copying their data into the tests.

const RELATIVE_DIR := "contracts/chat_v1/fixtures"


static func load_json(name: String) -> Variant:
	var project_dir := ProjectSettings.globalize_path("res://")
	var path := (
		project_dir.path_join("..").path_join(RELATIVE_DIR).path_join(name).simplify_path()
	)
	var file := FileAccess.open(path, FileAccess.READ)
	if file == null:
		push_error("chat.v1 fixture not found: %s" % path)
		return null
	var parsed: Variant = JSON.parse_string(file.get_as_text())
	if parsed == null:
		push_error("chat.v1 fixture is not valid JSON: %s" % path)
	return parsed
