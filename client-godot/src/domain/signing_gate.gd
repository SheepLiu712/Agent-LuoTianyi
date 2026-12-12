extends RefCounted
## 时间与滚动门禁不依赖窗口或平台。now 由宿主提供单调时钟秒数。

enum GateStatus { LOADING, READING, READY, LOAD_FAILED, SUBMITTING }

const READING_SECONDS := 5.0
const BOTTOM_TOLERANCE := 2.0

var status: GateStatus = GateStatus.LOADING
var elapsed := 0.0
var has_reached_bottom := false

var _last := -1.0
var _is_active := false

func begin_loading() -> void:
	status = GateStatus.LOADING
	elapsed = 0.0
	has_reached_bottom = false
	pause()

func mark_loaded() -> void:
	status = GateStatus.READING
	pause()

func mark_load_failed() -> void:
	status = GateStatus.LOAD_FAILED
	pause()

func resume(now: float) -> void:
	if _is_active:
		return
	_is_active = true
	_last = now

func pause() -> void:
	_is_active = false
	_last = -1.0

func tick(now: float) -> void:
	if not _is_active or status not in [GateStatus.READING, GateStatus.READY]:
		return
	if _last >= 0.0:
		elapsed += maxf(0.0, now - _last)
	_last = now
	_refresh()

func observe_scroll(value: float, maximum: float) -> void:
	if status not in [GateStatus.READING, GateStatus.READY]:
		return
	has_reached_bottom = has_reached_bottom or value >= maximum - BOTTOM_TOLERANCE
	_refresh()

func begin_submit() -> bool:
	if not can_confirm():
		return false
	status = GateStatus.SUBMITTING
	pause()
	return true

func end_submit() -> void:
	status = GateStatus.READING
	_refresh()

func can_confirm() -> bool:
	return status == GateStatus.READY

func get_confirm_text() -> String:
	if status == GateStatus.SUBMITTING:
		return "正在提交…"
	if status in [GateStatus.LOADING, GateStatus.LOAD_FAILED]:
		return "我已阅读并同意用户协议"
	var remaining := maxi(0, ceili(READING_SECONDS - elapsed))
	return "我已阅读并同意（剩余 %d 秒）" % remaining if remaining > 0 else "我已阅读并同意用户协议"

func get_hint_text() -> String:
	if status in [GateStatus.LOADING, GateStatus.LOAD_FAILED, GateStatus.SUBMITTING]:
		return ""
	return "" if has_reached_bottom else "请阅读至协议底部"

func _refresh() -> void:
	status = GateStatus.READY if elapsed >= READING_SECONDS and has_reached_bottom else GateStatus.READING
