extends VBoxContainer
## 语音播放设置页：自动播报、音量与试听、输出设备、播报倍速、自动暂停。

signal dirty_changed

const Builder = preload("res://src/ui/setting_row_builder.gd")
const SegmentedControl = preload("res://src/ui/segmented_control.gd")
const ToggleSwitch = preload("res://src/ui/toggle_switch.gd")
const DropdownScene = preload("res://scenes/ui/components/unified_dropdown.tscn")
const PLAY_ICON := preload("res://assets/ui/icons/ui_play.svg")
const UiMotion = preload("res://src/ui/ui_motion.gd")

const PREF_KEYS := [
	"voice_auto_play", "audio_output_device", "voice_speed",
	"voice_pause_on_typing", "voice_pause_on_blur",
]

var _prefs: RefCounted
var _chat: Node
var _audio_devices: Resource
var _ui_style: RefCounted
var _draft := {}
var _saved_volume := 1.0
var _draft_volume := 1.0
var _auto_play_toggle: ToggleSwitch
var _volume_slider: HSlider
var _volume_label: Label
var _test_button: Button
var _device_dropdown: Button
var _speed_seg: SegmentedControl
var _pause_typing_toggle: ToggleSwitch
var _pause_blur_toggle: ToggleSwitch


func _ready() -> void:
	size_flags_horizontal = Control.SIZE_EXPAND_FILL
	add_theme_constant_override("separation", 12)
	_build_ui()
	UiMotion.bind_interactive_cursors(self)
	if _prefs != null:
		refresh_from_preferences()


func setup(preferences: RefCounted, chat_session: Node = null, audio_devices: Resource = null) -> void:
	_prefs = preferences
	_chat = chat_session
	_audio_devices = audio_devices
	if is_node_ready():
		_populate_devices()
		refresh_from_preferences()


func set_ui_style(style: RefCounted) -> void:
	_ui_style = style
	if is_node_ready() and _ui_style != null and _ui_style.has_method("accent_palette"):
		apply_theme_palette(_ui_style.accent_palette(), _ui_style.is_dark())


func _build_ui() -> void:
	add_child(Builder.make_header("语音播放", "本机", "local", "在办公室或公共场合，可以一键关闭自动播报。"))
	_build_playback_card()
	_build_pause_card()


func _build_playback_card() -> void:
	var card := Builder.make_card("播放")
	add_child(card.card)
	_auto_play_toggle = ToggleSwitch.new()
	_auto_play_toggle.toggled.connect(func(on): _set_draft("voice_auto_play", on))
	Builder.add_row(card.body, "收到回复自动播报", "关闭后，可以在气泡下方点「重放」手动收听", [_auto_play_toggle])
	_volume_slider = HSlider.new()
	_volume_slider.min_value = 0.0
	_volume_slider.max_value = 100.0
	_volume_slider.step = 1.0
	_volume_slider.custom_minimum_size = Vector2(170, 24)
	_volume_slider.value_changed.connect(_on_volume_changed)
	_volume_label = Label.new()
	_volume_label.custom_minimum_size = Vector2(40, 0)
	_volume_label.add_theme_font_size_override("font_size", 12)
	_volume_label.text = "100%"
	_test_button = Button.new()
	_test_button.text = "试听"
	_test_button.icon = PLAY_ICON
	_test_button.add_theme_constant_override("icon_max_width", 13)
	_test_button.custom_minimum_size = Vector2(72, 32)
	_test_button.theme_type_variation = &"SettingsButton"
	_test_button.pressed.connect(_on_test_tone)
	Builder.add_row(card.body, "音量", "控制语音回复与重放的音量", [_volume_slider, _volume_label, _test_button])
	_device_dropdown = DropdownScene.instantiate() as Button
	_device_dropdown.custom_minimum_size = Vector2(220, 34)
	_device_dropdown.activated.connect(func(id): _on_device_selected(str(id)))
	_populate_devices()
	Builder.add_row(card.body, "输出设备", "", [_device_dropdown])
	_speed_seg = SegmentedControl.new()
	_speed_seg.set_items([
		{"id": 0.8, "label": "0.8×"},
		{"id": 1.0, "label": "1.0×"},
		{"id": 1.25, "label": "1.25×"},
		{"id": 1.5, "label": "1.5×"},
	])
	_speed_seg.selected.connect(func(val): _set_draft("voice_speed", float(val)))
	Builder.add_row(card.body, "播报倍速", "只影响本机播放", [_speed_seg])


func _build_pause_card() -> void:
	var card := Builder.make_card("自动暂停")
	add_child(card.card)
	_pause_typing_toggle = ToggleSwitch.new()
	_pause_typing_toggle.toggled.connect(func(on): _set_draft("voice_pause_on_typing", on))
	Builder.add_row(card.body, "开始输入时暂停语音", "", [_pause_typing_toggle])
	_pause_blur_toggle = ToggleSwitch.new()
	_pause_blur_toggle.toggled.connect(func(on): _set_draft("voice_pause_on_blur", on))
	Builder.add_row(card.body, "窗口失去焦点时暂停语音", "", [_pause_blur_toggle])


func _populate_devices() -> void:
	if _device_dropdown == null:
		return
	var devices: Array = _audio_devices.list_output_devices() if _audio_devices != null else ["Default"]
	var items: Array = []
	for dev in devices:
		var dev_id := str(dev)
		var label := "跟随系统默认" if dev_id == "Default" else dev_id
		items.append({"id": dev_id, "label": label})
	_device_dropdown.set_items(items)


func refresh_from_preferences() -> void:
	if _prefs != null:
		_draft.clear()
		for key in PREF_KEYS:
			_draft[key] = _prefs.get_value(key)
	_saved_volume = clampf(float(_chat.get_audio_state().get("volume", 1.0)), 0.0, 1.0) if _chat != null else 1.0
	_draft_volume = _saved_volume
	_sync_controls()


func _sync_controls() -> void:
	_auto_play_toggle.set_pressed_no_signal(bool(_draft.get("voice_auto_play", true)))
	var pct := roundi(_draft_volume * 100.0)
	_volume_slider.set_value_no_signal(float(pct))
	_volume_label.text = "%d%%" % pct
	var dev := str(_draft.get("audio_output_device", "Default"))
	_device_dropdown.set_selected_id(dev)
	_speed_seg.set_selected_id(float(_draft.get("voice_speed", 1.0)))
	_pause_typing_toggle.set_pressed_no_signal(bool(_draft.get("voice_pause_on_typing", false)))
	_pause_blur_toggle.set_pressed_no_signal(bool(_draft.get("voice_pause_on_blur", true)))


func _on_volume_changed(val: float) -> void:
	_draft_volume = clampf(val / 100.0, 0.0, 1.0)
	_volume_label.text = "%d%%" % roundi(val)
	dirty_changed.emit()


func _on_device_selected(id: String) -> void:
	_device_dropdown.set_selected_id(id)
	_set_draft("audio_output_device", id)


func _on_test_tone() -> void:
	if _audio_devices == null:
		return
	var speed := float(_draft.get("voice_speed", 1.0))
	_audio_devices.play_test_tone(self, _draft_volume, speed)


func _set_draft(key: String, value: Variant) -> void:
	_draft[key] = value
	dirty_changed.emit()


func is_dirty() -> bool:
	if absf(_draft_volume - _saved_volume) > 0.005:
		return true
	if _prefs == null or _draft.is_empty():
		return false
	for key in PREF_KEYS:
		if _draft.get(key) != _prefs.get_value(key):
			return true
	return false


func discard_changes() -> void:
	refresh_from_preferences()
	dirty_changed.emit()


func save_changes() -> Dictionary:
	if not is_dirty():
		return {"ok": true, "results": []}
	var err := OK
	if _prefs != null:
		err = _prefs.save_values(_draft)
	if err == OK and _chat != null and absf(_draft_volume - _saved_volume) > 0.005:
		_chat.set_volume(_draft_volume)
		_saved_volume = _draft_volume
	if err == OK:
		dirty_changed.emit()
	var res := {"section": "voice", "id": "语音播放", "ok": err == OK, "code": "OK" if err == OK else "LOCAL_SAVE_FAILED"}
	if err != OK:
		res["message"] = "语音播放设置保存失败，请重试。"
	return {"ok": err == OK, "results": [res]}


func apply_theme_palette(palette: Dictionary, dark: bool) -> void:
	var deep: Color = palette.get("deep", Color("1278ad"))
	Builder.apply_dark_surfaces(self, dark)
	_speed_seg.apply_palette(deep, dark)
	_volume_label.add_theme_color_override("font_color", Color("a8bcc9") if dark else Color("3f5563"))
