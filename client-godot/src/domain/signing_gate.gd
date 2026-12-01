extends RefCounted
## 时间与滚动门禁不依赖窗口或平台。now 由宿主提供单调时钟秒数。
const READING_SECONDS := 5.0
const BOTTOM_TOLERANCE := 2.0
var status := "loading"
var elapsed := 0.0
var reached_bottom := false
var _last := -1.0
var _active := false

func begin_loading() -> void:
	status = "loading"
	elapsed = 0.0
	reached_bottom = false
	pause()

func mark_loaded() -> void:
	status = "reading"
	pause()

func mark_load_failed() -> void:
	status = "load_failed"
	pause()

func resume(now: float) -> void:
	if _active:
		return
	_active = true
	_last = now

func pause() -> void:
	_active = false
	_last = -1.0

func tick(now: float) -> void:
	if not _active or status not in ["reading", "ready"]:
		return
	if _last >= 0.0:
		elapsed += maxf(0.0, now - _last)
	_last = now
	_refresh()

func observe_scroll(value: float, maximum: float) -> void:
	if status not in ["reading", "ready"]:
		return
	reached_bottom = reached_bottom or value >= maximum - BOTTOM_TOLERANCE
	_refresh()

func begin_submit() -> bool:
	if not can_confirm():
		return false
	status = "submitting"
	pause()
	return true

func end_submit() -> void:
	status = "reading"
	_refresh()

func can_confirm() -> bool:
	return status == "ready"

func confirm_text() -> String:
	if status == "submitting":
		return "正在提交…"
	if status in ["loading", "load_failed"]:
		return "我已阅读并同意用户协议"
	var remaining := maxi(0, ceili(READING_SECONDS - elapsed))
	return "我已阅读并同意（剩余 %d 秒）" % remaining if remaining > 0 else "我已阅读并同意用户协议"

func hint_text() -> String:
	if status in ["loading", "load_failed", "submitting"]:
		return ""
	return "" if reached_bottom else "请阅读至协议底部"

func _refresh() -> void:
	status = "ready" if elapsed >= READING_SECONDS and reached_bottom else "reading"
