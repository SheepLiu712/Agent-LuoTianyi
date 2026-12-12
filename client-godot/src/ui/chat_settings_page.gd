extends "res://src/ui/settings_page_base.gd"
## 聊天与输入设置页：发送快捷键、粘贴图片、时间显示与滚动偏好、快捷语。

const SegmentedControl = preload("res://src/ui/segmented_control.gd")
const RadioCardGroup = preload("res://src/ui/radio_card_group.gd")
const ToggleSwitch = preload("res://src/ui/toggle_switch.gd")
const QuickPromptEditor = preload("res://src/ui/quick_prompt_editor.gd")
const PREF_KEYS: Array[String] = [
	"send_shortcut", "paste_image_action", "default_preview_image", "timestamp_format", "time_group_minutes",
	"history_new_reply_behavior", "quick_prompts", "show_quick_prompts_empty", "show_quick_prompts_composer",
]

var _send_cards: RadioCardGroup
var _paste_seg: SegmentedControl
var _preview_toggle: ToggleSwitch
var _ts_seg: SegmentedControl
var _gap_seg: SegmentedControl
var _scroll_seg: SegmentedControl
var _prompt_editor: QuickPromptEditor
var _empty_prompts_toggle: ToggleSwitch
var _composer_prompts_toggle: ToggleSwitch


func apply_theme_palette(palette: Dictionary, is_dark: bool) -> void:
	if not _has_built_ui:
		return
	var accent: Color = _get_palette_color(palette, "accent")
	var deep: Color = _get_palette_color(palette, "deep")
	var soft: Color = _get_palette_color(palette, "soft")
	super.apply_theme_palette(palette, is_dark)
	_send_cards.apply_palette(accent, deep, soft, is_dark)
	for seg: SegmentedControl in [_paste_seg, _ts_seg, _gap_seg, _scroll_seg]:
		seg.apply_palette(deep, is_dark)
	_prompt_editor.apply_palette(deep, soft, is_dark)


func get_page_section() -> String:
	return "chat"


func get_page_title() -> String:
	return "聊天与输入"


func get_preference_keys() -> Array[String]:
	return PREF_KEYS


func _build_ui() -> void:
	_send_cards = %SendMethodRadioCards
	_send_cards.set_options(_send_shortcut_options())
	_send_cards.option_selected.connect(func(id: String) -> void: _set_draft("send_shortcut", id))
	_paste_seg = %PasteImageSegmented
	_paste_seg.set_items(_make_options("paste_image_action", {"stage": "放入待发送栏", "send": "直接发送"}))
	_paste_seg.segment_selected.connect(func(id: Variant) -> void: _set_draft("paste_image_action", id))
	_preview_toggle = %PreviewImageToggle
	_preview_toggle.toggled.connect(func(is_on: bool) -> void: _set_draft("default_preview_image", is_on))
	_ts_seg = %TimestampSegmented
	_ts_seg.set_items(_make_options(
		"timestamp_format",
		{ClientPreferences.TIMESTAMP_ABSOLUTE: "09:41", ClientPreferences.TIMESTAMP_RELATIVE: "刚刚 / 5 分钟前"}
	))
	_ts_seg.segment_selected.connect(func(id: Variant) -> void: _set_draft("timestamp_format", id))
	_gap_seg = %TimeGroupSegmented
	_gap_seg.set_items(_make_options("time_group_minutes", {}, " 分钟"))
	_gap_seg.segment_selected.connect(func(id: Variant) -> void: _set_draft("time_group_minutes", int(id)))
	_scroll_seg = %HistoryReplySegmented
	_scroll_seg.set_items(_make_options(
		"history_new_reply_behavior",
		{ClientPreferences.HISTORY_NEW_REPLY_PROMPT: "提示「回到最新」", ClientPreferences.HISTORY_NEW_REPLY_SCROLL: "自动滚到底部"}
	))
	_scroll_seg.segment_selected.connect(func(id: Variant) -> void: _set_draft("history_new_reply_behavior", id))
	_prompt_editor = %QuickPromptsEditor
	_prompt_editor.prompts_changed.connect(_on_prompts_changed)
	_empty_prompts_toggle = %QuickPromptsEmptyToggle
	_empty_prompts_toggle.toggled.connect(func(is_on: bool) -> void: _set_draft("show_quick_prompts_empty", is_on))
	_composer_prompts_toggle = %QuickPromptsComposerToggle
	_composer_prompts_toggle.toggled.connect(func(is_on: bool) -> void: _set_draft("show_quick_prompts_composer", is_on))


func _sync_controls() -> void:
	_send_cards.set_selected_id(str(_get_draft_value("send_shortcut")))
	_paste_seg.set_selected_id(str(_get_draft_value("paste_image_action")))
	_preview_toggle.set_pressed_no_signal(bool(_get_draft_value("default_preview_image")))
	_ts_seg.set_selected_id(str(_get_draft_value("timestamp_format")))
	_gap_seg.set_selected_id(int(_get_draft_value("time_group_minutes")))
	_scroll_seg.set_selected_id(str(_get_draft_value("history_new_reply_behavior")))
	var prompts: Variant = _get_draft_value("quick_prompts")
	if not prompts is Array:
		prompts = []
	_prompt_editor.set_prompts(ClientPreferences.normalize_quick_prompts(prompts))
	_empty_prompts_toggle.set_pressed_no_signal(bool(_get_draft_value("show_quick_prompts_empty")))
	_composer_prompts_toggle.set_pressed_no_signal(bool(_get_draft_value("show_quick_prompts_composer")))


func _send_shortcut_options() -> Array[Dictionary]:
	var labels := {"enter": "Enter 发送", "ctrl_enter": "Ctrl+Enter 发送"}
	var hints := {"enter": "Shift+Enter 换行", "ctrl_enter": "Enter 换行"}
	var options: Array[Dictionary] = []
	for id: Variant in ClientPreferences.OPTIONS.get("send_shortcut", []):
		options.append({"id": id, "title": labels.get(id, str(id)), "subtitle": hints.get(id, "")})
	return options


func _on_prompts_changed(prompts: Array[String]) -> void:
	var normalized := ClientPreferences.normalize_quick_prompts(prompts)
	_prompt_editor.set_prompts(normalized)
	_set_draft("quick_prompts", normalized)
