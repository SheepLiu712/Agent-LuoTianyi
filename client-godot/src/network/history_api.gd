extends Node
## 历史页 HTTP 客户端：一次只允许一个在途请求。
## 只负责发请求、识别失败类别与解析响应；分页、重试与边界判定在会话层。

const Character = preload("res://src/domain/character.gd")
const Transport = preload("res://src/network/http_transport.gd")
const Defaults = preload("res://src/network/network_defaults.gd")
const ServerAddress = preload("res://src/domain/server_address.gd")
const HttpErrorBody = preload("res://src/network/http_error_body.gd")
const LogEvents = preload("res://src/logging/log_events.gd")
const Result = preload("res://src/domain/result.gd")

## 每批 30 条：与分页口径一致，避免「首屏拉 50 条」的隐性放大。
const DEFAULT_COUNT := 30
const MAX_COUNT := 200
const MAX_BODY_BYTES := Defaults.DEFAULT_MAX_BODY_BYTES
const DIRECTIONS: Array[String] = ["asc", "desc"]
const HTTP_OK := 200
const HTTP_CONFLICT := 409

var _transport: Transport


func _init(timeout: float, _logger: RefCounted) -> void:
	_transport = Transport.new(timeout, MAX_BODY_BYTES, _logger)
	add_child(_transport)


func _exit_tree() -> void:
	cancel()


func cancel() -> void:
	_transport.cancel()


func fetch_state_async(session: Dictionary) -> Dictionary:
	if not _valid_credentials(session):
		return _failure("INVALID_INPUT")
	var character := _text(session, "character_id")
	if character.is_empty():
		character = Character.DEFAULT_ID
	return await _fetch_async(
		session,
		_server(session)
		+ "/history/state?character_id=" + character.uri_encode(),
	)


func fetch_page_async(
	session: Dictionary,
	after_index: int,
	through_index: int,
	count: int = DEFAULT_COUNT,
	direction: String = "desc"
) -> Dictionary:
	if not _valid_request(
		session, after_index, through_index, count, direction
	):
		return _failure("INVALID_INPUT")
	return await _fetch_async(
		session,
		_url(session, after_index, through_index, count, direction),
	)


func _fetch_async(session: Dictionary, url: String) -> Dictionary:
	return await _transport.send_async(
		url, HTTPClient.METHOD_GET, _headers(session), "", _decode
	)


func _decode(
	result: int,
	status: int,
	_headers: PackedStringArray,
	body: PackedByteArray
) -> Dictionary:
	return _response(result, status, body)


func _response(
	result: int, status: int, body: PackedByteArray
) -> Dictionary:
	if result != HTTPRequest.RESULT_SUCCESS:
		return _transport_failure(result, status)
	if status != HTTP_OK:
		return _http_failure(status, body)
	return _parse(status, body)


func _transport_failure(result: int, status: int) -> Dictionary:
	return _failure(
		"TIMEOUT" if result == HTTPRequest.RESULT_TIMEOUT else "NETWORK_ERROR",
		status,
		LogEvents.get_http_result_name(result),
	)


func _http_failure(status: int, body: PackedByteArray) -> Dictionary:
	if status in [401, 403]:
		return _failure(
			"AUTH_REJECTED",
			status,
			LogEvents.describe_http_failure(body, status),
		)
	if status == HTTP_CONFLICT:
		return _failure(
			"HISTORY_EPOCH_MISMATCH",
			status,
			LogEvents.describe_http_failure(body, status),
		)
	var failure := HttpErrorBody.classify(
		status,
		body,
		"HTTP_ERROR",
		LogEvents.describe_http_failure(body, status),
	)
	return _failure(
		str(failure.get("code", "HTTP_ERROR")),
		status,
		str(failure.get("detail", "")),
	)


func _parse(status: int, body: PackedByteArray) -> Dictionary:
	var parser := JSON.new()
	if (
		parser.parse(body.get_string_from_utf8()) != OK
		or not parser.data is Dictionary
	):
		return _failure("INVALID_RESPONSE", status)
	var success := Result.ok(parser.data)
	success["status"] = status
	return success


func _valid_request(
	session: Dictionary,
	after_index: int,
	through_index: int,
	count: int,
	direction: String
) -> bool:
	if (
		not _valid_count(count)
		or after_index < 0
		or after_index > through_index
		or direction not in DIRECTIONS
		or _text(session, "history_epoch").is_empty()
	):
		return false
	return _valid_credentials(session)


func _valid_count(count: int) -> bool:
	return count >= 1 and count <= MAX_COUNT


func _valid_credentials(session: Dictionary) -> bool:
	var server := _server(session)
	return (
		not _text(session, "username").is_empty()
		and not _text(session, "message_token").is_empty()
		and not server.is_empty()
		and ServerAddress.allows_insecure(server)
	)


func _url(
	session: Dictionary,
	after_index: int,
	through_index: int,
	count: int,
	direction: String
) -> String:
	return (
		"%s/history?protocol_version=2&character_id=%s&history_epoch=%s"
		+ "&after_index=%d&through_index=%d&limit=%d&direction=%s"
	) % [
		_server(session),
		_text(session, "character_id").uri_encode(),
		_text(session, "history_epoch").uri_encode(),
		after_index,
		through_index,
		count,
		direction,
	]


func _headers(session: Dictionary) -> PackedStringArray:
	return PackedStringArray([
		"Authorization: Bearer " + _text(session, "message_token"),
	])


func _server(session: Dictionary) -> String:
	return ServerAddress.normalize(_text(session, "server"))


func _text(session: Dictionary, key: String) -> String:
	var value: Variant = session.get(key)
	return value if value is String else ""


static func _failure(
	code: String, status: int = 0, detail: String = ""
) -> Dictionary:
	var result := Result.fail(code, detail)
	result["status"] = status
	return result
