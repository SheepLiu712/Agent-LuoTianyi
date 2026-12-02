extends VBoxContainer
## 聊天与输入设置页：发送快捷键、粘贴图片、时间显示与滚动偏好、快捷语。

signal dirty_changed

const Builder = preload("res://src/ui/setting_row_builder.gd")
const SegmentedControl = preload("res://src/ui/segmented_control.gd")
const RadioCardGroup = preload("res://src/ui/radio_card_group.gd")
const ToggleSwitch = preload("res://src/ui/toggle_switch.gd")
const QuickPromptEditor = preload("res://src/ui/quick_prompt_editor.gd")
const UiMotion = preload("res://src/ui/ui_motion.gd")

const KEYS := [
	"send_shortcut", "paste_image_action", "default_preview_image",
	"timestamp_format", "time_group_minutes", "history_new_reply_behavior",
	"quick_prompts", "show_quick_prompts_empty", "show_quick_prompts_composer",
]

var _prefs: RefCounted
var _ui_style: RefCounted
var _draft := {}
var _send_cards: RadioCardGroup
var _paste_seg: SegmentedControl
var _preview_toggle: ToggleSwitch
var _ts_seg: SegmentedControl
var _gap_seg: SegmentedControl
var _scroll_seg: SegmentedControl
var _prompt_editor: QuickPromptEditor
var _empty_prompts_toggle: ToggleSwitch
var _composer_prompts_toggle: ToggleSwitch


func _ready() -> void:
	size_flags_horizontal = Control.SIZE_EXPAND_FILL
	add_theme_constant_override("separation", 12)
	_build_ui()
	UiMotion.bind_interactive_cursors(self)
	if _prefs != null:
		refresh_from_preferences()


func setup(preferences: RefCounted) -> void:
	_prefs = preferences
	if is_node_ready() and _prefs != null:
		refresh_from_preferences()


func set_ui_style(style: RefCounted) -> void:
	_ui_style = style
	if is_node_ready() and _ui_style != null and _ui_style.has_method("accent_palette"):
		apply_theme_palette(_ui_style.accent_palette(), _ui_style.is_dark())


func _build_ui() -> void:
	add_child(Builder.make_header("聊天与输入", "本机", "local", "输入习惯、时间显示和快捷语。"))
	_build_input_card()
	_build_time_card()
	_build_prompts_card()


func _build_input_card() -> void:
	var card := Builder.make_card("输入")
	add_child(card.card)
	_send_cards = RadioCardGroup.new()
	_send_cards.set_options([
		{"id": "enter", "title": "Enter 发送", "subtitle": "Shift+Enter 换行"},
		{"id": "ctrl_enter", "title": "Ctrl+Enter 发送", "subtitle": "Enter 换行"},
	])
	_send_cards.selected.connect(func(id): _set_draft("send_shortcut", id))
	Builder.add_row(card.body, "发送方式", "长文本建议用 Ctrl+Enter，可以避免误发送", [_send_cards])
	_paste_seg = SegmentedControl.new()
	_paste_seg.set_items([{"id": "stage", "label": "放入待发送栏"}, {"id": "send", "label": "直接发送"}])
	_paste_seg.selected.connect(func(id): _set_draft("paste_image_action", id))
	Builder.add_row(card.body, "粘贴图片时", "", [_paste_seg])
	_preview_toggle = ToggleSwitch.new()
	_preview_toggle.toggled.connect(func(on): _set_draft("default_preview_image", on))
	Builder.add_row(card.body, "发送前先大图预览", "和「粘贴图片时」配合使用", [_preview_toggle])


func _build_time_card() -> void:
	var card := Builder.make_card("时间与滚动")
	add_child(card.card)
	_ts_seg = SegmentedControl.new()
	_ts_seg.set_items([{"id": "absolute", "label": "09:41"}, {"id": "relative", "label": "刚刚 / 5 分钟前"}])
	_ts_seg.selected.connect(func(id): _set_draft("timestamp_format", id))
	Builder.add_row(card.body, "时间戳格式", "", [_ts_seg])
	_gap_seg = SegmentedControl.new()
	_gap_seg.set_items([{"id": 3, "label": "3 分钟"}, {"id": 5, "label": "5 分钟"}, {"id": 10, "label": "10 分钟"}])
	_gap_seg.selected.connect(func(id): _set_draft("time_group_minutes", int(id)))
	Builder.add_row(card.body, "时间分组间隔", "两条消息相隔超过这个时间就显示时间条", [_gap_seg])
	_scroll_seg = SegmentedControl.new()
	_scroll_seg.set_items([{"id": "prompt", "label": "提示「回到最新」"}, {"id": "scroll", "label": "自动滚到底部"}])
	_scroll_seg.selected.connect(func(id): _set_draft("history_new_reply_behavior", id))
	Builder.add_row(card.body, "看历史消息时收到新回复", "", [_scroll_seg])


func _build_prompts_card() -> void:
	var card := Builder.make_card("快捷语")
	add_child(card.card)
	_prompt_editor = QuickPromptEditor.new()
	_prompt_editor.changed.connect(func(list): _set_draft("quick_prompts", list))
	var wrap := MarginContainer.new()
	wrap.add_theme_constant_override("margin_left", 18)
	wrap.add_theme_constant_override("margin_right", 18)
	wrap.add_theme_constant_override("margin_top", 10)
	wrap.add_theme_constant_override("margin_bottom", 12)
	wrap.add_child(_prompt_editor)
	card.body.add_child(wrap)
	_empty_prompts_toggle = ToggleSwitch.new()
	_empty_prompts_toggle.toggled.connect(func(on): _set_draft("show_quick_prompts_empty", on))
	Builder.add_row(card.body, "在空白会话中显示", "作为开场提示，点击即可发送", [_empty_prompts_toggle])
	_composer_prompts_toggle = ToggleSwitch.new()
	_composer_prompts_toggle.toggled.connect(func(on): _set_draft("show_quick_prompts_composer", on))
	Builder.add_row(card.body, "在输入框旁显示", "在输入框工具行中显示快捷语按钮", [_composer_prompts_toggle])


func refresh_from_preferences() -> void:
	if _prefs == null:
		return
	_draft.clear()
	for key in KEYS:
		var val: Variant = _prefs.get_value(key)
		_draft[key] = val.duplicate() if val is Array else val
	_sync_controls()


func _sync_controls() -> void:
	_send_cards.set_selected_id(str(_draft.get("send_shortcut", "enter")))
	_paste_seg.set_selected_id(str(_draft.get("paste_image_action", "stage")))
	_preview_toggle.set_pressed_no_signal(bool(_draft.get("default_preview_image", true)))
	_ts_seg.set_selected_id(str(_draft.get("timestamp_format", "absolute")))
	_gap_seg.set_selected_id(int(_draft.get("time_group_minutes", 5)))
	_scroll_seg.set_selected_id(str(_draft.get("history_new_reply_behavior", "prompt")))
	_prompt_editor.set_prompts(_draft.get("quick_prompts", []))
	_empty_prompts_toggle.set_pressed_no_signal(bool(_draft.get("show_quick_prompts_empty", true)))
	_composer_prompts_toggle.set_pressed_no_signal(bool(_draft.get("show_quick_prompts_composer", false)))


func _set_draft(key: String, value: Variant) -> void:
	_draft[key] = value.duplicate() if value is Array else value
	dirty_changed.emit()


func is_dirty() -> bool:
	if _prefs == null or _draft.is_empty():
		return false
	for key in KEYS:
		if _draft.get(key) != _prefs.get_value(key):
			return true
	return false


func discard_changes() -> void:
	refresh_from_preferences()
	dirty_changed.emit()


func save_changes() -> Dictionary:
	if _prefs == null or not is_dirty():
		return {"ok": true, "results": []}
	var err: Error = _prefs.save_values(_draft)
	if err == OK:
		dirty_changed.emit()
	var res := {"section": "chat", "id": "聊天与输入", "ok": err == OK, "code": "OK" if err == OK else "LOCAL_SAVE_FAILED"}
	if err != OK:
		res["message"] = "聊天与输入设置保存失败，请重试。"
	return {"ok": err == OK, "results": [res]}


func apply_theme_palette(palette: Dictionary, dark: bool) -> void:
	var accent: Color = palette.get("accent", Color("66ccff"))
	var deep: Color = palette.get("deep", Color("1278ad"))
	var soft: Color = palette.get("soft", Color("e6f6ff"))
	Builder.apply_dark_surfaces(self, dark)
	_send_cards.apply_palette(accent, deep, soft, dark)
	for seg in [_paste_seg, _ts_seg, _gap_seg, _scroll_seg]:
		seg.apply_palette(deep, dark)
	_prompt_editor.apply_palette(deep, soft, dark)
