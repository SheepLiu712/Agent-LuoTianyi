extends Node
## History HTTP endpoints (state + protocol v2 pages). Authorization always uses
## the in-memory message token; nothing is persisted.

const Defaults = preload("res://src/network/network_defaults.gd")

const STATE_PATH := "/history/state"
const PAGE_PATH := "/history"
const VALID_DIRECTIONS := ["asc", "desc"]

var _http: Node


func setup(http_client: Node) -> void:
	_http = http_client


func fetch_state(server_address: String, character_id: String, message_token: String) -> Dictionary:
	if character_id.strip_edges().is_empty():
		return _failure("INVALID_INPUT", "角色标识为空")
	if _http == null:
		return _failure("INTERNAL_ERROR", "网络组件未初始化")
	var response: Dictionary = await _http.request_json(
		server_address,
		STATE_PATH + "?character_id=" + character_id.uri_encode(),
		HTTPClient.METHOD_GET,
		null,
		message_token
	)
	var mapped := _map_common(response)
	if not bool(mapped.get("ok", false)):
		return mapped
	var data: Dictionary = mapped.get("data", {})
	if not _valid_state(data):
		return _failure("INVALID_RESPONSE", "历史状态响应格式无效", int(mapped.get("status", 0)))
	return mapped


func fetch_page(server_address: String, message_token: String, query: Dictionary) -> Dictionary:
	var character_id := str(query.get("character_id", ""))
	var epoch := str(query.get("history_epoch", ""))
	var direction := str(query.get("direction", "desc"))
	var after_index := int(query.get("after_index", 0))
	var through_index := int(query.get("through_index", -1))
	var limit := clampi(
		int(query.get("limit", Defaults.HISTORY_PAGE_SIZE)), 1, Defaults.HISTORY_MAX_PAGE_SIZE
	)
	if (
		character_id.is_empty()
		or epoch.is_empty()
		or direction not in VALID_DIRECTIONS
		or after_index < 0
	):
		return _failure("INVALID_INPUT", "历史查询参数无效")
	if _http == null:
		return _failure("INTERNAL_ERROR", "网络组件未初始化")
	var path := build_page_path(character_id, epoch, after_index, through_index, limit, direction)
	var response: Dictionary = await _http.request_json(
		server_address, path, HTTPClient.METHOD_GET, null, message_token
	)
	var mapped := _map_common(response)
	if not bool(mapped.get("ok", false)):
		return mapped
	var data: Dictionary = mapped.get("data", {})
	if not _valid_page(data):
		return _failure("INVALID_RESPONSE", "历史分页响应格式无效", int(mapped.get("status", 0)))
	return mapped


static func build_page_path(
	character_id: String,
	epoch: String,
	after_index: int,
	through_index: int,
	limit: int,
	direction: String
) -> String:
	var path := (
		PAGE_PATH
		+ "?protocol_version=2"
		+ "&character_id=" + character_id.uri_encode()
		+ "&history_epoch=" + epoch.uri_encode()
		+ "&after_index=" + str(after_index)
		+ "&limit=" + str(limit)
		+ "&direction=" + direction
	)
	if through_index >= 0:
		path += "&through_index=" + str(through_index)
	return path


## Rejects a state/page/notice that belongs to another account or character.
static func identity_matches(
	payload: Dictionary, user_id: String, character_id: String
) -> bool:
	var payload_user := str(payload.get("user_id", ""))
	var payload_character := str(payload.get("character_id", ""))
	if not payload_user.is_empty() and payload_user != user_id:
		return false
	if not payload_character.is_empty() and payload_character != character_id:
		return false
	return true


static func _map_common(response: Dictionary) -> Dictionary:
	if bool(response.get("ok", false)):
		return response
	var code := str(response.get("code", "HTTP_ERROR"))
	var status := int(response.get("status", 0))
	if status == 409:
		code = "HISTORY_EPOCH_MISMATCH"
	elif status == 401 or status == 403:
		code = "AUTH_REJECTED"
	elif status == 422:
		code = "INVALID_REQUEST"
	return {
		"ok": false,
		"code": code,
		"status": status,
		"detail": str(response.get("detail", "")),
		"data": response.get("data", {}),
	}


static func _valid_state(data: Dictionary) -> bool:
	for field in ["user_id", "character_id", "history_epoch"]:
		var value: Variant = data.get(field)
		if not (value is String) or str(value).is_empty():
			return false
	var latest: Variant = data.get("latest_index")
	return latest is int or latest is float


static func _valid_page(data: Dictionary) -> bool:
	var epoch: Variant = data.get("history_epoch")
	if not (epoch is String) or str(epoch).is_empty():
		return false
	if not (data.get("items") is Array):
		return false
	if not (data.get("covered_range") is Dictionary):
		return false
	var snapshot: Variant = data.get("snapshot_latest_index")
	if not (snapshot is int) and not (snapshot is float):
		return false
	return true


func _failure(code: String, detail: String, status: int = 0) -> Dictionary:
	return {"ok": false, "code": code, "status": status, "detail": detail, "data": {}}
