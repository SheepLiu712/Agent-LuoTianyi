extends RefCounted
## 历史分页大小、可重试错误与自动补齐条件的共享策略。

const PAGE_SIZE := 30
const SUPPORTED_PAGE_SIZES: Array[int] = [30, 50]
const RETRYABLE_CODES: Array[String] = ["NETWORK_ERROR", "TIMEOUT"]
const RETRYABLE_STATUS: Array[int] = [408, 429]
const HTTP_SERVER_ERROR_MIN := 500
const HTTP_SERVER_ERROR_MAX := 599

static var _page_size := PAGE_SIZE


static func set_page_size(size: int) -> void:
	if size in SUPPORTED_PAGE_SIZES:
		_page_size = size


static func get_page_size() -> int:
	return _page_size


## 只有传输层与限流/服务端瞬时错误值得自动重试；鉴权与格式错误不重试。
static func is_retryable(code: String, status: int) -> bool:
	if code in RETRYABLE_CODES or status in RETRYABLE_STATUS:
		return true
	return status >= HTTP_SERVER_ERROR_MIN and status <= HTTP_SERVER_ERROR_MAX


## 还有更早的历史没接上，且没有被暂停，才继续自动补齐。
static func should_continue_catchup(state: Dictionary) -> bool:
	if bool(state.get("is_paused", false)) or bool(state.get("is_joined", false)):
		return false
	if not bool(state.get("has_baseline", false)):
		return false
	return int(state.get("next_end", -1)) > 0
