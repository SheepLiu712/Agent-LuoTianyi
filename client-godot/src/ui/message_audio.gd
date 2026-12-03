extends VBoxContainer
## 回复语音播放条：重放/暂停/继续/停止请求、波形进度与不可用提示。

signal action_requested(action_id: String)

enum PlaybackStatus { IDLE, PLAYING, PAUSED }

const UiStyleController = preload("res://src/application/ui_style_controller.gd")
const MessageWaveform = preload("res://src/ui/message_waveform.gd")
const ToastOverlay = preload("res://src/ui/toast_overlay.gd")
const UiMotion = preload("res://src/ui/ui_motion.gd")
const ACTION_PLAY := "play"
const ACTION_PAUSE := "pause"
const ACTION_RESUME := "resume"
const ACTION_STOP := "stop"
const PLAYBACK_STATUSES := {
	"idle": PlaybackStatus.IDLE, "playing": PlaybackStatus.PLAYING, "paused": PlaybackStatus.PAUSED,
}
const STATUS_ACTIONS := {
	PlaybackStatus.IDLE: ACTION_PLAY, PlaybackStatus.PLAYING: ACTION_PAUSE, PlaybackStatus.PAUSED: ACTION_RESUME,
}
const STATUS_LABELS := {
	PlaybackStatus.IDLE: "重放", PlaybackStatus.PLAYING: "暂停", PlaybackStatus.PAUSED: "继续",
}

var _status: PlaybackStatus = PlaybackStatus.IDLE
var _ui_style: UiStyleController
var _last_code := ""

@onready var _play: Button = %Play
@onready var _wave: MessageWaveform = %Wave
@onready var _time: Label = %Time
@onready var _stop: Button = %Stop


func _ready() -> void:
	_play.pressed.connect(_on_play_pressed)
	_stop.pressed.connect(_on_stop_pressed)
	UiMotion.bind_interactive_cursors(self)
	_apply_ui_style()


## 宿主可在加入场景树前注入样式；就绪后才访问内部节点。
func set_ui_style(style: UiStyleController) -> void:
	_ui_style = style
	if is_node_ready():
		_apply_ui_style()


## 就绪后以 ReplyAudio.get_message_audio() 的快照更新；缺失或非法字段安全回退。
func update_state(state: Dictionary) -> void:
	var is_available := bool(state.get("available", false))
	var code := str(state.get("code", ""))
	visible = is_available
	if is_available or code.is_empty():
		_last_code = ""
	elif code != _last_code:
		_last_code = code
		ToastOverlay.present_in(
			self, "这条语音无法播放。", ToastOverlay.KIND_WARNING, ToastOverlay.DEFAULT_SECONDS, _ui_style
		)
	_status = PLAYBACK_STATUSES.get(str(state.get("status", "")), PlaybackStatus.IDLE)
	_update_play_icon()
	_play.text = str(STATUS_LABELS.get(_status, STATUS_LABELS[PlaybackStatus.IDLE]))
	_play.disabled = not is_available or bool(state.get("is_playback_blocked", false))
	_stop.visible = _status != PlaybackStatus.IDLE
	var duration_seconds := _get_nonnegative_seconds(state, "duration_seconds")
	var position_seconds := _get_nonnegative_seconds(state, "position_seconds")
	_time.text = (
		"%.1f 秒" % duration_seconds if _status == PlaybackStatus.IDLE
		else "%.1f/%.1f 秒" % [position_seconds, duration_seconds]
	)
	var waveform: Variant = state.get("waveform")
	_wave.values = waveform if waveform is PackedFloat32Array else PackedFloat32Array()
	_wave.progress = position_seconds / duration_seconds if duration_seconds > 0.0 else 0.0


func _apply_ui_style() -> void:
	if _ui_style == null:
		return
	_ui_style.register_icon(_stop, "media_stop")
	_update_play_icon()


func _update_play_icon() -> void:
	if _ui_style != null:
		_ui_style.register_icon(_play, "media_pause" if _status == PlaybackStatus.PLAYING else "media_play")


func _get_nonnegative_seconds(state: Dictionary, key: String) -> float:
	var raw: Variant = state.get(key, 0.0)
	if not (raw is int or raw is float or (raw is String and raw.is_valid_float())):
		return 0.0
	var seconds := float(raw)
	return maxf(0.0, seconds) if is_finite(seconds) else 0.0


func _on_play_pressed() -> void:
	if visible and not _play.disabled:
		action_requested.emit(str(STATUS_ACTIONS.get(_status, ACTION_PLAY)))


func _on_stop_pressed() -> void:
	if visible and _stop.visible:
		action_requested.emit(ACTION_STOP)
