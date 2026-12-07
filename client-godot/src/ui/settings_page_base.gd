extends VBoxContainer
## 本机设置子页的草稿、默认值、保存结果和主题契约；具体控件与附加操作由子页实现。

signal dirty_changed
signal save_failed(message: String)

const ClientPreferences = preload("res://src/application/client_preferences.gd")
const UiStyleController = preload("res://src/application/ui_style_controller.gd")
const SettingsUiFactory = preload("res://src/ui/settings_ui_factory.gd")
const UiMotion = preload("res://src/ui/ui_motion.gd")
const DEFAULT_PALETTE: Dictionary[String, Color] = {
	"accent": Color("66ccff"), "deep": Color("1278ad"), "soft": Color("e6f6ff"),
}

class SettingsSaveCode:
	const OK := "OK"
	const LOCAL_SAVE_FAILED := "LOCAL_SAVE_FAILED"

var _prefs: ClientPreferences
var _ui_style: UiStyleController
var _draft: Dictionary = {}
var _has_built_ui := false
var _is_syncing_controls := false
var _is_committing := false


func _ready() -> void:
	size_flags_horizontal = Control.SIZE_EXPAND_FILL
	add_theme_constant_override("separation", 12)
	_build_ui()
	_has_built_ui = true
	_after_build_ui()
	UiMotion.bind_interactive_cursors(self)
	refresh_from_preferences()
	if _ui_style != null:
		apply_theme_palette(_ui_style.get_accent_palette(), _ui_style.is_dark())


func setup(preferences: ClientPreferences) -> void:
	configure_preferences(preferences)


func configure_preferences(preferences: ClientPreferences) -> void:
	_prefs = preferences
	refresh_from_preferences()


func set_ui_style(style: UiStyleController) -> void:
	_ui_style = style
	if _has_built_ui and _ui_style != null:
		apply_theme_palette(_ui_style.get_accent_palette(), _ui_style.is_dark())


func get_page_section() -> String:
	return ""


func get_page_title() -> String:
	return ""


func get_preference_keys() -> Array[String]:
	return []


func refresh_from_preferences() -> void:
	_draft.clear()
	for key: String in get_preference_keys():
		_draft[key] = _prefs.get_value(key) if _prefs != null else _get_default_value(key)
	if _has_built_ui:
		_refresh_extra_state()
		_is_syncing_controls = true
		_sync_controls()
		_is_syncing_controls = false


func is_dirty() -> bool:
	if _has_additional_changes():
		return true
	if _prefs == null:
		return false
	for key: String in get_preference_keys():
		var normalized := _prefs.normalize_value(key, _draft.get(key))
		if not bool(normalized.get("ok", false)) or normalized.get("value") != _prefs.get_value(key):
			return true
	return false


func discard_changes() -> void:
	refresh_from_preferences()
	dirty_changed.emit()


func save_changes() -> Dictionary:
	var result := commit_draft()
	if bool(result.get("ok", false)):
		refresh_from_preferences()
	return result


func commit_draft() -> Dictionary:
	if _is_committing or _prefs == null or not is_dirty():
		return _save_result(true, SettingsSaveCode.OK)
	var checked := _before_save_changes()
	if not bool(checked.get("ok", false)):
		_on_save_failed()
		var message := str(checked.get("message", ""))
		if message.is_empty():
			message = "%s设置保存失败，请重试。" % get_page_title()
		save_failed.emit(message)
		return _save_result(
			false,
			str(checked.get("code", SettingsSaveCode.LOCAL_SAVE_FAILED)),
			message
		)
	_is_committing = true
	var error := _prefs.save_values(_draft.duplicate(true)) if _prefs != null else OK
	if error != OK:
		_on_save_failed()
		_is_committing = false
		var message := "%s设置保存失败，请重试。" % get_page_title()
		save_failed.emit(message)
		return _save_result(false, SettingsSaveCode.LOCAL_SAVE_FAILED)
	var applied := _apply_saved_changes()
	if not bool(applied.get("ok", false)):
		_on_save_failed()
		_is_committing = false
		var message := str(applied.get("message", ""))
		if message.is_empty():
			message = "%s设置保存失败，请重试。" % get_page_title()
		save_failed.emit(message)
		return _save_result(
			false,
			str(applied.get("code", SettingsSaveCode.LOCAL_SAVE_FAILED)),
			message
		)
	_is_committing = false
	dirty_changed.emit()
	return _save_result(true, SettingsSaveCode.OK)


func flush_pending_changes() -> Dictionary:
	return commit_draft()


func apply_theme_palette(palette: Dictionary, is_dark: bool) -> void:
	SettingsUiFactory.apply_dark_surfaces(self, is_dark, palette)


func _set_draft(key: String, value: Variant, commit: bool = true) -> void:
	if _is_syncing_controls or _prefs == null:
		return
	_draft[key] = value.duplicate(true) if value is Array or value is Dictionary else value
	dirty_changed.emit()
	if commit:
		commit_draft()


func _set_drafts(values: Dictionary, commit: bool = true) -> void:
	if _is_syncing_controls or _prefs == null:
		return
	for key: String in values:
		var value: Variant = values[key]
		_draft[key] = value.duplicate(true) if value is Array or value is Dictionary else value
	dirty_changed.emit()
	if commit:
		commit_draft()


func _get_default_value(key: String) -> Variant:
	if _prefs != null:
		return _prefs.get_default(key)
	var section: Dictionary = ClientPreferences.SECTIONS.get(ClientPreferences.find_section(key), {})
	var value: Variant = section.get(key)
	return value.duplicate(true) if value is Array or value is Dictionary else value


func _get_draft_value(key: String) -> Variant:
	return _draft.get(key, _get_default_value(key))


func _make_options(key: String, labels: Dictionary = {}, suffix: String = "") -> Array[Dictionary]:
	var items: Array[Dictionary] = []
	for id: Variant in ClientPreferences.OPTIONS.get(key, []):
		items.append({"id": id, "label": str(labels.get(str(id), str(id) + suffix))})
	return items


func _get_palette_color(palette: Dictionary, key: String) -> Color:
	return palette.get(key, DEFAULT_PALETTE.get(key, Color.TRANSPARENT))


func _save_result(is_ok: bool, code: String, message: String = "") -> Dictionary:
	var result := {"section": get_page_section(), "id": get_page_title(), "ok": is_ok, "code": code}
	if not is_ok:
		result["message"] = message if not message.is_empty() else "%s设置保存失败，请重试。" % get_page_title()
	return {"ok": is_ok, "results": [result]}


func _before_save_changes() -> Dictionary:
	return {"ok": true}


func _apply_saved_changes() -> Dictionary:
	return {"ok": true}


func _on_save_failed() -> void:
	if _ui_style != null:
		_ui_style.clear_transition_origin()


func _has_additional_changes() -> bool:
	return false


func _refresh_extra_state() -> void:
	pass


## 在运行期完成固定节点绑定后执行，供需要树内状态或控制器的子页接线。
func _after_build_ui() -> void:
	pass


## 绑定场景中的固定 `%` 节点、注入动态选项并连接信号；固定布局结构必须写在 `.tscn` 中，不得在此创建固定节点。
func _build_ui() -> void:
	pass


## 将当前草稿与附加状态同步到已绑定的场景控件，不创建固定布局结构。
func _sync_controls() -> void:
	pass
