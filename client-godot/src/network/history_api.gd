extends Node
const Character = preload("res://src/domain/character.gd")
const Transport = preload("res://src/network/http_transport.gd")
const Defaults = preload("res://src/network/network_defaults.gd")
## 历史页 HTTP 客户端：一次只允许一个在途请求。
## 只负责「发请求 / 识别失败类别 / 解析响应」三件事，
## 分页、重试与边界判定都在会话层，避免这里再长出一套状态机。

const ServerAddress = preload("res://src/domain/server_address.gd")
const HttpErrorBody = preload("res://src/network/http_error_body.gd")
const Events = preload("res://src/logging/log_events.gd")

## 每批 30 条：与分页口径一致，避免「首屏拉 50 条」的隐性放大。
const DEFAULT_COUNT := 30
const MAX_COUNT := 200
const MAX_BODY_BYTES := Defaults.DEFAULT_MAX_BODY_BYTES


var _transport: Node
var _logger: RefCounted


func _init(timeout: float, logger: RefCounted) -> void:
	_logger = logger
	_transport = Transport.new(timeout, MAX_BODY_BYTES, logger)
	add_child(_transport)


func fetch_state(session: Dictionary) -> Dictionary:
	if not _valid_credentials(session):
		return _failure("INVALID_INPUT")
	var character := _text(session, "character_id")
	if character.is_empty():
		character = Character.DEFAULT_ID
	return await _fetch(session, _server(session) + "/history/state?character_id=" + character.uri_encode(), "/history/state")


func fetch_page(session: Dictionary, after_index: int, through_index: int, count: int = DEFAULT_COUNT, direction: String = "desc") -> Dictionary:
	if not _valid_request(session, after_index, through_index, count, direction):
		return _failure("INVALID_INPUT")
	return await _fetch(session, _url(session, after_index, through_index, count, direction), "/history")


func _fetch(session: Dictionary, url: String, _endpoint: String) -> Dictionary:
	return await _transport.send(url, HTTPClient.METHOD_GET, _headers(session), "", _decode)

func _decode(result: int, status: int, _headers: PackedStringArray, body: PackedByteArray) -> Dictionary:
	return _response(result, status, body)

func cancel() -> void:
	_transport.cancel()

func _exit_tree() -> void:
	cancel()

func _response(result: int, status: int, body: PackedByteArray) -> Dictionary:
	if result != HTTPRequest.RESULT_SUCCESS:
		return _transport_failure(result, status)
	if status != 200:
		return _http_failure(status, body)
	return _parse(status, body)


func _transport_failure(result: int, status: int) -> Dictionary:
	return _failure("TIMEOUT" if result == HTTPRequest.RESULT_TIMEOUT else "NETWORK_ERROR", status,
		Events.http_result_name(result))


func _http_failure(status: int, body: PackedByteArray) -> Dictionary:
	if status == 401 or status == 403:
		return _failure("AUTH_REJECTED", status, Events.http_failure_detail(body, status))
	if status == 409:
		return _failure("HISTORY_EPOCH_MISMATCH", status, Events.http_failure_detail(body, status))
	var failure := HttpErrorBody.classify(status, body, "HTTP_ERROR", Events.http_failure_detail(body, status))
	return _failure(failure.code, status, failure.detail)


func _parse(status: int, body: PackedByteArray) -> Dictionary:
	var parser := JSON.new()
	if parser.parse(body.get_string_from_utf8()) != OK:
		return _failure("INVALID_RESPONSE", status)
	if not parser.data is Dictionary:
		return _failure("INVALID_RESPONSE", status)
	return {"ok": true, "code": "OK", "status": status, "data": parser.data}


func _valid_request(session: Dictionary, after_index: int, through_index: int, count: int, direction: String) -> bool:
	if not _valid_count(count) or after_index < 0 or after_index > through_index or direction not in ["asc", "desc"] or _text(session, "history_epoch").is_empty():
		return false
	return _valid_credentials(session)


func _valid_count(count: int) -> bool:
	return count >= 1 and count <= MAX_COUNT


func _valid_credentials(session: Dictionary) -> bool:
	return not _text(session, "username").is_empty() \
		and not _text(session, "message_token").is_empty() \
		and not _server(session).is_empty() \
		and ServerAddress.allows_insecure(_server(session))


func _url(session: Dictionary, after_index: int, through_index: int, count: int, direction: String) -> String:
	return "%s/history?protocol_version=2&character_id=%s&history_epoch=%s&after_index=%d&through_index=%d&limit=%d&direction=%s" % [
		_server(session), _text(session, "character_id").uri_encode(), _text(session, "history_epoch").uri_encode(), after_index, through_index, count, direction,
	]


func _headers(session: Dictionary) -> PackedStringArray:
	return PackedStringArray(["Authorization: Bearer " + _text(session, "message_token")])


func _server(session: Dictionary) -> String:
	return ServerAddress.normalize(_text(session, "server"))


func _text(session: Dictionary, key: String) -> String:
	var value: Variant = session.get(key)
	return value if value is String else ""


static func _failure(code: String, status: int = 0, detail: String = "") -> Dictionary:
	return {"ok": false, "code": code, "status": status, "detail": detail, "data": {}}
