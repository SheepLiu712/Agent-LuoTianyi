extends Control
## 模型配置页：维护用途草稿、校验与本地保存，并确认明文保存和连接测试。

signal dirty_changed
signal plaintext_confirmation_answered(is_allowed: bool)

const ModelSettingsController = preload("res://src/session/model_settings_controller.gd")
const ModelExecutor = preload("res://src/session/model_executor.gd")
const ModelConfigStore = preload("res://src/storage/model_config_store.gd")
const ModelPurposeCard = preload("res://src/ui/model_purpose_card.gd")
const DecisionDialog = preload("res://src/ui/decision_dialog.gd")
const UiStyleController = preload("res://src/application/ui_style_controller.gd")
const ErrorDialog = preload("res://src/ui/error_dialog.gd")
const StatusBanner = preload("res://src/ui/status_banner.gd")
const CARD_SCENE = preload("res://scenes/ui/settings/model_purpose_card.tscn")
const SECTION_ID := "models"
const JSON_INDENT := "  "
const CODE_BUSY := "BUSY"

var _settings: ModelSettingsController
var _executor: ModelExecutor
var _ui_style: UiStyleController
var _types: Array[Dictionary] = []
var _drafts: Dictionary[String, Dictionary] = {}
var _cards: Dictionary[String, ModelPurposeCard] = {}
var _is_testing := false
var _is_saving := false
var _is_waiting_for_plaintext := false
var _generation := 0
var _pending_commits: Dictionary[String, bool] = {}
var _last_error_code := ""
var _status_kind := StatusBanner.StatusKind.MUTED
var _test_snapshot: Dictionary = {}
var _test_type := ""

@onready var _status: Label = %Status
@onready var _plain: DecisionDialog = %PlainDialog
@onready var _test_dialog: DecisionDialog = %TestDialog
@onready var _cards_container: VBoxContainer = %Cards
@onready var _refresh_types: Button = %RefreshTypes


func _ready() -> void:
	_plain.confirmed.connect(_on_plain_dialog_confirmed)
	_plain.canceled.connect(_on_plain_dialog_canceled)
	_test_dialog.confirmed.connect(_on_test_dialog_confirmed_async)
	_test_dialog.canceled.connect(_on_test_dialog_canceled)
	_refresh_types.pressed.connect(_on_refresh_types_pressed_async)
	_bind_settings()
	_on_settings_changed(_settings.get_state() if _settings != null else {})


func _exit_tree() -> void:
	_cancel_pending_operations()
	_disconnect_settings()
	_disconnect_ui_style()


func setup(settings: ModelSettingsController, executor: ModelExecutor = null) -> void:
	if settings == _settings and executor == _executor:
		return
	_cancel_pending_operations()
	_disconnect_settings()
	_settings = settings
	_executor = executor
	_last_error_code = ""
	if is_node_ready():
		_plain.hide()
		_test_dialog.hide()
		_clear_cards()
		_bind_settings()
		_on_settings_changed(_settings.get_state() if _settings != null else {})


func set_ui_style(ui_style: UiStyleController) -> void:
	_disconnect_ui_style()
	_ui_style = ui_style
	if _ui_style != null:
		_ui_style.style_changed.connect(_on_style_changed)
	if is_node_ready():
		_on_style_changed()


func is_dirty() -> bool:
	if _settings == null:
		return false
	for id: String in _drafts:
		if _drafts[id] != _as_draft(_settings.get_config(id)):
			return true
	return false


func discard_changes() -> void:
	if _settings == null or _is_saving or _is_testing:
		return
	for id: String in _drafts:
		_drafts[id] = _as_draft(_settings.get_config(id))
		var card := _cards.get(id) as ModelPurposeCard
		if is_instance_valid(card):
			card.set_draft(_drafts[id])
			card.show_error("")
	_set_editable()
	dirty_changed.emit()


func is_data_settled() -> bool:
	if _settings == null:
		return true
	var phase := int(_settings.get_state().get("phase", ModelSettingsController.Phase.IDLE))
	if phase in [ModelSettingsController.Phase.IDLE, ModelSettingsController.Phase.LOADING]:
		return false
	return phase != ModelSettingsController.Phase.READY or _cards.size() == _types.size()


func validate_changes() -> Dictionary:
	var failures: Array[Dictionary] = []
	var configs: Dictionary[String, Dictionary] = {}
	if _settings == null:
		return {"ok": true, "results": failures, "configs": configs}
	for id: String in _drafts:
		if _drafts[id] == _as_draft(_settings.get_config(id)):
			continue
		var config: Dictionary = _drafts[id].duplicate(true)
		var parser := JSON.new()
		var parsed: Variant = parser.data if parser.parse(str(config.get("params_text", ""))) == OK else null
		var result := {"ok": false, "code": ModelExecutor.CODE_INVALID_JSON}
		if parsed is Dictionary:
			config["params"] = parsed
			config.erase("params_text")
			result = _settings.validate(id, config)
		if bool(result.get("ok", false)):
			configs[id] = config
		else:
			var code := str(result.get("code", ModelSettingsController.CODE_INVALID_CONFIG))
			failures.append(_result_item(id, false, code))
			_locate_error(id, code)
	return {"ok": failures.is_empty(), "results": failures, "configs": configs}


func _validate_card(id: String) -> Dictionary:
	var failures: Array[Dictionary] = []
	var configs: Dictionary[String, Dictionary] = {}
	if _settings == null or not _drafts.has(id):
		return {"ok": true, "results": failures, "configs": configs}
	if _drafts[id] == _as_draft(_settings.get_config(id)):
		return {"ok": true, "results": failures, "configs": configs}
	var config: Dictionary = _drafts[id].duplicate(true)
	var parser := JSON.new()
	var parsed: Variant = parser.data if parser.parse(str(config.get("params_text", ""))) == OK else null
	var result := {"ok": false, "code": ModelExecutor.CODE_INVALID_JSON}
	if parsed is Dictionary:
		config["params"] = parsed
		config.erase("params_text")
		result = _settings.validate(id, config)
	if bool(result.get("ok", false)):
		configs[id] = config
	else:
		var code := str(result.get("code", ModelSettingsController.CODE_INVALID_CONFIG))
		failures.append(_result_item(id, false, code))
		_locate_error(id, code)
	return {"ok": failures.is_empty(), "results": failures, "configs": configs}


func save_changes_async(validation: Dictionary = {}) -> Dictionary:
	if _is_saving or _is_testing:
		return {"ok": false, "results": [_result_item("", false, CODE_BUSY)]}
	var checked := validation if validation.has("configs") else validate_changes()
	if not bool(checked.get("ok", false)):
		return {"ok": false, "results": checked.get("results", [])}
	var configs: Dictionary = checked.get("configs", {})
	if configs.is_empty():
		return {"ok": true, "results": []}
	if _settings == null or not is_inside_tree():
		return _cancelled_result()
	var generation := _generation
	var settings := _settings
	_is_saving = true
	_set_editable()
	var results: Array[Dictionary] = []
	var have_all_succeeded := true
	for id: String in configs:
		var config: Dictionary = configs[id].duplicate(true)
		var result := settings.save(id, config)
		if result.get("code") == ModelConfigStore.CODE_PLAINTEXT_CONFIRMATION_REQUIRED:
			_is_waiting_for_plaintext = true
			_plain.popup_centered()
			_plain.get_cancel_button().grab_focus()
			var is_allowed: bool = await plaintext_confirmation_answered
			if not _is_current(generation, settings):
				return _cancelled_result()
			_is_waiting_for_plaintext = false
			if is_allowed:
				result = settings.save(id, config, true)
		var is_ok := bool(result.get("ok", false))
		if is_ok:
			_drafts[id] = _as_draft(config)
			var card := _cards.get(id) as ModelPurposeCard
			if is_instance_valid(card):
				card.set_draft(_drafts[id])
				card.show_error("")
		else:
			have_all_succeeded = false
			_locate_error(id, str(result.get("code", ModelSettingsController.CODE_INVALID_CONFIG)))
		results.append(_result_item(id, is_ok, str(result.get("code", ""))))
	_is_saving = false
	_set_editable()
	dirty_changed.emit()
	return {"ok": have_all_succeeded, "results": results}


func flush_pending_changes_async() -> bool:
	var guard := 0
	while _is_saving and guard < 600:
		await get_tree().process_frame
		guard += 1
	if _settings == null or not is_dirty():
		return true
	var result := await save_changes_async()
	return bool(result.get("ok", false))


func _bind_settings() -> void:
	if _settings != null and not _settings.changed.is_connected(_on_settings_changed):
		_settings.changed.connect(_on_settings_changed)


func _disconnect_settings() -> void:
	if is_instance_valid(_settings) and _settings.changed.is_connected(_on_settings_changed):
		_settings.changed.disconnect(_on_settings_changed)


func _disconnect_ui_style() -> void:
	if _ui_style != null and _ui_style.style_changed.is_connected(_on_style_changed):
		_ui_style.style_changed.disconnect(_on_style_changed)


func _cancel_pending_operations() -> void:
	_generation += 1
	_is_testing = false
	_is_saving = false
	_test_snapshot.clear()
	_test_type = ""
	if _is_waiting_for_plaintext:
		_is_waiting_for_plaintext = false
		plaintext_confirmation_answered.emit(false)


func _is_current(generation: int, settings: ModelSettingsController) -> bool:
	return (
		is_inside_tree()
		and not is_queued_for_deletion()
		and generation == _generation
		and is_instance_valid(settings)
		and settings == _settings
	)


func _as_draft(config: Dictionary) -> Dictionary:
	var draft := config.duplicate(true)
	draft["params_text"] = JSON.stringify(config.get("params", {}), JSON_INDENT)
	return draft


func _on_settings_changed(state: Dictionary) -> void:
	if not is_inside_tree():
		return
	var phase := int(state.get("phase", ModelSettingsController.Phase.IDLE))
	if phase in [ModelSettingsController.Phase.IDLE, ModelSettingsController.Phase.LOADING]:
		if _is_saving or _is_testing:
			_cancel_pending_operations()
			_plain.hide()
			_test_dialog.hide()
		_clear_cards()
	if _settings != null and phase == ModelSettingsController.Phase.READY:
		var types := _settings.get_types()
		if _types != types:
			_build_cards(types)
	_update_settings_notice(state)
	_set_editable()
	dirty_changed.emit()


func _build_cards(types: Array[Dictionary]) -> void:
	_clear_cards()
	_types = types
	for purpose: Dictionary in _types:
		var id := str(purpose.get("id", ""))
		_drafts[id] = _as_draft(_settings.get_config(id))
		var card := CARD_SCENE.instantiate() as ModelPurposeCard
		card.setup(purpose, _drafts[id], _types, _executor != null)
		card.edited.connect(_on_card_edited.bind(card))
		card.commit_requested.connect(_on_card_commit_requested.bind(card))
		card.copy_requested.connect(_on_card_copy_requested.bind(card))
		card.test_requested.connect(_on_card_test_requested.bind(card))
		card.apply_theme(_ui_style != null and _ui_style.is_dark())
		_cards_container.add_child(card)
		_cards[id] = card


func _clear_cards() -> void:
	for card: ModelPurposeCard in _cards.values():
		if is_instance_valid(card):
			_cards_container.remove_child(card)
			card.queue_free()
	_cards.clear()
	_types.clear()
	_drafts.clear()
	_pending_commits.clear()


func _update_settings_notice(state: Dictionary) -> void:
	if _is_saving or _is_testing:
		return
	var phase := int(state.get("phase", ModelSettingsController.Phase.IDLE))
	var code := str(state.get("code", ""))
	_set_status("正在获取模型用途…" if phase == ModelSettingsController.Phase.LOADING else "", StatusBanner.StatusKind.INFO)
	if phase in [ModelSettingsController.Phase.IDLE, ModelSettingsController.Phase.LOADING]:
		return
	if code not in [ModelSettingsController.CODE_OK, ""]:
		if code != _last_error_code:
			_last_error_code = code
			ErrorDialog.present(self, "部分配置未能恢复，可刷新重试。")
	else:
		_last_error_code = ""


func _set_status(text: String, kind: String) -> void:
	_status.text = text
	_status.visible = not text.is_empty()
	_status_kind = kind
	_on_style_changed()


func _on_style_changed() -> void:
	StatusBanner.apply_surface_status(null, _status, _status_kind, _ui_style)
	var is_dark := _ui_style != null and _ui_style.is_dark()
	for card: ModelPurposeCard in _cards.values():
		card.apply_theme(is_dark)


func _set_editable() -> void:
	var phase := (
		int(_settings.get_state().get("phase", ModelSettingsController.Phase.IDLE))
		if _settings != null
		else ModelSettingsController.Phase.IDLE
	)
	var is_ready := phase == ModelSettingsController.Phase.READY and not _is_testing and not _is_saving
	for card: ModelPurposeCard in _cards.values():
		card.set_editable(is_ready)
	_refresh_types.disabled = (
		_settings == null or phase == ModelSettingsController.Phase.LOADING or _is_testing or _is_saving or is_dirty()
	)


func _on_refresh_types_pressed_async() -> void:
	if _settings == null or is_dirty() or _is_testing or _is_saving:
		return
	var settings := _settings
	var generation := _generation
	_clear_cards()
	dirty_changed.emit()
	await settings.reload_async()
	if not _is_current(generation, settings):
		return
	_set_editable()


func _locate_error(id: String, code: String) -> void:
	var card := _cards.get(id) as ModelPurposeCard
	if not is_instance_valid(card):
		return
	var text := "参数不是有效的 JSON，请检查后重试。" if code == ModelExecutor.CODE_INVALID_JSON else "未保存，请检查配置后重试。"
	card.show_error(text)
	ErrorDialog.present(self, text)
	_reveal_error_card.call_deferred(card)


func _reveal_error_card(card: ModelPurposeCard) -> void:
	if not is_inside_tree() or not is_instance_valid(card) or not card.is_inside_tree():
		return
	var scroll := _scroll_ancestor(card)
	if scroll != null:
		scroll.ensure_control_visible(card)


func _scroll_ancestor(node: Node) -> ScrollContainer:
	var current := node.get_parent()
	while current != null:
		if current is ScrollContainer:
			return current
		current = current.get_parent()
	return null


func _on_card_edited(id: String, draft: Dictionary, card: ModelPurposeCard) -> void:
	if _cards.get(id) != card or _is_saving or _is_testing:
		return
	_drafts[id] = draft.duplicate(true)
	_set_editable()
	dirty_changed.emit()


func _on_card_commit_requested(id: String, card: ModelPurposeCard) -> void:
	if _cards.get(id) != card:
		return
	_save_card_async(id)


func _save_card_async(id: String) -> void:
	if _settings == null or not is_inside_tree():
		return
	if _is_saving or _is_testing:
		_pending_commits[id] = true
		return
	var validation := _validate_card(id)
	if not bool(validation.get("ok", false)):
		return
	var configs: Dictionary = validation.get("configs", {})
	if configs.is_empty():
		return
	await save_changes_async(validation)
	if not is_inside_tree():
		return
	if _pending_commits.is_empty():
		return
	var pending_ids: Array = _pending_commits.keys()
	_pending_commits.clear()
	for pending_id: Variant in pending_ids:
		await _save_card_async(str(pending_id))


func _on_card_copy_requested(id: String, source_id: String, card: ModelPurposeCard) -> void:
	if _cards.get(id) != card or not _drafts.has(source_id) or _is_saving or _is_testing:
		return
	_drafts[id] = _settings.copy_config(_drafts[source_id], id)
	card.set_draft(_drafts[id])
	_set_status("已复制为草稿；保存时按目标用途重新校验。", StatusBanner.StatusKind.INFO)
	_set_editable()
	dirty_changed.emit()


func _on_card_test_requested(id: String, draft: Dictionary, card: ModelPurposeCard) -> void:
	if _cards.get(id) != card or _is_testing or _is_saving or _executor == null:
		return
	var parser := JSON.new()
	if parser.parse(str(draft.get("params_text", ""))) != OK or not parser.data is Dictionary:
		_locate_error(id, ModelExecutor.CODE_INVALID_JSON)
		return
	_test_snapshot = draft.duplicate(true)
	_test_snapshot["params"] = parser.data
	_test_snapshot.erase("params_text")
	_test_type = id
	_test_dialog.popup_centered()


func _on_test_dialog_confirmed_async() -> void:
	if _is_testing or _is_saving or _executor == null or _test_type.is_empty():
		return
	var executor := _executor
	var settings := _settings
	var generation := _generation
	var snapshot := _test_snapshot.duplicate(true)
	var type_id := _test_type
	_is_testing = true
	_set_editable()
	_set_status("正在测试…", StatusBanner.StatusKind.PROGRESS)
	var result := await executor.test_config_async(type_id, snapshot)
	if not _is_current(generation, settings) or not is_instance_valid(executor) or executor != _executor:
		return
	_on_test_dialog_canceled()
	_is_testing = false
	_set_editable()
	if bool(result.get("ok", false)):
		_set_status("连接测试成功。", StatusBanner.StatusKind.SUCCESS)
	else:
		_set_status("", StatusBanner.StatusKind.MUTED)
		var needs_fields: bool = (
			result.get("code")
			in [
				ModelSettingsController.CODE_MODEL_FIELDS_REQUIRED,
				ModelSettingsController.CODE_INVALID_CONFIG,
			]
		)
		ErrorDialog.present(self, "请先填写模型地址和密钥。" if needs_fields else "测试未通过，请检查服务地址和密钥后重试。")


func _on_test_dialog_canceled() -> void:
	_test_snapshot.clear()
	_test_type = ""


func _on_plain_dialog_confirmed() -> void:
	plaintext_confirmation_answered.emit(true)


func _on_plain_dialog_canceled() -> void:
	plaintext_confirmation_answered.emit(false)


func _result_item(id: String, is_ok: bool, code: String) -> Dictionary:
	return {"section": SECTION_ID, "id": id, "ok": is_ok, "code": code}


func _cancelled_result() -> Dictionary:
	return {"ok": false, "results": [_result_item("", false, ModelExecutor.CODE_CANCELLED)]}
