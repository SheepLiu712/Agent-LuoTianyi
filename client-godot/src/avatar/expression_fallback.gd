extends Node
## 语音播完后把角色表情恢复默认；服务端漏发 normal 或后续回复没有表情时也兜底。
## 从未播放过语音的回复不回正，表情保持到下一次表情。

const DEFAULT_EXPRESSION := "normal"
const DEFAULT_DELAY_SECONDS := 1.0

var _apply_default: Callable
var _delay_seconds := DEFAULT_DELAY_SECONDS
var _generation := 0
var _is_speaking := false
var _is_pending := false
var _spoken_since_expression := false


func _exit_tree() -> void:
	cancel()


func setup(apply_default: Callable, delay_seconds: float = DEFAULT_DELAY_SECONDS) -> void:
	_apply_default = apply_default
	_delay_seconds = maxf(0.0, delay_seconds)


## 新表情只登记待复位，真正计时等语音队列空闲后再开始。
func request_expression_reset() -> void:
	_is_pending = true
	_generation += 1
	_spoken_since_expression = _is_speaking


func set_speaking(is_speaking: bool) -> void:
	if is_speaking:
		_generation += 1
		_is_speaking = true
		_spoken_since_expression = true
		return
	_is_speaking = false


## 播放器和待播队列都空了，才开始计算语音结束后的延迟。
func notify_voice_idle() -> void:
	if not _is_speaking and _is_pending and _spoken_since_expression:
		_schedule()


func cancel() -> void:
	_generation += 1
	_is_speaking = false
	_is_pending = false
	_spoken_since_expression = false


func _schedule() -> void:
	if not is_inside_tree():
		return
	_generation += 1
	var generation := _generation
	var timer := get_tree().create_timer(_delay_seconds, true)
	timer.timeout.connect(func() -> void: _reset(generation), CONNECT_ONE_SHOT)


func _reset(generation: int) -> void:
	if not is_inside_tree() or generation != _generation or not _is_pending or _is_speaking:
		return
	_is_pending = false
	_spoken_since_expression = false
	if _apply_default.is_valid():
		_apply_default.call(DEFAULT_EXPRESSION)
