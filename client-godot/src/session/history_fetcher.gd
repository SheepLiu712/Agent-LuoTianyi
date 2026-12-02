extends Node
## 单请求历史抓取：一次只在途一个请求，用 generation 让旧结果失效。
## 只做「发一次、失败最多再试一次」；重试资格由策略决定，
## 是否继续翻页、要不要落库都属于上层，不在这里堆状态。

const Policy = preload("res://src/session/history_sync_policy.gd")

const Defaults = preload("res://src/network/network_defaults.gd")
const RETRY_DELAY_SECONDS := Defaults.HISTORY_RETRY_DELAY_SECONDS

var _api: Node
var _generation := 0


func _init(api: Node) -> void:
	_api = api
	if api.get_parent() == null:
		add_child(api)


func cancel() -> void:
	_generation += 1
	_api.cancel()


func fetch(session: Dictionary, after_index: int, through_index: int, count: int = -1, direction: String = "desc") -> Dictionary:
	count = Policy.get_page_size() if count < 0 else count
	_generation += 1
	var generation := _generation
	var response: Dictionary = await _api.fetch_page(session, after_index, through_index, count, direction)
	if generation != _generation:
		return _cancelled()
	if response.ok or not Policy.retryable(str(response.code), int(response.status)):
		return response
	return await _retry(session, after_index, through_index, count, direction, generation)


func fetch_state(session: Dictionary) -> Dictionary:
	_generation += 1
	var generation := _generation
	var response: Dictionary = await _api.fetch_state(session)
	return _cancelled() if generation != _generation else response


func _retry(session: Dictionary, after_index: int, through_index: int, count: int, direction: String, generation: int) -> Dictionary:
	await get_tree().create_timer(RETRY_DELAY_SECONDS).timeout
	if generation != _generation:
		return _cancelled()
	var response: Dictionary = await _api.fetch_page(session, after_index, through_index, count, direction)
	return _cancelled() if generation != _generation else response


static func _cancelled() -> Dictionary:
	return {"ok": false, "code": "CANCELLED", "status": 0, "data": {}}
