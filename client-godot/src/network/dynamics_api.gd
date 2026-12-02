extends Node
## HTTP routes, authentication and decoding; the controller owns feed state.
const JsonNumber = preload("res://src/domain/json_number.gd")
const Http = preload("res://src/network/json_request.gd")
const Defaults = preload("res://src/network/network_defaults.gd")
const PAGE_SIZE := 10
const COMMENT_PAGE_SIZE := 20
var _logger: RefCounted
var _timeout_seconds: float
var _requests: Array[Node] = []
func _init(logger: RefCounted, timeout: float = Defaults.DEFAULT_HTTP_TIMEOUT_SECONDS) -> void:
	_logger = logger
	_timeout_seconds = timeout
func cancel() -> void:
	for request in _requests.duplicate():
		request.cancel()
func fetch_page(session: Dictionary, cursor: String, comments: bool = false, id: String = "") -> Dictionary:
	var path := "/dynamics/" + id.uri_encode() + "/comments" if comments else "/dynamics"
	var result := await _request(session, path, HTTPClient.METHOD_GET, {}, COMMENT_PAGE_SIZE if comments else PAGE_SIZE, cursor)
	return _page(result.data, cursor, comments, id) if result.ok else result
func unread(session: Dictionary) -> Dictionary:
	var result := await _request(session, "/dynamics/unread")
	if result.ok:
		if JsonNumber.parse_index(result.data.get("unread_count")) < 0:
			return _failure("INVALID_RESPONSE")
		for field in ["unread_dynamic_count", "unread_comment_count"]:
			if JsonNumber.parse_index(result.data.get(field, 0)) < 0:
				return _failure("INVALID_RESPONSE")
	return result
func mark_read(session: Dictionary) -> Dictionary:
	var result := await _request(session, "/dynamics/read", HTTPClient.METHOD_POST)
	if result.ok and result.data.get("ok") != true:
		return _failure("INVALID_RESPONSE")
	return result
func write(session: Dictionary, id: String, content: String, parent: String) -> Dictionary:
	var data := {"content": content}
	var path := "/dynamics"
	if not id.is_empty():
		path += "/" + id.uri_encode() + "/comments"
		data.parent_comment_id = null if parent.is_empty() else parent
	var result := await _request(session, path, HTTPClient.METHOD_POST, data)
	if result.ok and not _valid_item(result.data.get("item"), not id.is_empty(), id):
		return _failure("INVALID_RESPONSE", "server item does not match the written post or comment")
	return result
func _request(session: Dictionary, path: String, method: int = HTTPClient.METHOD_GET, data: Dictionary = {},
		limit: int = 0, cursor: String = "") -> Dictionary:
	if session.is_empty() or _requests.size() >= 8:
		return _failure("BUSY")
	var http := Http.new(_timeout_seconds, Defaults.DEFAULT_MAX_BODY_BYTES, _logger)
	add_child(http)
	_requests.append(http)
	var url: String = str(session.server) + path
	var headers: PackedStringArray = []
	if method == HTTPClient.METHOD_GET:
		url += "?username=" + str(session.username).uri_encode()
		if limit > 0:
			url += "&limit=%s" % limit
		if not cursor.is_empty():
			url += "&cursor=" + cursor.uri_encode()
		headers.append("Authorization: Bearer " + str(session.message_token))
	else:
		data = data.duplicate(true)
		data.merge({"username": session.username, "token": session.message_token}, true)
	var result: Dictionary = await http.send(url, method, data, headers)
	_requests.erase(http)
	http.queue_free()
	return result


func _page(data: Dictionary, cursor: String, comments: bool, id: String = "") -> Dictionary:
	if not _valid_page_shape(data, cursor, comments, id):
		return _failure("INVALID_RESPONSE")
	return {
		"ok": true, "code": "OK", "items": data.items,
		"has_more": data.has_more, "cursor": _page_cursor(data, cursor),
	}


func _valid_page_shape(data: Dictionary, cursor: String, comments: bool, id: String) -> bool:
	if not data.get("items") is Array or not data.get("has_more") is bool:
		return false
	if not _valid_next_cursor(data, data.get("next_cursor"), cursor):
		return false
	if data.items.size() > (COMMENT_PAGE_SIZE if comments else PAGE_SIZE):
		return false
	for item in data.items:
		if not _valid_item(item, comments, id):
			return false
	return true


func _page_cursor(data: Dictionary, cursor: String) -> String:
	if data.has_more:
		return str(data.next_cursor)
	if not data.items.is_empty() and data.items[-1].get("cursor") is String:
		return str(data.items[-1].cursor)
	return cursor


func _valid_item(item: Variant, comment: bool, id: String = "") -> bool:
	if not item is Dictionary:
		return false
	for field in ["id", "author_name", "content", "created_at", "author_type"]:
		if not item.get(field) is String:
			return false
	if str(item.id).is_empty():
		return false
	if comment:
		return item.get("dynamic_id") == id \
			and (item.get("parent_comment_id") == null or item.get("parent_comment_id") is String)
	return item.get("allow_comment") is bool


func _valid_next_cursor(data: Dictionary, next: Variant, cursor: String) -> bool:
	return not data.has_more \
		or (next is String and not str(next).is_empty() and str(next) != cursor and not data.items.is_empty())


static func _failure(code: String, detail: String = "") -> Dictionary:
	return {"ok": false, "code": code, "status": 0, "data": {}, "detail": detail}
func _exit_tree() -> void:
	cancel()
