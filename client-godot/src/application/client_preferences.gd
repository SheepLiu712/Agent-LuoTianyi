extends RefCounted
## Client-local preferences. The injected store owns serialization and atomic disk writes.
signal changed(keys: Array[String])
signal section_changed(section: String)

const SECTIONS := {
	"appearance": {
		"theme_mode": "light", "ui_style": "flat", "crystal_alpha": 0.72,
		"icon_style": "svg", "accent_preset": "tianyi",
		"bubble_me_color": "#cbe9ff", "bubble_role_color": "#f2f7fb",
		"chat_wallpaper_enabled": false, "chat_wallpaper_path": "",
		"chat_wallpaper_blur": 6, "chat_wallpaper_mask": 35,
		"font_family": "default", "chat_font_size": 14, "chat_density": "standard",
		"image_thumb_max": 250, "reduced_motion": false,
	},
	"chat": {
		"send_shortcut": "enter", "paste_image_action": "stage", "default_preview_image": true,
		"timestamp_format": "absolute", "time_group_minutes": 5, "history_new_reply_behavior": "prompt",
		"quick_prompts": ["今天过得怎么样？", "陪我听首歌吧", "给我讲讲你最近的事", "晚安～"],
		"show_quick_prompts_empty": true, "show_quick_prompts_composer": false,
	},
	"voice": {
		"voice_auto_play": true, "audio_output_device": "Default", "voice_speed": 1.0,
		"voice_pause_on_typing": false, "voice_pause_on_blur": true,
	},
	"avatar": {
		"avatar_eye_follow": true, "avatar_report_touch": true, "avatar_show_unread_card": true,
		"avatar_bg_path": "", "local_chat_title": "和天依聊聊", "local_agent_avatar_path": "",
		"avatar_fps": 60, "avatar_pause_on_inactive": true,
	},
	"window": {"workspace_layout": "avatar_left", "always_on_top": false, "close_action": "exit", "ui_scale": 0.0},
	"storage": {"cache_limit_mib": 512, "media_root": ""},
	"advanced": {
		"debug_log_enabled": false, "network_timeout_profile": "standard",
		"history_page_size": 30, "dynamics_retention_days": 90,
	},
}
const OPTIONS := {
	"theme_mode": ["light", "dark", "system"], "ui_style": ["flat", "crystal"],
	"icon_style": ["svg", "emoji"], "accent_preset": ["tianyi", "aling", "yanhe", "longya", "moke", "qingxian"],
	"bubble_me_color": ["#cbe9ff", "#ffe1c2", "#d6f0df", "#f9d9e4"],
	"bubble_role_color": ["#f2f7fb", "#ffffff", "#f5efe6", "#eef1f3"],
	"font_family": ["default", "yahei", "simhei", "kaiti", "fangsong", "consolas"],
	"chat_font_size": [13, 14, 16], "chat_density": ["compact", "standard", "spacious"],
	"image_thumb_max": [180, 250, 320], "send_shortcut": ["enter", "ctrl_enter"],
	"paste_image_action": ["stage", "send"], "timestamp_format": ["absolute", "relative"],
	"time_group_minutes": [3, 5, 10], "history_new_reply_behavior": ["prompt", "scroll"],
	"voice_speed": [0.8, 1.0, 1.25, 1.5], "avatar_fps": [30, 60],
	"workspace_layout": ["avatar_left", "avatar_right", "focus_chat"], "close_action": ["exit", "tray"],
	"ui_scale": [0.0, 0.85, 1.0, 1.25, 1.5], "cache_limit_mib": [128, 256, 512, 1024],
	"network_timeout_profile": ["standard", "weak"], "history_page_size": [30, 50],
	"dynamics_retention_days": [30, 90, 365],
}
const RANGES := {"crystal_alpha": [0.40, 0.95], "chat_wallpaper_blur": [0, 20], "chat_wallpaper_mask": [-60, 60]}
const LEGACY_KEYS := {
	"ui_style": "style", "icon_style": "icons", "reduced_motion": "reduced_motion",
	"default_preview_image": "default_preview_image", "cache_limit_mib": "cache_limit_mib", "media_root": "media_root",
}
const PALETTES := {
	"tianyi": ["66ccff", "4dc2ff", "1278ad", "e6f6ff", "d3ecfa"],
	"aling": ["ee0000", "d40000", "b30000", "ffebeb", "ffd6d6"],
	"yanhe": ["00ffcc", "00e0b4", "008f73", "e6fff9", "ccfff3"],
	"longya": ["006666", "005252", "004d4d", "e6f4f4", "cce6e6"],
	"moke": ["0080ff", "006ee6", "0059b3", "e6f2ff", "cce5ff"],
	"qingxian": ["ffff00", "e6d900", "8f7a00", "fffde6", "fff9c4"],
}
var _store: Resource
var _logger: RefCounted
var _values: Dictionary = defaults()


func set_logger(logger: RefCounted) -> void:
	_logger = logger


func configure(store: Resource) -> void:
	_store = store
	_values = defaults()
	if _store == null:
		return
	var error: Error = _store.load_settings()
	if error != OK and error != ERR_FILE_NOT_FOUND:
		_log_load_error(error)
	for key in _values:
		var raw: Variant = _read_value(key)
		var normalized := _normalize(key, raw, true)
		if normalized.ok:
			_values[key] = normalized.value


func _log_load_error(error: Error) -> void:
	if _logger != null:
		_logger.record_as("business", "settings_preference", {
			"phase": "loading", "code": "INVALID_CONFIG", "level": "WARN",
			"detail": "client_preferences load failed: %s" % error_string(error)})


func _read_value(key: String) -> Variant:
	var fallback: Variant = get_default(key)
	if LEGACY_KEYS.has(key):
		fallback = _store.get_value("ui", LEGACY_KEYS[key], fallback)
	return _store.get_value(section_of(key), key, fallback)


func get_value(key: String) -> Variant:
	return _copy(_values.get(key))


func get_default(key: String) -> Variant:
	return _copy(SECTIONS.get(section_of(key), {}).get(key))


func get_all() -> Dictionary:
	return _values.duplicate(true)


func get_section_values(section: String) -> Dictionary:
	var result := {}
	for key in SECTIONS.get(section, {}):
		result[key] = get_value(key)
	return result


func save_values(updates: Dictionary) -> Error:
	var next := _validated_updates(updates)
	if not next.ok:
		return ERR_INVALID_PARAMETER
	if _store == null:
		return ERR_UNCONFIGURED
	var snapshot := _snapshot(next.values)
	_write_values(next.values)
	var error: Error = _store.save_settings()
	if error != OK:
		_restore(snapshot)
		return error
	_commit(next.values)
	return OK


func _validated_updates(updates: Dictionary) -> Dictionary:
	var values := {}
	for key in updates:
		if not key is String or section_of(key).is_empty():
			return {"ok": false}
		var result := _normalize(key, updates[key])
		if not result.ok:
			return {"ok": false}
		values[key] = result.value
	return {"ok": true, "values": values}


func _snapshot(updates: Dictionary) -> Array[Dictionary]:
	var snapshot: Array[Dictionary] = []
	for key in updates:
		for address in _addresses(key):
			snapshot.append({"section": address[0], "key": address[1],
				"value": _copy(_store.get_value(address[0], address[1], null))})
	return snapshot


func _write_values(updates: Dictionary) -> void:
	for key in updates:
		for address in _addresses(key):
			_store.set_value(address[0], address[1], _copy(updates[key]))


func _restore(snapshot: Array[Dictionary]) -> void:
	for entry in snapshot:
		_store.set_value(entry.section, entry.key, entry.value)


func _commit(updates: Dictionary) -> void:
	var keys: Array[String] = []
	var sections: Array[String] = []
	for key in updates:
		if _values[key] == updates[key]:
			continue
		_values[key] = _copy(updates[key])
		keys.append(key)
		var section := section_of(key)
		if not sections.has(section):
			sections.append(section)
	if keys.is_empty():
		return
	changed.emit(keys)
	for section in sections:
		section_changed.emit(section)


func reset_section(section: String) -> Error:
	if not SECTIONS.has(section):
		return ERR_INVALID_PARAMETER
	return save_values(SECTIONS[section].duplicate(true))


func reset_all() -> Error:
	return save_values(defaults())


static func defaults() -> Dictionary:
	var result := {}
	for section in SECTIONS:
		result.merge(SECTIONS[section].duplicate(true))
	return result


static func section_of(key: String) -> String:
	for section in SECTIONS:
		if SECTIONS[section].has(key):
			return section
	return ""


static func accent_palette(preset: String) -> Dictionary:
	var colors: Array = PALETTES.get(preset, PALETTES.tianyi)
	return {"accent": Color(colors[0]), "hover": Color(colors[1]), "deep": Color(colors[2]),
		"soft": Color(colors[3]), "tint": Color(colors[4])}


static func _addresses(key: String) -> Array:
	var addresses := [[section_of(key), key]]
	if LEGACY_KEYS.has(key):
		addresses.append(["ui", LEGACY_KEYS[key]])
	return addresses


static func _copy(value: Variant) -> Variant:
	return value.duplicate(true) if value is Array or value is Dictionary else value


func _normalize(key: String, value: Variant, reading: bool = false) -> Dictionary:
	var fallback: Variant = get_default(key)
	if not _compatible_type(value, fallback):
		return {"ok": false}
	if reading and key == "cache_limit_mib" and value == 2048:
		return {"ok": true, "value": 2048}
	if OPTIONS.has(key) and not OPTIONS[key].has(value):
		return {"ok": false}
	if RANGES.has(key):
		value = clampf(float(value), RANGES[key][0], RANGES[key][1])
	if fallback is int:
		value = int(value)
	return {"ok": true, "value": _normalize_content(key, value)}


static func _compatible_type(value: Variant, fallback: Variant) -> bool:
	if fallback is int or fallback is float:
		return (value is int or value is float) and is_finite(float(value))
	return typeof(value) == typeof(fallback)


static func _normalize_content(key: String, value: Variant) -> Variant:
	if key == "quick_prompts":
		return _clean_prompts(value)
	if key == "local_chat_title":
		var title: String = value.strip_edges().left(32)
		return "和天依聊聊" if title.is_empty() else title
	return _copy(value)


static func _clean_prompts(items: Array) -> Array[String]:
	var prompts: Array[String] = []
	for item in items:
		if not item is String:
			continue
		var text: String = item.strip_edges().left(60)
		if not text.is_empty():
			prompts.append(text)
		if prompts.size() == 12:
			break
	return prompts
