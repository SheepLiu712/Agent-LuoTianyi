extends "res://tests/support/test_harness.gd"

const THEME_PATH: String = "res://theme/app_theme.tres"
const TYPE_BASES: Dictionary[String, String] = {
	"AccountNotice": "Label", "NavigationUnreadBadge": "PanelContainer",
	"SettingsCard": "PanelContainer", "SettingsButton": "Button",
	"SettingsLineEdit": "LineEdit", "SettingsTextEdit": "TextEdit", "LoginCheck": "CheckBox",
}


func _run_all() -> void:
	var theme: Theme = load(THEME_PATH) as Theme
	_check(theme != null, "app theme loads")
	if theme == null:
		return
	for token: String in TYPE_BASES:
		_eq(str(theme.get_type_variation_base(token)), TYPE_BASES.get(token, ""), token + " base type")
	_check(theme.has_color("font_color", "AccountNotice"), "AccountNotice font color exists")
	_eq(theme.get_font_size("font_size", "AccountNotice"), 12, "AccountNotice font size")
	_check(theme.has_stylebox("panel", "NavigationUnreadBadge"), "unread badge panel exists")
	var badge: StyleBoxFlat = theme.get_stylebox("panel", "NavigationUnreadBadge") as StyleBoxFlat
	_check(badge != null, "unread badge StyleBoxFlat resolves")
	if badge != null:
		_eq(badge.corner_radius_top_left, 9, "unread badge radius")
		_eq(badge.border_width_left, 2, "unread badge border")
	for icon: String in ["grabber", "grabber_disabled", "grabber_highlight"]:
		_check_icon(theme, "HSlider", icon)
	for icon: String in ["checked", "checked_disabled", "unchecked", "unchecked_disabled"]:
		_check_icon(theme, "LoginCheck", icon)
	_check_external_resources()


func _check_icon(theme: Theme, type_name: String, icon: String) -> void:
	_check(theme.has_icon(icon, type_name), "%s/%s icon exists" % [type_name, icon])
	var texture: Texture2D = theme.get_icon(icon, type_name)
	_check(texture != null, "%s/%s texture resolves" % [type_name, icon])
	if texture != null:
		_check(texture.get_width() > 0 and texture.get_height() > 0, "nonempty icon " + icon)


func _check_external_resources() -> void:
	var path_pattern: RegEx = RegEx.new()
	_eq(path_pattern.compile('path="([^"]+)"'), OK, "external resource path expression")
	var count: int = 0
	for line: String in _read_text(THEME_PATH).split("\n"):
		if not line.begins_with("[ext_resource "):
			continue
		var found: RegExMatch = path_pattern.search(line)
		_check(found != null, "external resource has a path: " + line)
		if found == null:
			continue
		var path: String = found.get_string(1)
		_check(FileAccess.file_exists(path), "theme resource file exists: " + path)
		_check(ResourceLoader.exists(path), "theme resource loader resolves: " + path)
		_check(load(path) != null, "theme external resource loads: " + path)
		count += 1
	_check(count >= 5, "all five theme texture references inspected")
