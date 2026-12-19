extends Node
## 单请求历史抓取与一次重试；必须由宿主挂树后调用异步方法。

const HistoryApi = preload("res://src/network/history_api.gd")
const HistorySyncPolicy = preload("res://src/session/history_sync_policy.gd")
const Defaults = preload("res://src/network/network_defaults.gd")
const CODE_CANCELLED := "CANCELLED"
const RETRY_DELAY_SECONDS := Defaults.HISTORY_RETRY_DELAY_SECONDS

var _api: HistoryApi
var _generation := 0


func _init(api: HistoryApi) -> void:
	_api = api
	if api.get_parent() == null:
		add_child(api)


func _exit_tree() -> void:
	cancel()


static func _cancelled() -> Dictionary:
	return {"ok": false, "code": CODE_CANCELLED, "status": 0, "data": {}}


func cancel() -> void:
	_generation += 1
	_api.cancel()


func fetch_async(
	session: Dictionary, after_index: int, through_index: int, count: int = -1, direction: String = "desc"
) -> Dictionary:
	if not is_inside_tree():
		return _cancelled()
	count = HistorySyncPolicy.get_page_size() if count < 0 else count
	_generation += 1
	var generation := _generation
	var response := await _fetch_page_once_async(session, after_index, through_index, count, direction, generation)
	if generation != _generation or not is_inside_tree():
		return _cancelled()
	if (
		response.get("ok", false)
		or not HistorySyncPolicy.is_retryable(str(response.get("code", "")), int(response.get("status", 0)))
	):
		return response
	await get_tree().create_timer(RETRY_DELAY_SECONDS).timeout
	if generation != _generation or not is_inside_tree():
		return _cancelled()
	return await _fetch_page_once_async(session, after_index, through_index, count, direction, generation)


func fetch_state_async(session: Dictionary) -> Dictionary:
	if not is_inside_tree():
		return _cancelled()
	_generation += 1
	var generation := _generation
	var response: Dictionary = await _api.fetch_state_async(session)
	return _cancelled() if generation != _generation or not is_inside_tree() else response


func _fetch_page_once_async(
	session: Dictionary, after_index: int, through_index: int, count: int, direction: String, generation: int
) -> Dictionary:
	var response: Dictionary = await _api.fetch_page_async(session, after_index, through_index, count, direction)
	return _cancelled() if generation != _generation or not is_inside_tree() else response
