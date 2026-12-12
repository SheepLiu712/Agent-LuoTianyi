extends Node
## 动态流 HTTP 路由：分页、未读数、标记已读、发帖与评论。
## 返回页结构 {ok, code, items, has_more, cursor}；feed 状态归控制器所有。

const JsonNumber = preload("res://src/domain/json_number.gd")
const JsonRequest = preload("res://src/network/json_request.gd")
const Defaults = preload("res://src/network/network_defaults.gd")
const ServerAddress = preload("res://src/domain/server_address.gd")

const PAGE_SIZE := 10
const COMMENT_PAGE_SIZE := 20
const MAX_CONCURRENT_REQUESTS := 8

var _logger: RefCounted
var _timeout_seconds: float
var _requests: Array[JsonRequest] = []


func _init(
	logger: RefCounted,
	timeout: float = Defaults.DEFAULT_HTTP_TIMEOUT_SECONDS
) -> void:
	_logger = logger
	_timeout_seconds = timeout


func _exit_tree() -> void:
	cancel()


func cancel() -> void:
	for request in _requests.duplicate():
		request.cancel()


func fetch_page_async(
	session: Dictionary,
	cursor: String,
	comments: bool = false,
	id: String = ""
) -> Dictionary:
	var path := (
		"/dynamics/" + id.uri_encode() + "/comments"
		if comments
		else "/dynamics"
	)
	var result: Dictionary = await _request_async(
		session,
		path,
		HTTPClient.METHOD_GET,
		{},
		COMMENT_PAGE_SIZE if comments else PAGE_SIZE,
		cursor,
	)
	return (
		_page(result.get("data", {}), cursor, comments, id)
		if bool(result.get("ok", false))
		else result
	)


func unread_async(session: Dictionary) -> Dictionary:
	var result: Dictionary = await _request_async(session, "/dynamics/unread")
	if bool(result.get("ok", false)):
		var data: Dictionary = result.get("data", {})
		if JsonNumber.parse_index(data.get("unread_count")) < 0:
			return _failure("INVALID_RESPONSE")
		for field in ["unread_dynamic_count", "unread_comment_count"]:
			if JsonNumber.parse_index(data.get(field, 0)) < 0:
				return _failure("INVALID_RESPONSE")
	return result


func mark_read_async(session: Dictionary) -> Dictionary:
	var result: Dictionary = await _request_async(
		session, "/dynamics/read", HTTPClient.METHOD_POST
	)
	if bool(result.get("ok", false)):
		var data: Dictionary = result.get("data", {})
		if data.get("ok") != true:
			return _failure("INVALID_RESPONSE")
	return result


func write_async(
	session: Dictionary, id: String, content: String, parent: String
) -> Dictionary:
	var data := {"content": content}
	var path := "/dynamics"
	if not id.is_empty():
		path += "/" + id.uri_encode() + "/comments"
		data["parent_comment_id"] = null if parent.is_empty() else parent
	var result: Dictionary = await _request_async(
		session, path, HTTPClient.METHOD_POST, data
	)
	if bool(result.get("ok", false)):
		var result_data: Dictionary = result.get("data", {})
		if not _valid_item(
			result_data.get("item"), not id.is_empty(), id
		):
			return _failure(
				"INVALID_RESPONSE",
				"server item does not match the written post or comment",
			)
	return result


func _request_async(
	session: Dictionary,
	path: String,
	method: int = HTTPClient.METHOD_GET,
	data: Dictionary = {},
	limit: int = 0,
	cursor: String = ""
) -> Dictionary:
	if session.is_empty():
		return _failure("INVALID_INPUT", "not logged in")
	if _requests.size() >= MAX_CONCURRENT_REQUESTS:
		return _failure("BUSY")
	var server := ServerAddress.normalize(str(session.get("server", "")))
	var username := str(session.get("username", ""))
	var token := str(session.get("message_token", ""))
	if (
		server.is_empty()
		or username.is_empty()
		or token.is_empty()
		or not ServerAddress.allows_insecure(server)
	):
		return _failure("INVALID_INPUT", "session is incomplete")
	var http := JsonRequest.new(
		_timeout_seconds, Defaults.DEFAULT_MAX_BODY_BYTES, _logger
	)
	add_child(http)
	_requests.append(http)
	var url: String = server + path
	var headers := PackedStringArray()
	if method == HTTPClient.METHOD_GET:
		url += "?username=" + username.uri_encode()
		if limit > 0:
			url += "&limit=%s" % limit
		if not cursor.is_empty():
			url += "&cursor=" + cursor.uri_encode()
		headers.append("Authorization: Bearer " + token)
	else:
		data = data.duplicate(true)
		data.merge({"username": username, "token": token}, true)
	var result: Dictionary = await http.send_async(
		url, method, data, headers
	)
	_requests.erase(http)
	if is_instance_valid(http):
		http.queue_free()
	if not is_inside_tree():
		return _failure("CANCELLED")
	return result


func _page(
	data: Dictionary, cursor: String, comments: bool, id: String = ""
) -> Dictionary:
	if not _valid_page_shape(data, cursor, comments, id):
		return _failure("INVALID_RESPONSE")
	return {
		"ok": true,
		"code": "OK",
		"items": data.get("items", []),
		"has_more": bool(data.get("has_more", false)),
		"cursor": _page_cursor(data, cursor),
	}


func _valid_page_shape(
	data: Dictionary, cursor: String, comments: bool, id: String
) -> bool:
	var items: Variant = data.get("items")
	if not items is Array or not data.get("has_more") is bool:
		return false
	if not _valid_next_cursor(data, data.get("next_cursor"), cursor):
		return false
	if items.size() > (COMMENT_PAGE_SIZE if comments else PAGE_SIZE):
		return false
	for item in items:
		if not _valid_item(item, comments, id):
			return false
	return true


func _page_cursor(data: Dictionary, cursor: String) -> String:
	if bool(data.get("has_more", false)):
		return str(data.get("next_cursor", ""))
	var items: Array = data.get("items", [])
	if not items.is_empty() and items[-1] is Dictionary:
		var last: Dictionary = items[-1]
		if last.get("cursor") is String:
			return str(last.get("cursor", ""))
	return cursor


func _valid_item(item: Variant, comment: bool, id: String = "") -> bool:
	if not item is Dictionary:
		return false
	var row: Dictionary = item
	for field in ["id", "author_name", "content", "created_at", "author_type"]:
		if not row.get(field) is String:
			return false
	if str(row.get("id", "")).is_empty():
		return false
	if comment:
		var parent: Variant = row.get("parent_comment_id")
		return (
			row.get("dynamic_id") == id
			and (parent == null or parent is String)
		)
	return row.get("allow_comment") is bool


func _valid_next_cursor(
	data: Dictionary, next: Variant, cursor: String
) -> bool:
	if not bool(data.get("has_more", false)):
		return true
	var items: Array = data.get("items", [])
	return (
		next is String
		and not str(next).is_empty()
		and str(next) != cursor
		and not items.is_empty()
	)


static func _failure(code: String, detail: String = "") -> Dictionary:
	return {
		"ok": false,
		"code": code,
		"status": 0,
		"data": {},
		"detail": detail,
	}
