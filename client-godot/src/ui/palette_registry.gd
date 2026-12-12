extends RefCounted
## Built-in resources and validated custom palettes share one revisioned registry.

const ColorParser = preload("res://src/ui/color_parser.gd")
const AppearancePalette = preload("res://src/ui/appearance_palette.gd")
const AtomicFileWriter = preload("res://src/storage/atomic_file_writer.gd")
const DEFAULT_PRESET := "tianyi"
const CUSTOM_FILE := "user://custom_palettes.json"

var _entries: Dictionary[String, Dictionary] = {}
var _revision: int = 0


func load_builtins(config: AppearanceConfig) -> void:
	for id: String in config.accent_palettes:
		var value := config.accent_palettes[id] as AppearancePalette
		if value == null:
			continue
		var colors: Dictionary[String, Color] = {
			"accent": value.accent, "hover": value.hover, "deep": value.deep,
			"soft": value.soft, "tint": value.tint,
		}
		_entries[id] = {"builtin": true, "name": id, "colors": colors}
	_revision += 1


func register_palette(id: String, raw_data: Variant, display_name: String = "") -> Dictionary:
	if not _valid_id(id):
		return _result(false, "Palette ID must contain only letters, digits, underscores or hyphens.")
	if has_palette(id):
		return _result(false, "Palette ID already exists: " + id)
	return _store_palette(id, raw_data, display_name)


func update_palette(id: String, raw_data: Variant, display_name: String = "") -> Dictionary:
	if not has_palette(id) or is_builtin(id):
		return _result(false, "Only existing custom palettes can be updated: " + id)
	var name: String = _entries[id]["name"] if display_name.is_empty() else display_name
	return _store_palette(id, raw_data, name)


func unregister_palette(id: String) -> bool:
	if is_builtin(id) or not _entries.erase(id):
		return false
	_revision += 1
	return true


func get_palette(id: String) -> Dictionary[String, Color]:
	var entry: Dictionary = _entries.get(id, _entries.get(DEFAULT_PRESET, {}))
	var colors: Dictionary[String, Color] = {}
	colors.assign(entry.get("colors", {}))
	return colors


func has_palette(id: String) -> bool:
	return _entries.has(id)


func is_builtin(id: String) -> bool:
	return bool(_entries.get(id, {}).get("builtin", false))


func list_palette_ids(include_night: bool = false) -> PackedStringArray:
	var ids := PackedStringArray()
	for id: String in _entries:
		if include_night or id != "night":
			ids.append(id)
	return ids


func get_revision() -> int:
	return _revision


func clear_custom() -> void:
	for id: String in _entries.keys():
		if not is_builtin(id):
			unregister_palette(id)


func load_custom_file(path: String = CUSTOM_FILE) -> Dictionary:
	if not FileAccess.file_exists(path):
		clear_custom()
		return _result(true)
	var file := FileAccess.open(path, FileAccess.READ)
	if file == null:
		return _load_error("Cannot open custom palettes: " + error_string(FileAccess.get_open_error()))
	var text := file.get_as_text()
	var error := file.get_error()
	file.close()
	if error != OK:
		return _load_error("Cannot read custom palettes: " + error_string(error))
	var json := JSON.new()
	if json.parse(text) != OK:
		return _load_error("Invalid custom palette JSON: " + json.get_error_message())
	if not _valid_document(json.data):
		return _load_error("Custom palettes require version 1 and a palettes dictionary.")
	clear_custom()
	return _load_entries(json.data["palettes"])


func save_custom_file(path: String = CUSTOM_FILE) -> Error:
	var palettes: Dictionary = {}
	for id: String in _entries:
		if is_builtin(id):
			continue
		var entry: Dictionary = _entries[id]
		var data: Dictionary = {"name": entry["name"]}
		var colors: Dictionary = entry["colors"]
		for key: String in colors:
			data[key] = ColorParser.to_hex(colors[key])
		palettes[id] = data
	return AtomicFileWriter.write_text(path, JSON.stringify({"version": 1, "palettes": palettes}, "\t"))


func _store_palette(id: String, raw_data: Variant, display_name: String) -> Dictionary:
	var parsed := _parse_palette(raw_data)
	if not parsed["ok"]:
		return _result(false, str(parsed["error"]))
	_entries[id] = {
		"builtin": false, "name": id if display_name.is_empty() else display_name,
		"colors": parsed["colors"].duplicate(true),
	}
	_revision += 1
	return _result(true)


static func _parse_palette(raw_data: Variant) -> Dictionary:
	var overrides: Dictionary = raw_data if raw_data is Dictionary and raw_data.has("accent") else {}
	var accent := ColorParser.try_parse_color(overrides.get("accent", raw_data))
	if not accent["ok"]:
		return _result(false, "Invalid accent color.")
	var colors := _derive_colors(accent["color"])
	for key: String in colors:
		if not overrides.has(key):
			continue
		var parsed := ColorParser.try_parse_color(overrides[key])
		if not parsed["ok"]:
			return _result(false, "Invalid palette color: " + key)
		colors[key] = parsed["color"]
	return {"ok": true, "error": "", "colors": colors}


static func _derive_colors(accent: Color) -> Dictionary[String, Color]:
	return {
		"accent": accent, "hover": accent.darkened(0.10), "deep": accent.darkened(0.25),
		"soft": accent.lerp(Color.WHITE, 0.82), "tint": accent.lerp(Color.WHITE, 0.94),
	}


func _load_entries(palettes: Dictionary) -> Dictionary:
	var loaded := 0
	var skipped := 0
	for id: Variant in palettes:
		var result := _load_entry(id, palettes[id])
		if result["ok"]:
			loaded += 1
		else:
			skipped += 1
			push_warning("Skipping custom palette '%s': %s" % [str(id), result["error"]])
	return {"ok": true, "error": "", "loaded": loaded, "skipped": skipped}


func _load_entry(id: Variant, data: Variant) -> Dictionary:
	if not id is String or not data is Dictionary:
		return _result(false, "Expected a string ID and a palette dictionary.")
	if not data.has("accent") or not data.get("name", "") is String:
		return _result(false, "Expected an accent color and an optional string name.")
	return register_palette(id, data, data.get("name", ""))


static func _valid_document(data: Variant) -> bool:
	if not data is Dictionary:
		return false
	return data.get("version") == 1 and data.get("palettes") is Dictionary


static func _valid_id(id: String) -> bool:
	return RegEx.create_from_string("^[A-Za-z0-9_][A-Za-z0-9_-]*\\z").search(id) != null


static func _load_error(message: String) -> Dictionary:
	push_warning(message)
	return _result(false, message)


static func _result(ok: bool, error: String = "") -> Dictionary:
	return {"ok": ok, "error": error}
