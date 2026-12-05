extends RefCounted
## Client-local preferences. The injected store owns serialization and atomic disk writes.
signal values_changed(keys: Array[String])

const AudioDeviceService = preload("res://src/platform/audio_device_service.gd")
const Defaults = preload("res://src/network/network_defaults.gd")
const HistorySyncPolicy = preload("res://src/session/history_sync_policy.gd")
const AvatarDriver = preload("res://src/avatar/avatar_driver.gd")
const SettingsStore = preload("res://src/storage/settings_store.gd")
const ClientLog = preload("res://src/logging/client_log.gd")

const THEME_LIGHT := "light"
const THEME_DARK := "dark"
const THEME_SYSTEM := "system"
const THEME_NIGHT_ACCENT := "night"
const NIGHT_ACCENT_SWATCH := Color("1d2a35")
const WORKSPACE_AVATAR_LEFT := "avatar_left"
const WORKSPACE_AVATAR_RIGHT := "avatar_right"
const WORKSPACE_FOCUS_CHAT := "focus_chat"
const KEY_THEME_MODE := "theme_mode"
const KEY_WORKSPACE_LAYOUT := "workspace_layout"

const CHAT_DENSITY_COMPACT := "compact"
const CHAT_DENSITY_STANDARD := "standard"
const CHAT_DENSITY_SPACIOUS := "spacious"
const TIMESTAMP_ABSOLUTE := "absolute"
const TIMESTAMP_RELATIVE := "relative"
const HISTORY_NEW_REPLY_PROMPT := "prompt"
const HISTORY_NEW_REPLY_SCROLL := "scroll"
const KEY_CACHE_LIMIT_MIB := "cache_limit_mib"
const KEY_MEDIA_ROOT := "media_root"
const DEFAULT_CHAT_TITLE := "和天依聊聊"
const MAX_CHAT_TITLE_CHARS := 32
const MAX_QUICK_PROMPT_COUNT := 12
const MAX_QUICK_PROMPT_CHARS := 60
const LEGACY_CACHE_LIMIT_MIB := 2048
const RESULT_OK := "ok"
const RESULT_VALUE := "value"

const SECTIONS := {
	"appearance": {
		KEY_THEME_MODE: THEME_LIGHT, "ui_style": "flat", "crystal_alpha": 0.72,
		"accent_preset": "tianyi",
		"chat_wallpaper_enabled": false, "chat_wallpaper_path": "",
		"chat_wallpaper_blur": 6, "chat_wallpaper_mask": 35,
		"font_family": "default", "chat_font_size": 14, "chat_density": CHAT_DENSITY_STANDARD,
		"image_thumb_max": 250, "reduced_motion": false,
	},
	"chat": {
		"send_shortcut": "enter", "paste_image_action": "stage", "default_preview_image": true,
		"timestamp_format": TIMESTAMP_ABSOLUTE, "time_group_minutes": 5,
		"history_new_reply_behavior": HISTORY_NEW_REPLY_PROMPT,
		"quick_prompts": ["今天过得怎么样？", "陪我听首歌吧", "给我讲讲你最近的事", "晚安～"],
		"show_quick_prompts_empty": true, "show_quick_prompts_composer": false,
	},
	"voice": {
		"voice_auto_play": true, "audio_output_device": AudioDeviceService.DEFAULT_OUTPUT_DEVICE, "voice_speed": 1.0,
		"voice_pause_on_typing": false, "voice_pause_on_blur": true,
	},
	"avatar": {
		"avatar_eye_follow": true, "avatar_report_touch": true, "avatar_show_unread_card": true,
		"avatar_bg_path": "", "local_chat_title": DEFAULT_CHAT_TITLE, "local_agent_avatar_path": "",
		"avatar_fps": AvatarDriver.DEFAULT_TARGET_FPS, "avatar_pause_on_inactive": true,
	},
	"window": {
		KEY_WORKSPACE_LAYOUT: WORKSPACE_AVATAR_LEFT,
		"always_on_top": false,
		"close_action": "exit",
		"ui_scale": 0.0,
	},
	"storage": {KEY_CACHE_LIMIT_MIB: 512, KEY_MEDIA_ROOT: ""},
	"advanced": {
		"debug_log_enabled": false, "network_timeout_profile": Defaults.PROFILE_STANDARD,
		"history_page_size": HistorySyncPolicy.PAGE_SIZE, "dynamics_retention_days": 90,
		"avatar_mouse_bounce": false,
	},
}
const OPTIONS := {
	KEY_THEME_MODE: [THEME_LIGHT, THEME_DARK, THEME_SYSTEM], "ui_style": ["flat", "crystal"],
	"accent_preset": ["tianyi", "aling", "yanhe", "longya", "moke", "qingxian"],
	"font_family": ["default", "yahei", "simhei", "kaiti", "fangsong", "consolas"],
	"chat_font_size": [13, 14, 16],
	"chat_density": [CHAT_DENSITY_COMPACT, CHAT_DENSITY_STANDARD, CHAT_DENSITY_SPACIOUS],
	"image_thumb_max": [180, 250, 320], "send_shortcut": ["enter", "ctrl_enter"],
	"paste_image_action": ["stage", "send"],
	"timestamp_format": [TIMESTAMP_ABSOLUTE, TIMESTAMP_RELATIVE],
	"time_group_minutes": [3, 5, 10],
	"history_new_reply_behavior": [HISTORY_NEW_REPLY_PROMPT, HISTORY_NEW_REPLY_SCROLL],
	"voice_speed": [0.8, 1.0, 1.25, 1.5], "avatar_fps": AvatarDriver.SUPPORTED_TARGET_FPS,
	KEY_WORKSPACE_LAYOUT: [WORKSPACE_AVATAR_LEFT, WORKSPACE_AVATAR_RIGHT, WORKSPACE_FOCUS_CHAT],
	"close_action": ["exit", "tray"],
	"ui_scale": [0.0, 0.85, 1.0, 1.25, 1.5], "cache_limit_mib": [128, 256, 512, 1024],
	"network_timeout_profile": [Defaults.PROFILE_STANDARD, Defaults.PROFILE_WEAK],
	"history_page_size": HistorySyncPolicy.SUPPORTED_PAGE_SIZES,
	"dynamics_retention_days": [30, 90, 365],
}
const RANGES := {"crystal_alpha": [0.40, 0.95], "chat_wallpaper_blur": [0, 20], "chat_wallpaper_mask": [-60, 60]}
const LEGACY_KEYS := {
	"ui_style": "style", "reduced_motion": "reduced_motion",
	"default_preview_image": "default_preview_image", "cache_limit_mib": "cache_limit_mib", "media_root": "media_root",
}
const PALETTES := {
	"tianyi": ["66ccff", "4dc2ff", "1278ad", "e6f6ff", "d3ecfa"],
	"aling": ["ee0000", "d40000", "b30000", "ffebeb", "ffd6d6"],
	"yanhe": ["00ffcc", "00e0b4", "007a5e", "e6fff9", "ccfff3"],
	"longya": ["006666", "005252", "004d4d", "e6f4f4", "cce6e6"],
	"moke": ["0080ff", "006ee6", "0059b3", "e6f2ff", "cce5ff"],
	"qingxian": ["ffff00", "e6d900", "6e5c00", "fffde6", "fff9c4"],
	"night": ["8cd8ff", "a6e2ff", "4fa8c9", "1e3442", "243c4c"],
}
var _store: SettingsStore
var _logger: ClientLog
var _values: Dictionary[String, Variant] = {}


func set_logger(logger: ClientLog) -> void:
	_logger = logger


func configure(store: SettingsStore) -> void:
	_store = store
	_values = get_defaults()
	if _store == null:
		return
	var error: Error = _store.load_settings()
	if error != OK and error != ERR_FILE_NOT_FOUND:
		_log_load_error(error)
	for key in _values:
		var raw: Variant = _read_value(key)
		var normalized: Dictionary[String, Variant] = normalize_value(key, raw, true)
		if bool(normalized.get(RESULT_OK, false)):
			_values[key] = normalized.get(RESULT_VALUE)


func _log_load_error(error: Error) -> void:
	if _logger != null:
		_logger.record_as("business", "settings_preference", {
			"phase": "loading", "code": "INVALID_CONFIG", "level": "WARN",
			"detail": "client_preferences load failed: %s" % error_string(error)})


func _read_value(key: String) -> Variant:
	var fallback: Variant = get_default(key)
	if LEGACY_KEYS.has(key):
		fallback = _store.get_value("ui", LEGACY_KEYS[key], fallback)
	return _store.get_value(find_section(key), key, fallback)


func get_value(key: String) -> Variant:
	return _copy(_values.get(key, get_default(key)))


func get_default(key: String) -> Variant:
	return _copy(SECTIONS.get(find_section(key), {}).get(key))


func get_all() -> Dictionary[String, Variant]:
	return _values.duplicate(true)


func save_values(updates: Dictionary) -> Error:
	var next: Dictionary[String, Variant] = _validated_updates(updates)
	if not bool(next.get(RESULT_OK, false)):
		return ERR_INVALID_PARAMETER
	if _store == null:
		return ERR_UNCONFIGURED
	var values: Dictionary = next.get("values", {})
	var snapshot: Array[Dictionary] = _snapshot(values)
	_write_values(values)
	var error: Error = _store.save_settings()
	if error != OK:
		_restore(snapshot)
		return error
	_commit(values)
	return OK


func _validated_updates(updates: Dictionary) -> Dictionary[String, Variant]:
	var values: Dictionary[String, Variant] = {}
	for key in updates:
		if not key is String or find_section(key).is_empty():
			return {RESULT_OK: false}
		var result: Dictionary[String, Variant] = normalize_value(key, updates[key])
		if not bool(result.get(RESULT_OK, false)):
			return {RESULT_OK: false}
		values[key] = result.get(RESULT_VALUE)
	return {RESULT_OK: true, "values": values}


func _snapshot(updates: Dictionary) -> Array[Dictionary]:
	var snapshot: Array[Dictionary] = []
	for key in updates:
		for address: Dictionary in _addresses(key):
			var section := str(address.get("section", ""))
			var address_key := str(address.get("key", ""))
			snapshot.append({"section": section, "key": address_key,
				"value": _copy(_store.get_value(section, address_key, null))})
	return snapshot


func _write_values(updates: Dictionary) -> void:
	for key in updates:
		for address: Dictionary in _addresses(key):
			_store.set_value(str(address.get("section", "")), str(address.get("key", "")), _copy(updates[key]))


func _restore(snapshot: Array[Dictionary]) -> void:
	for entry in snapshot:
		_store.set_value(str(entry.get("section", "")), str(entry.get("key", "")), entry.get("value"))


func _commit(updates: Dictionary) -> void:
	var keys: Array[String] = []
	for key in updates:
		if _values[key] == updates[key]:
			continue
		_values[key] = _copy(updates[key])
		keys.append(key)
	if keys.is_empty():
		return
	values_changed.emit(keys)


func reset_all() -> Error:
	return save_values(get_defaults())


static func get_defaults() -> Dictionary[String, Variant]:
	var result: Dictionary[String, Variant] = {}
	for section in SECTIONS:
		result.merge(SECTIONS[section].duplicate(true))
	return result


static func find_section(key: String) -> String:
	for section in SECTIONS:
		if SECTIONS[section].has(key):
			return section
	return ""


static func get_accent_palette(preset: String) -> Dictionary[String, Color]:
	var colors: Array = PALETTES.get(preset, PALETTES["tianyi"])
	return {"accent": Color(colors[0]), "hover": Color(colors[1]), "deep": Color(colors[2]),
		"soft": Color(colors[3]), "tint": Color(colors[4])}


static func get_night_accent_palette() -> Dictionary[String, Color]:
	return get_accent_palette(THEME_NIGHT_ACCENT)


static func get_accent_swatch_color(preset: String) -> Color:
	if preset == THEME_NIGHT_ACCENT:
		return NIGHT_ACCENT_SWATCH
	return get_accent_palette(preset).get("accent", Color("66ccff"))


static func has_option(key: String, value: Variant) -> bool:
	var options: Array = OPTIONS.get(key, [])
	return not options.is_empty() and options.has(value)


static func _addresses(key: String) -> Array[Dictionary]:
	var addresses: Array[Dictionary] = [{"section": find_section(key), "key": key}]
	if LEGACY_KEYS.has(key):
		addresses.append({"section": "ui", "key": LEGACY_KEYS[key]})
	return addresses


static func _copy(value: Variant) -> Variant:
	return value.duplicate(true) if value is Array or value is Dictionary else value


func normalize_value(key: String, value: Variant, reading: bool = false) -> Dictionary[String, Variant]:
	var fallback: Variant = get_default(key)
	if not _compatible_type(value, fallback):
		return {RESULT_OK: false}
	if reading and key == KEY_CACHE_LIMIT_MIB and value == LEGACY_CACHE_LIMIT_MIB:
		return {RESULT_OK: true, RESULT_VALUE: LEGACY_CACHE_LIMIT_MIB}
	if OPTIONS.has(key) and not OPTIONS[key].has(value):
		return {RESULT_OK: false}
	if RANGES.has(key):
		value = clampf(float(value), RANGES[key][0], RANGES[key][1])
	if fallback is int:
		value = int(value)
	return {RESULT_OK: true, RESULT_VALUE: _normalize_content(key, value)}


static func _compatible_type(value: Variant, fallback: Variant) -> bool:
	if fallback is int or fallback is float:
		return (value is int or value is float) and is_finite(float(value))
	return typeof(value) == typeof(fallback)


static func _normalize_content(key: String, value: Variant) -> Variant:
	if key == "quick_prompts":
		return normalize_quick_prompts(value)
	if key == "local_chat_title":
		var title: String = value.strip_edges().left(MAX_CHAT_TITLE_CHARS)
		return DEFAULT_CHAT_TITLE if title.is_empty() else title
	return _copy(value)


static func normalize_quick_prompts(items: Array) -> Array[String]:
	var prompts: Array[String] = []
	for item: Variant in items:
		if not item is String:
			continue
		var text: String = item.strip_edges().left(MAX_QUICK_PROMPT_CHARS)
		if not text.is_empty() and not prompts.has(text):
			prompts.append(text)
		if prompts.size() == MAX_QUICK_PROMPT_COUNT:
			break
	return prompts
