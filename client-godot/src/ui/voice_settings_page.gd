extends "res://src/ui/settings_page_base.gd"
## 语音播放设置页：自动播报、音量与试听、输出设备、播报倍速、自动暂停。

const UnifiedDropdown = preload("res://src/ui/unified_dropdown.gd")
const AudioDeviceService = preload("res://src/platform/audio_device_service.gd")
const ChatSession = preload("res://src/session/chat_session.gd")
const ErrorDialog = preload("res://src/ui/error_dialog.gd")
const SegmentedControl = preload("res://src/ui/segmented_control.gd")
const ToggleSwitch = preload("res://src/ui/toggle_switch.gd")
const PREF_KEYS: Array[String] = [
	"voice_auto_play", "audio_output_device", "voice_speed", "voice_pause_on_typing", "voice_pause_on_blur",
]
const VOLUME_EPSILON := 0.005
const VOLUME_PERCENT := 100.0
const DEFAULT_VOLUME := 1.0
const CODE_DEVICE_UNAVAILABLE := "AUDIO_DEVICE_UNAVAILABLE"
const CODE_DEVICE_SWITCH_FAILED := "AUDIO_DEVICE_SWITCH_FAILED"

var _chat: ChatSession
var _audio_devices: AudioDeviceService
var _saved_volume := 1.0
var _draft_volume := 1.0
var _auto_play_toggle: ToggleSwitch
var _volume_slider: HSlider
var _volume_label: Label
var _test_button: Button
var _device_dropdown: UnifiedDropdown
var _speed_seg: SegmentedControl
var _pause_typing_toggle: ToggleSwitch
var _pause_blur_toggle: ToggleSwitch
var _device_items: Array[Dictionary] = []
var _device_before_save := ""
var _should_restore_device := false


func setup(
	preferences: ClientPreferences, chat_session: ChatSession = null,
	audio_devices: AudioDeviceService = null
) -> void:
	_chat = chat_session
	_audio_devices = audio_devices
	configure_preferences(preferences)


func apply_theme_palette(palette: Dictionary, is_dark: bool) -> void:
	if not _has_built_ui:
		return
	var deep := _get_palette_color(palette, "deep")
	var soft := _get_palette_color(palette, "soft")
	super.apply_theme_palette(palette, is_dark)
	_speed_seg.apply_palette(deep, is_dark)
	_volume_label.add_theme_color_override("font_color", deep.lightened(0.5) if is_dark else deep)
	for style_name: String in ["slider", "grabber_area", "grabber_area_highlight"]:
		var style := _volume_slider.get_theme_stylebox(style_name).duplicate() as StyleBoxFlat
		if style != null:
			style.bg_color = (soft.darkened(0.65) if is_dark else soft) if style_name == "slider" else deep
			_volume_slider.add_theme_stylebox_override(style_name, style)


func get_page_section() -> String:
	return "voice"


func get_page_title() -> String:
	return "语音播放"


func get_preference_keys() -> Array[String]:
	return PREF_KEYS


func _build_ui() -> void:
	_auto_play_toggle = %AutoPlayToggle
	_auto_play_toggle.toggled.connect(func(is_on: bool) -> void: _set_draft("voice_auto_play", is_on))
	_volume_slider = %VolumeSlider
	_volume_slider.value_changed.connect(_on_volume_changed)
	_volume_slider.drag_ended.connect(func(_changed: bool) -> void: commit_draft())
	_volume_label = %VolumeLabel
	_test_button = %TestToneButton
	_test_button.pressed.connect(_on_test_button_pressed)
	_device_dropdown = %OutputDeviceDropdown
	_device_dropdown.activated.connect(_on_device_selected)
	_speed_seg = %VoiceSpeedSegmented
	_speed_seg.set_items(_make_options("voice_speed", {}, "×"))
	_speed_seg.segment_selected.connect(func(val: Variant) -> void: _set_draft("voice_speed", float(val)))
	_pause_typing_toggle = %PauseOnTypingToggle
	_pause_typing_toggle.toggled.connect(func(is_on: bool) -> void: _set_draft("voice_pause_on_typing", is_on))
	_pause_blur_toggle = %PauseOnBlurToggle
	_pause_blur_toggle.toggled.connect(func(is_on: bool) -> void: _set_draft("voice_pause_on_blur", is_on))
	_populate_devices()


func _populate_devices() -> void:
	var devices: Array[String] = []
	if _audio_devices != null:
		devices = _audio_devices.list_output_devices()
	else:
		devices.append(AudioDeviceService.DEFAULT_OUTPUT_DEVICE)
	var items: Array[Dictionary] = []
	for device: String in devices:
		items.append({"id": device, "label": "跟随系统默认" if device == AudioDeviceService.DEFAULT_OUTPUT_DEVICE else device})
	var selected := str(_get_draft_value("audio_output_device"))
	if not devices.has(selected):
		items.append({"id": selected, "label": "%s（当前不可用）" % selected})
	if _device_items != items:
		_device_items = items
		_device_dropdown.set_items(items)


func _sync_controls() -> void:
	_auto_play_toggle.set_pressed_no_signal(bool(_get_draft_value("voice_auto_play")))
	var pct := roundi(_draft_volume * VOLUME_PERCENT)
	_volume_slider.set_value_no_signal(float(pct))
	_volume_label.text = "%d%%" % pct
	_populate_devices()
	var dev := str(_get_draft_value("audio_output_device"))
	_device_dropdown.set_selected_id(dev)
	_speed_seg.set_selected_id(float(_get_draft_value("voice_speed")))
	_pause_typing_toggle.set_pressed_no_signal(bool(_get_draft_value("voice_pause_on_typing")))
	_pause_blur_toggle.set_pressed_no_signal(bool(_get_draft_value("voice_pause_on_blur")))


func _on_volume_changed(val: float) -> void:
	_draft_volume = clampf(val / VOLUME_PERCENT, 0.0, 1.0)
	_volume_label.text = "%d%%" % roundi(val)
	dirty_changed.emit()


func _on_device_selected(id: String) -> void:
	_set_draft("audio_output_device", id)


func _on_test_button_pressed() -> void:
	if _audio_devices == null:
		return
	var speed := float(_get_draft_value("voice_speed"))
	if not _audio_devices.play_test_tone(self, _draft_volume, speed):
		ErrorDialog.present(self, "试听音暂时无法播放，请检查音频设备。")


func _refresh_extra_state() -> void:
	_saved_volume = (
		clampf(float(_chat.get_audio_state().get("volume", DEFAULT_VOLUME)), 0.0, 1.0)
		if _chat != null else DEFAULT_VOLUME
	)
	_draft_volume = _saved_volume


func _has_additional_changes() -> bool:
	return _chat != null and absf(_draft_volume - _saved_volume) > VOLUME_EPSILON


func _before_save_changes() -> Dictionary:
	_should_restore_device = false
	var selected := str(_get_draft_value("audio_output_device"))
	var devices: Array[String] = []
	if _audio_devices != null:
		devices = _audio_devices.list_output_devices()
	else:
		devices.append(AudioDeviceService.DEFAULT_OUTPUT_DEVICE)
	if not devices.has(selected):
		_populate_devices()
		return {"ok": false, "code": CODE_DEVICE_UNAVAILABLE, "message": "所选输出设备已不可用，请重新选择后保存。"}
	if _audio_devices != null and _audio_devices.get_output_device() != selected:
		_device_before_save = _audio_devices.get_output_device()
		if not _audio_devices.set_output_device(selected):
			return {"ok": false, "code": CODE_DEVICE_SWITCH_FAILED, "message": "无法切换到所选输出设备，设置未保存。"}
		_should_restore_device = true
	return {"ok": true}


func _on_save_failed() -> void:
	super._on_save_failed()
	if _should_restore_device and _audio_devices != null:
		_audio_devices.set_output_device(_device_before_save)
	_should_restore_device = false


func _apply_saved_changes() -> Dictionary:
	_should_restore_device = false
	if _chat != null and absf(_draft_volume - _saved_volume) > VOLUME_EPSILON:
		_chat.set_volume(_draft_volume)
	_saved_volume = _draft_volume
	return {"ok": true}
