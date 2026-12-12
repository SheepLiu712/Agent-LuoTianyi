extends Node
## 动态控制器：本地缓存优先，网络页只负责增量刷新。
## 未读使用每条动态独立的「活动水位 / 已读水位」，不再依赖全局发布时间。

signal dynamics_changed
signal unread_check_finished
signal unread_changed(count: int)
signal latest_unread_changed(post: Dictionary)

const ServerAddress = preload("res://src/domain/server_address.gd")
const AccountScope = preload("res://src/domain/account_scope.gd")
const DynamicsApi = preload("res://src/network/dynamics_api.gd")
const DynamicsPersistence = preload("res://src/session/dynamics_persistence.gd")
const Defaults = preload("res://src/network/network_defaults.gd")
const JsonNumber = preload("res://src/domain/json_number.gd")
const MessageTime = preload("res://src/domain/message_time.gd")
const ClientLog = preload("res://src/logging/client_log.gd")
const ModuleLogger = preload("res://src/logging/module_logger.gd")
const Result = preload("res://src/domain/result.gd")

const CODE_BUSY := "BUSY"
const CODE_CANCELLED := "CANCELLED"
const CODE_AUTH_REJECTED := "AUTH_REJECTED"
const CODE_COMMENT_NOT_ALLOWED := "COMMENT_NOT_ALLOWED"
const CODE_INVALID_INPUT := "INVALID_INPUT"
const CODE_INVALID_REPLY_TARGET := "INVALID_REPLY_TARGET"
const CODE_INVALID_RESPONSE := "INVALID_RESPONSE"
const CODE_NOT_READY := "NOT_READY"
const CODE_OK := "OK"
const CODE_UNKNOWN := "UNKNOWN"
const PHASE_READY := "ready"
const PHASE_FAILED := "failed"
const PHASE_LOADING := "loading"
const PHASE_COMPLETE := "complete"

const MAX_REFRESH_PAGES := 20
const SYNC_CANDIDATES := 5
const POLL_INTERVAL_SECONDS := 30.0
const SECONDS_PER_DAY := 86400

var _session: Dictionary = {}
var _logger: ClientLog
var _persistence: DynamicsPersistence
var _history_root := ""
var _api: DynamicsApi
var _generation := 0
var _timer: Timer
var _posts: Array[Dictionary] = []
var _comments: Dictionary[String, Dictionary] = {}
var _state: Dictionary = _initial_state()
var _is_unread_busy := false
var _is_writing := false
var _is_syncing := false
var _syncing_ids: Dictionary[String, bool] = {}
var _latest_unread: Dictionary = {}
var _preview_dismissed := ""
var _server_unread := 0
var _local_unread := 0
var _server_total_unread := 0
var _server_comment_unread := 0
var _has_feed_loaded := false
var _is_storage_ready := false
var _auth_paused := false
var _retention_days := DynamicsPersistence.DEFAULT_RETENTION_DAYS
var _last_notification: Dictionary = {}


func _init(
	logger: ClientLog,
	persistence: DynamicsPersistence = null,
	timeout: float = Defaults.DEFAULT_HTTP_TIMEOUT_SECONDS,
	api: DynamicsApi = null
) -> void:
	_logger = logger
	_persistence = persistence
	_api = api if api != null else DynamicsApi.new(logger, timeout)


func _ready() -> void:
	_timer = Timer.new()
	_timer.wait_time = POLL_INTERVAL_SECONDS
	add_child(_timer)
	if _api.get_parent() == null:
		add_child(_api)
	_timer.timeout.connect(_on_timer_timeout_async)


func _exit_tree() -> void:
	stop()


func _notification(what: int) -> void:
	if what == NOTIFICATION_PREDELETE and is_instance_valid(_api) and _api.get_parent() == null:
		_api.free()


static func _typed_posts(rows: Variant) -> Array[Dictionary]:
	var result: Array[Dictionary] = []
	if rows is Array:
		for row in rows:
			if row is Dictionary and not str(row.get("id", "")).is_empty():
				result.append(row)
	return result


static func _failure(code: String, detail: String = "") -> Dictionary:
	return Result.fail(code, detail)


static func _success() -> Dictionary:
	return Result.ok()


static func _initial_state() -> Dictionary:
	return {
		"code": "",
		"unread": 0,
		"unread_code": "",
		"has_more": false,
		"busy": false,
		"last_read": "",
		"unread_hint": false,
		"revision": 0,
		"local_unread_comments": 0,
		"cursor": ""
	}


static func _dictionary(value: Variant) -> Dictionary:
	return value if value is Dictionary else {}


static func _parse_activity_index(value: Variant) -> int:
	# SQLite DTO 的活动序号是十进制文本；JSON 网络序号仍遵循严格的数字契约。
	if value is String:
		return JsonNumber.parse_index(str(value).to_int()) if str(value).is_valid_int() else -1
	return JsonNumber.parse_index(value)


func set_retention_days(days: int) -> void:
	if days not in DynamicsPersistence.RETENTION_DAYS:
		return
	_retention_days = days
	if _persistence != null:
		_persistence.set_retention_days(days)
	if _is_storage_ready:
		_reload_all_async.call_deferred(_generation)
	else:
		_posts.assign(_posts.filter(_within_retention))
		_recompute_memory_unread()
		_notify()


func set_history_root(path: String) -> void:
	_history_root = path


func start_async(session: Dictionary) -> void:
	stop()
	_session = session.duplicate(true)
	_session["server"] = ServerAddress.normalize(str(session.get("server", "")))
	if _timer != null:
		_timer.start()
	var generation := _generation
	var is_opened := await _open_scope_async()
	if generation != _generation:
		return
	if is_opened:
		await _reload_all_async()
	if generation != _generation:
		return
	await refresh_unread_async()
	if generation != _generation:
		return


func stop() -> void:
	_generation += 1
	if _timer != null:
		_timer.stop()
	_api.cancel()
	_session.clear()
	_posts.clear()
	_comments.clear()
	_latest_unread.clear()
	_preview_dismissed = ""
	_server_unread = 0
	_local_unread = 0
	_server_total_unread = 0
	_server_comment_unread = 0
	_has_feed_loaded = false
	_is_storage_ready = false
	_auth_paused = false
	_is_unread_busy = false
	_is_writing = false
	_is_syncing = false
	_syncing_ids.clear()
	if _persistence != null:
		_persistence.invalidate_session()
	_state = _initial_state()
	unread_check_finished.emit()
	_last_notification.clear()
	_notify()


func get_state() -> Dictionary:
	var state := _state.duplicate(true)
	state["phase"] = _phase()
	return state


func get_posts() -> Array[Dictionary]:
	return _posts.duplicate(true)


## 本地 DTO 自带复合水位；没有水位字段的网络快照才退回发布时间比较。
func is_unread(post: Dictionary) -> bool:
	if post.has("last_activity_at"):
		var activity := str(post.get("last_activity_at", ""))
		if activity.is_empty():
			return false
		var read := str(post.get("read_activity_at", ""))
		if activity != read:
			return activity > read
		return _parse_activity_index(post.get("last_activity_id")) > _parse_activity_index(post.get("read_activity_id"))
	if str(post.get("author_type", "")) == "user":
		return false
	var created := str(post.get("created_at", ""))
	return not created.is_empty() and created > str(_state.get("last_read", ""))


func get_latest_unread() -> Dictionary:
	return _latest_unread.duplicate(true)


func dismiss_preview(id: String = "") -> void:
	if _latest_unread.is_empty():
		return
	if not id.is_empty() and str(_latest_unread.get("id", "")) != id:
		return
	_preview_dismissed = str(_latest_unread.get("id", ""))
	_latest_unread.clear()
	_notify()


func get_comments(id: String) -> Dictionary:
	return _ensure_comments(id).duplicate(true)


## 打开动态时复用轮询结果。已有缓存但没有提示时，再检查一次服务端摘要。
func needs_refresh_on_open_async() -> bool:
	if _session.is_empty() or _auth_paused or _state.busy or _is_writing:
		return false
	if not _has_feed_loaded or _state.unread_hint:
		return true
	var generation := _generation
	if _is_unread_busy:
		await unread_check_finished
	else:
		await refresh_unread_async()
	if generation != _generation or _auth_paused or _state.busy:
		return false
	return _state.unread_hint


# 本地可能仍有上次同步后没有点开的旧帖，不能用它们抵消服务端新发的动态。
func _missing_server_posts() -> bool:
	if _server_unread == 0:
		return false
	var cached := 0
	for post in _posts:
		if post.get("author_type") != "user" and str(post.get("created_at", "")) > _state.last_read:
			cached += 1
	return _server_unread > cached


func refresh_async() -> void:
	if _session.is_empty() or _state.get("busy", false) or _is_writing:
		return
	var generation := _generation
	_state["busy"] = true
	_notify()
	var result := await _sync_feed_async("", true, generation)
	if generation != _generation:
		return
	_has_feed_loaded = result.get("ok", false) or _has_feed_loaded
	_state["busy"] = false
	_state["code"] = result.get("code", "")
	if _pause_after_auth_rejected(result):
		_notify()
		return
	_notify()
	if result.get("ok", false):
		await sync_server_read_async()
		if generation == _generation and _state.unread_hint:
			await _schedule_comment_sync_async()


func load_more_async() -> void:
	if _session.is_empty() or _state.get("busy", false) or _is_writing or not _state.get("has_more", false):
		return
	var generation := _generation
	_state["busy"] = true
	_notify()
	var result := await _sync_feed_async(str(_state.get("cursor", "")), false, generation)
	if generation != _generation:
		return
	_state["busy"] = false
	_state["code"] = result.get("code", "")
	if _pause_after_auth_rejected(result):
		_notify()
		return
	_notify()


func accept_post_async(post: Dictionary) -> void:
	if post.is_empty() or str(post.get("id", "")).is_empty():
		return
	var generation := _generation
	if _is_storage_ready:
		var saved: Dictionary = await _persistence.save_posts_async([post], {"prune": false})
		if generation != _generation:
			return
		if saved.get("ok", false):
			await _reload_all_async()
			if generation != _generation:
				return
			return
	_posts = _merge([post], _posts)
	_has_feed_loaded = true
	_recompute_memory_unread()
	_notify()


func load_comments_async(id: String, should_load_more: bool = false) -> void:
	if _comments_blocked(id):
		return
	var state := _ensure_comments(id)
	var generation := _generation
	if state.get("busy", false) or (should_load_more and not state.get("has_more", false)):
		return
	if not state.get("loaded", false) and _is_storage_ready:
		await _load_cached_comments_async(id)
		if generation != _generation:
			return
	if _syncing_ids.has(id):
		return
	state = _ensure_comments(id)
	state["busy"] = true
	_notify()
	var cursor := str(state.get("cursor", "")) if should_load_more else ""
	var result := await _fetch_comment_page_async(id, state, cursor, generation)
	if generation != _generation:
		return
	state = _ensure_comments(id)
	state["busy"] = false
	state["code"] = result.get("code", "")
	_notify()


func refresh_comments_async(id: String) -> void:
	if _comments_blocked(id):
		return
	var state := _ensure_comments(id)
	var generation := _generation
	if bool(state.get("busy", false)) or _syncing_ids.has(id):
		return
	if not bool(state.get("loaded", false)) and _is_storage_ready:
		await _load_cached_comments_async(id, generation)
		if generation != _generation:
			return
	state = _ensure_comments(id)
	state["busy"] = true
	_notify()
	var result := await _fetch_comment_pages_async(id, state, str(state.get("cursor", "")), generation)
	if generation != _generation:
		return
	if bool(result.get("ok", false)):
		var page := _dictionary(result.get("data"))
		var has_more := bool(page.get("has_more", false))
		result = await _save_comment_page_async(
			id, [], str(page.get("cursor", "")), has_more, not has_more, false, state
		)
		if generation != _generation:
			return
		await _reload_all_async()
		if generation != _generation:
			return
	state["busy"] = false
	state["code"] = str(result.get("code", ""))
	_notify()


func refresh_unread_async() -> void:
	if _session.is_empty() or _is_unread_busy:
		return
	_is_unread_busy = true
	var generation := _generation
	var result: Dictionary = await _api.unread_async(_session)
	if generation != _generation:
		return
	if bool(result.get("ok", false)):
		result = _read_unread_counts(result)
	if bool(result.get("ok", false)):
		var applied := await _apply_server_unread_async(_dictionary(result.get("data")))
		if generation != _generation:
			return
		if not bool(applied.get("ok", false)):
			result = applied
	_is_unread_busy = false
	if _pause_after_auth_rejected(result):
		_notify()
		unread_check_finished.emit()
		return
	_state["unread_code"] = str(result.get("code", ""))
	_notify()
	unread_check_finished.emit()
	_log(_phase() if bool(result.get("ok", false)) else PHASE_FAILED, str(result.get("code", "")))


func _pause_after_auth_rejected(result: Dictionary) -> bool:
	if str(result.get("code", "")) != CODE_AUTH_REJECTED:
		return false
	if _auth_paused:
		return true
	# 令牌失效后继续每 30 秒轮询只会刷 ERROR；暂停并保留已加载缓存，
	# 等重新登录/start_async 时再恢复。
	_auth_paused = true
	if _timer != null:
		_timer.stop()
	_state["code"] = CODE_AUTH_REJECTED
	_state["unread_code"] = CODE_AUTH_REJECTED
	return true


func sync_server_read_async() -> Dictionary:
	if _session.is_empty():
		return _failure(CODE_NOT_READY)
	var generation := _generation
	var result: Dictionary = await _api.mark_read_async(_session)
	if generation != _generation:
		return _failure(CODE_CANCELLED)
	_log(PHASE_COMPLETE if bool(result.get("ok", false)) else PHASE_FAILED, str(result.get("code", "")))
	return result


## 单条已读：只推进该动态的本地 read_activity，并立即落库。
func mark_post_read_async(id: String) -> void:
	if id.is_empty():
		return
	var generation := _generation
	if _is_storage_ready:
		var marked: Dictionary = await _persistence.mark_post_read_async(id)
		if generation != _generation:
			return
		if not marked.get("ok", false):
			_state["unread_code"] = marked.get("code", "")
			_notify()
			return
		await _reload_all_async()
		if generation != _generation:
			return
		return
	for index in _posts.size():
		if str(_posts[index].get("id", "")) == id:
			_posts[index]["last_activity_at"] = str(
				_posts[index].get("last_activity_at", _posts[index].get("created_at", ""))
			)
			_posts[index]["read_activity_at"] = str(_posts[index].get("last_activity_at", ""))
			_posts[index]["read_activity_id"] = str(_posts[index].get("last_activity_id", ""))
			break
	_recompute_memory_unread()
	_notify()


## 全部已读：本地先行并立即刷新；服务端失败只提示网络异常，不回滚本地圆点。
func mark_read_async() -> void:
	var generation := _generation
	if _is_storage_ready:
		var marked: Dictionary = await _persistence.mark_all_read_async()
		if generation != _generation:
			return
		if not bool(marked.get("ok", false)):
			_state["unread_code"] = str(marked.get("code", ""))
			_notify()
			return
		await _reload_all_async()
		if generation != _generation:
			return
	else:
		for post in _posts:
			post["last_activity_at"] = str(post.get("last_activity_at", post.get("created_at", "")))
			post["read_activity_at"] = str(post.get("last_activity_at", post.get("created_at", "")))
			post["read_activity_id"] = str(post.get("last_activity_id", ""))
		_has_feed_loaded = true
		_recompute_memory_unread()
		_notify()
	if _session.is_empty():
		return
	var result: Dictionary = await _api.mark_read_async(_session)
	if generation != _generation:
		return
	if bool(result.get("ok", false)):
		_read_unread_counts(result)
		result = await _apply_server_unread_async(_dictionary(result.get("data")))
		if generation != _generation:
			return
	_state["unread_code"] = str(result.get("code", ""))
	_notify()


func publish_async(content: String) -> Dictionary:
	var generation := _generation
	var result: Dictionary = await _write_async("", content, "")
	if generation != _generation:
		return Result.fail(CODE_CANCELLED)
	_log_write("dynamics_post_publish", result)
	return result


func comment_async(id: String, content: String, parent_comment_id: String = "") -> Dictionary:
	var post := _find_post(id)
	if post.is_empty() or not post.get("allow_comment", false):
		var detail := "Post not found or comments disabled for post: %s" % id
		_log_comment_rejected(CODE_COMMENT_NOT_ALLOWED, detail)
		return _failure(CODE_COMMENT_NOT_ALLOWED, detail)
	if not parent_comment_id.is_empty():
		var has_parent := false
		for item in _ensure_comments(id).get("items", []):
			has_parent = has_parent or item.get("id", "") == parent_comment_id
		if not has_parent:
			var detail := "Parent comment not found: %s" % parent_comment_id
			_log_comment_rejected(CODE_INVALID_REPLY_TARGET, detail)
			return _failure(CODE_INVALID_REPLY_TARGET, detail)
	var generation := _generation
	var result: Dictionary = await _write_async(id, content, parent_comment_id)
	if generation != _generation:
		return Result.fail(CODE_CANCELLED)
	_log_write("dynamics_comment_created", result)
	return result


func _sync_feed_async(cursor: String, should_refresh: bool, generation: int) -> Dictionary:
	var result: Dictionary = await _api.fetch_page_async(_session, cursor)
	if generation != _generation:
		return Result.fail(CODE_CANCELLED)
	result = _validate_page(result)
	if not bool(result.get("ok", false)):
		return result
	var persisted := await _persist_posts_async(_typed_posts(result.get("items", [])), should_refresh)
	if generation != _generation:
		return Result.fail(CODE_CANCELLED)
	if not bool(persisted.get("ok", false)):
		return persisted
	_has_feed_loaded = true
	_state["unread"] = _badge_count(_local_unread)
	var page_state := await _write_page_state_async(str(result.get("cursor", "")), bool(result.get("has_more", false)))
	if generation != _generation:
		return Result.fail(CODE_CANCELLED)
	return result if bool(page_state.get("ok", false)) else page_state


func _fetch_comment_page_async(id: String, state: Dictionary, cursor: String, generation: int) -> Dictionary:
	var result: Dictionary = await _api.fetch_page_async(_session, cursor, true, id)
	if generation != _generation:
		return Result.fail(CODE_CANCELLED)
	result = _validate_page(result)
	if not bool(result.get("ok", false)):
		return result
	var saved := await _save_comment_page_async(
		id,
		_typed_posts(result.get("items", [])),
		str(result.get("cursor", "")),
		bool(result.get("has_more", false)),
		false,
		false,
		state
	)
	if generation != _generation:
		return Result.fail(CODE_CANCELLED)
	return result if bool(saved.get("ok", false)) else saved


func _fetch_comment_pages_async(id: String, state: Dictionary, start_cursor: String, generation: int) -> Dictionary:
	var cursor := start_cursor
	var visited: Dictionary[String, bool] = {}
	for _page_index in MAX_REFRESH_PAGES:
		if generation != _generation:
			return Result.fail(CODE_CANCELLED)
		visited[cursor] = true
		var result := await _fetch_comment_page_async(id, state, cursor, generation)
		if generation != _generation:
			return Result.fail(CODE_CANCELLED)
		if not bool(result.get("ok", false)):
			return result
		var has_more := bool(result.get("has_more", false))
		var next_cursor := str(result.get("cursor", ""))
		if not has_more:
			return Result.ok({"cursor": next_cursor, "has_more": false})
		if next_cursor.is_empty() or visited.has(next_cursor):
			return Result.fail(CODE_INVALID_RESPONSE, "comment cursor did not advance")
		cursor = next_cursor
	return Result.ok({"cursor": cursor, "has_more": true})


func _write_async(id: String, content: String, parent: String) -> Dictionary:
	if content.strip_edges().is_empty():
		return Result.fail(CODE_INVALID_INPUT, "comment content is empty")
	if _write_blocked(id):
		return Result.fail(CODE_BUSY, "dynamics write is blocked by another operation")
	_is_writing = true
	var generation := _generation
	var result: Dictionary = await _api.write_async(_session, id, content, parent)
	if generation != _generation:
		return Result.fail(CODE_CANCELLED)
	var item: Dictionary = {}
	if bool(result.get("ok", false)):
		item = _dictionary(_dictionary(result.get("data")).get("item"))
		if str(item.get("id", "")).is_empty():
			result = Result.fail(CODE_INVALID_RESPONSE, "written item is missing its id")
		else:
			await _accept_written_item_async(id, item)
			if generation != _generation:
				return Result.fail(CODE_CANCELLED)
	_is_writing = false
	_notify()
	if not bool(result.get("ok", false)):
		return Result.fail(str(result.get("code", CODE_INVALID_RESPONSE)), str(result.get("detail", "")))
	return Result.ok({"item_id": str(item.get("id", "")), "item": item.duplicate(true)})


func _accept_written_item_async(id: String, item: Dictionary) -> void:
	var generation := _generation
	if id.is_empty():
		await _persist_posts_async([item], false, false)
		return
	var state := _ensure_comments(id)
	var saved := await _save_comment_page_async(
		id, [item], str(state.get("cursor", "")), bool(state.get("has_more", false)), false, true, state
	)
	if generation != _generation:
		return
	if bool(saved.get("ok", false)):
		await _reload_all_async()


func _open_scope_async() -> bool:
	if _persistence == null:
		return false
	var scope := AccountScope.cache_key(_session)
	if scope.is_empty() or _history_root.is_empty():
		return false
	var generation := _generation
	var result: Dictionary = await _persistence.open_scope_async(_history_root, scope)
	if generation == _generation and str(result.get("code", "")) == "STALE_SCOPE":
		# 聊天历史与动态会并发打开同一作用域；新实现已合并等待，这里再兜底重试一次。
		result = await _persistence.open_scope_async(_history_root, scope)
	if generation != _generation:
		return false
	_is_storage_ready = result.get("ok", false)
	if not _is_storage_ready:
		_state["code"] = str(result.get("code", "STORAGE_UNAVAILABLE"))
		_notify()
	return result.get("ok", false)


func _reload_all_async(expected_generation: int = -1) -> void:
	if expected_generation >= 0 and expected_generation != _generation:
		return
	if not _is_storage_ready:
		return
	var generation := _generation
	var result: Dictionary = await _persistence.load_posts_async()
	if generation != _generation:
		return
	if not result.get("ok", false):
		_state["code"] = result.get("code", "")
		_notify()
		return
	_apply_posts(_dictionary(result.get("data")))
	_state["code"] = CODE_OK
	_notify()


func _reload_summary_async() -> void:
	if not _is_storage_ready:
		_recompute_memory_unread()
		_notify()
		return
	var generation := _generation
	var result: Dictionary = await _persistence.load_summary_async()
	if generation != _generation:
		return
	if not result.get("ok", false):
		_state["unread_code"] = result.get("code", "")
		_notify()
		return
	_apply_summary(_dictionary(result.get("data")))
	_notify()


func _apply_posts(data: Dictionary) -> void:
	_posts = _typed_posts(data.get("posts", []))
	if not _posts.is_empty():
		_has_feed_loaded = true
	var state := _dictionary(data.get("state"))
	_state["last_read"] = str(state.get("server_read_at", ""))
	_state["has_more"] = bool(state.get("has_more", false))
	_state["cursor"] = str(state.get("posts_cursor", ""))
	_state["revision"] = int(state.get("revision", 0))
	_apply_summary(data)


func _apply_summary(data: Dictionary) -> void:
	var state := _dictionary(data.get("state"))
	if not state.is_empty():
		_state["last_read"] = str(state.get("server_read_at", ""))
		_state["has_more"] = bool(state.get("has_more", _state.get("has_more", false)))
		_state["cursor"] = str(state.get("posts_cursor", _state.get("cursor", "")))
		_state["revision"] = int(state.get("revision", _state.get("revision", 0)))
	var local_unread := int(data.get("unread_count", 0))
	var local_comments := int(data.get("local_unread_comments", 0))
	_local_unread = local_unread
	_state["local_unread_comments"] = local_comments
	_state["unread"] = _badge_count(_local_unread)
	_state["unread_hint"] = _missing_server_posts() or _server_comment_unread > local_comments
	var latest := _dictionary(data.get("latest_unread"))
	_latest_unread = {} if str(latest.get("id", "")) == _preview_dismissed else latest.duplicate(true)


# 冷启动尚未拉到 feed 时用服务端总数撑住徽标；缓存存在后完全以本地水位为准。
func _badge_count(local_unread: int) -> int:
	if not _has_feed_loaded and local_unread == 0 and _server_total_unread > 0:
		return _server_total_unread
	return local_unread


func _write_page_state_async(cursor: String, has_more: bool) -> Dictionary:
	if not _is_storage_ready:
		_state["cursor"] = cursor
		_state["has_more"] = has_more
		return _success()
	var generation := _generation
	var result: Dictionary = await (
		_persistence
		. write_state_async(
			{
				"posts_cursor": cursor,
				"has_more": has_more,
				"last_sync_ms": MessageTime.get_now_ms(),
			}
		)
	)
	if generation != _generation:
		return _failure(CODE_CANCELLED)
	if not result.get("ok", false):
		return result
	await _reload_all_async()
	if generation != _generation:
		return _failure(CODE_CANCELLED)
	return _success()


func _persist_posts_async(items: Array[Dictionary], should_refresh: bool, should_prune: bool = true) -> Dictionary:
	if not _is_storage_ready:
		_merge_memory(items, should_refresh)
		return _success()
	var generation := _generation
	var result: Dictionary = await _persistence.save_posts_async(items, {"prune": should_refresh and should_prune})
	if generation != _generation:
		return _failure(CODE_CANCELLED)
	if not result.get("ok", false):
		return result
	await _reload_all_async()
	if generation != _generation:
		return _failure(CODE_CANCELLED)
	return _success()


func _merge_memory(items: Array[Dictionary], should_refresh: bool) -> void:
	var existing: Array[Dictionary] = []
	if not should_refresh:
		existing = _posts
	_posts = _merge(existing, items)
	_posts.assign(_posts.filter(_within_retention))
	_posts.sort_custom(
		func(a: Dictionary, b: Dictionary) -> bool:
			return (
				str(a.get("created_at", "")) > str(b.get("created_at", ""))
				or (
					str(a.get("created_at", "")) == str(b.get("created_at", ""))
					and str(a.get("id", "")) > str(b.get("id", ""))
				)
			)
	)
	_recompute_memory_unread()


func _within_retention(post: Dictionary) -> bool:
	var created_ms := MessageTime.convert_to_display_ms(post.get("created_at", ""))
	var cutoff_ms := MessageTime.get_now_ms() - _retention_days * SECONDS_PER_DAY * MessageTime.MILLISECONDS_PER_SECOND
	return created_ms >= cutoff_ms


func _recompute_memory_unread() -> void:
	_state["local_unread_comments"] = 0
	_latest_unread = {}
	for post in _posts:
		if is_unread(post):
			_latest_unread = post.duplicate(true)
			break
	var count := 0
	for post in _posts:
		if is_unread(post):
			count += 1
	_local_unread = count
	_state["unread"] = _badge_count(count)
	_state["unread_hint"] = (
		_missing_server_posts() or _server_comment_unread > int(_state.get("local_unread_comments", 0))
	)
	if not _latest_unread.is_empty() and str(_latest_unread.get("id", "")) == _preview_dismissed:
		_latest_unread.clear()


func _read_unread_counts(result: Dictionary) -> Dictionary:
	var data := _dictionary(result.get("data"))
	for key in ["unread_count", "unread_dynamic_count", "unread_comment_count"]:
		if JsonNumber.parse_index(data.get(key, 0)) < 0:
			return Result.fail(CODE_INVALID_RESPONSE, "invalid unread count: " + key)
	_server_total_unread = JsonNumber.parse_index(data.get("unread_count", 0))
	_server_unread = JsonNumber.parse_index(data.get("unread_dynamic_count", _server_total_unread))
	_server_comment_unread = JsonNumber.parse_index(data.get("unread_comment_count", 0))
	return result


func _apply_server_unread_async(data: Dictionary) -> Dictionary:
	if not _is_storage_ready:
		if data.get("last_read_dynamic_at") is String:
			_state["last_read"] = str(data.get("last_read_dynamic_at", ""))
		_recompute_memory_unread()
		return Result.ok()
	var patch: Dictionary = {"last_sync_ms": MessageTime.get_now_ms()}
	if data.get("last_read_dynamic_at") is String:
		patch["server_read_at"] = str(data.get("last_read_dynamic_at", ""))
	if data.get("last_read_comment_at") is String:
		patch["server_comment_read_at"] = str(data.get("last_read_comment_at", ""))
	var generation := _generation
	var result: Dictionary = await _persistence.write_state_async(patch)
	if generation != _generation:
		return Result.fail(CODE_CANCELLED)
	if not bool(result.get("ok", false)):
		return result
	await _reload_summary_async()
	if generation != _generation:
		return Result.fail(CODE_CANCELLED)
	return Result.ok()


func _load_cached_comments_async(id: String, expected_generation: int = -1) -> void:
	if expected_generation >= 0 and expected_generation != _generation:
		return
	if not _comments.has(id):
		_comments[id] = _empty_comments()
	var state: Dictionary = _comments[id]
	if (
		bool(state.get("loading", false))
		or bool(state.get("loaded", false))
		or bool(state.get("cache_attempted", false))
		or not _is_storage_ready
	):
		return
	state["loading"] = true
	state["cache_attempted"] = true
	var generation := _generation
	var result: Dictionary = await _persistence.load_comments_async(id)
	if generation != _generation or not _comments.has(id):
		return
	state["loading"] = false
	if bool(result.get("ok", false)):
		_apply_comment_page(state, _dictionary(result.get("data")))
	else:
		state["code"] = str(result.get("code", ""))
	_notify()


func _refresh_comments_from_store_async(id: String) -> Dictionary:
	if not _is_storage_ready:
		return Result.fail(CODE_NOT_READY)
	var generation := _generation
	var result: Dictionary = await _persistence.load_comments_async(id)
	if generation != _generation:
		return Result.fail(CODE_CANCELLED)
	if bool(result.get("ok", false)):
		_apply_comment_page(_ensure_comments(id), _dictionary(result.get("data")), true)
	return result


func _save_comment_page_async(
	id: String,
	items: Array[Dictionary],
	cursor: String,
	has_more: bool,
	should_mark_synced: bool,
	is_user_written: bool,
	state: Dictionary
) -> Dictionary:
	if not _is_storage_ready:
		if not items.is_empty():
			state["items"] = _merge(_typed_posts(state.get("items", [])), items)
			_sort_comments(state.get("items", []))
		state["loaded"] = true
		state["cursor"] = cursor
		state["has_more"] = has_more
		return _success()
	var generation := _generation
	var saved: Dictionary = await (
		_persistence
		. save_comments_async(
			id,
			items,
			{
				"cursor": cursor,
				"has_more": has_more,
				"mark_synced": should_mark_synced,
				"user_written": is_user_written,
			}
		)
	)
	if generation != _generation:
		return _failure(CODE_CANCELLED)
	if not saved.get("ok", false):
		return saved
	var loaded := await _refresh_comments_from_store_async(id)
	if generation != _generation:
		return _failure(CODE_CANCELLED)
	if not bool(loaded.get("ok", false)):
		return loaded
	await _reload_summary_async()
	if generation != _generation:
		return _failure(CODE_CANCELLED)
	return _success()


# 有界发现：只对已缓存且计数增长的动态拉尾部，用户评论过的优先。
func _schedule_comment_sync_async() -> void:
	if _is_syncing or not _is_storage_ready or _session.is_empty():
		return
	# 服务端评论未读数高于本地聚合时，缓存页里可能藏着未刷新的旧帖回复；
	# 只对本地前几条做有界尾部探测，找不到就保留通用提示。
	var probe_all := _server_comment_unread > int(_state.get("local_unread_comments", 0))
	var candidates: Array[Dictionary] = []
	for post in _posts:
		if bool(post.get("needs_comment_sync", false)) or probe_all:
			candidates.append(post)
	candidates.sort_custom(
		func(a: Dictionary, b: Dictionary) -> bool:
			if bool(a.get("user_commented", false)) != bool(b.get("user_commented", false)):
				return bool(a.get("user_commented", false))
			return str(a.get("last_activity_at", "")) > str(b.get("last_activity_at", ""))
	)
	if candidates.size() > SYNC_CANDIDATES:
		candidates = candidates.slice(0, SYNC_CANDIDATES)
	if candidates.is_empty():
		return
	await _sync_candidates_async(candidates)


func _sync_candidates_async(candidates: Array[Dictionary]) -> void:
	var generation := _generation
	_is_syncing = true
	for post in candidates:
		if generation != _generation:
			return
		if not post is Dictionary:
			continue
		var id := str(post.get("id", ""))
		if id.is_empty():
			continue
		_syncing_ids[id] = true
		await _sync_tail_async(id)
		if generation != _generation:
			return
		_syncing_ids.erase(id)
	_is_syncing = false


func _sync_tail_async(id: String) -> void:
	var generation := _generation
	var state := _ensure_comments(id)
	if bool(state.get("busy", false)):
		return
	if not bool(state.get("loaded", false)):
		await _load_cached_comments_async(id, generation)
		if generation != _generation:
			return
	state = _ensure_comments(id)
	var result := await _fetch_comment_pages_async(id, state, str(state.get("cursor", "")), generation)
	if generation != _generation or not bool(result.get("ok", false)):
		return
	var page := _dictionary(result.get("data"))
	var has_more := bool(page.get("has_more", false))
	var marked := await _save_comment_page_async(
		id, [], str(page.get("cursor", "")), has_more, not has_more, false, state
	)
	if generation != _generation:
		return
	if bool(marked.get("ok", false)):
		await _reload_all_async()


func _on_timer_timeout_async() -> void:
	if _session.is_empty() or _is_unread_busy or _auth_paused:
		return
	var generation := _generation
	await refresh_unread_async()
	if generation != _generation:
		return
	await _schedule_comment_sync_async()


func _comments_blocked(id: String) -> bool:
	return _session.is_empty() or _is_writing or _find_post(id).is_empty()


func _write_blocked(id: String) -> bool:
	return (
		_is_writing
		or _session.is_empty()
		or bool(_state.get("busy", false))
		or (not id.is_empty() and bool(_ensure_comments(id).get("busy", false)))
	)


func _ensure_comments(id: String) -> Dictionary:
	if not _comments.has(id):
		_comments[id] = _empty_comments()
	var state: Dictionary = _comments[id]
	if (
		not state.get("loaded", false)
		and not state.get("loading", false)
		and not state.get("cache_attempted", false)
		and _is_storage_ready
	):
		_load_cached_comments_async.call_deferred(id, _generation)
	return state


func _empty_comments() -> Dictionary:
	var items: Array[Dictionary] = []
	return {
		"items": items,
		"has_more": false,
		"cursor": "",
		"busy": false,
		"code": "",
		"loaded": false,
		"loading": false,
		"cache_attempted": false,
		"loaded_at_ms": 0
	}


func _merge(existing: Array[Dictionary], incoming: Array[Dictionary]) -> Array[Dictionary]:
	var result: Array[Dictionary] = []
	var ids: Dictionary[String, bool] = {}
	for item in existing + incoming:
		var id := str(item.get("id", ""))
		if not id.is_empty() and not ids.has(id):
			result.append(item.duplicate(true))
			ids[id] = true
	return result


func _find_post(id: String) -> Dictionary:
	for item in _posts:
		if str(item.get("id", "")) == id:
			return item
	return {}


func _sort_comments(items: Array[Dictionary]) -> void:
	items.sort_custom(
		func(a: Dictionary, b: Dictionary) -> bool:
			return (
				str(a.get("created_at", "")) < str(b.get("created_at", ""))
				or (
					str(a.get("created_at", "")) == str(b.get("created_at", ""))
					and str(a.get("id", "")) < str(b.get("id", ""))
				)
			)
	)


func _phase() -> String:
	if bool(_state.get("busy", false)):
		return PHASE_LOADING
	if str(_state.get("code", "")) not in ["", CODE_OK] and _posts.is_empty():
		return PHASE_FAILED
	return PHASE_READY


func _notify() -> void:
	var snapshot: Dictionary = {"state": get_state(), "posts": _posts, "comments": _comments, "latest": _latest_unread}
	if snapshot == _last_notification:
		return
	_last_notification = snapshot.duplicate(true)
	_log(_phase(), str(_state.get("code", "")))
	dynamics_changed.emit()
	unread_changed.emit(int(_state.get("unread", 0)))
	latest_unread_changed.emit(get_latest_unread())


func _log(phase: String, code: String) -> void:
	_logger.record_as(
		"business",
		"dynamics_state",
		{
			"phase": phase,
			"code": code,
			"reason": "dynamics",
			"count": _posts.size(),
			"level": ModuleLogger.LEVEL_WARN if code not in ["", CODE_OK] else ModuleLogger.LEVEL_INFO
		}
	)


func _log_write(event: String, result: Dictionary) -> void:
	var is_ok: bool = result.get("ok", false)
	_logger.record_as(
		"business",
		event,
		{
			"phase": PHASE_COMPLETE if is_ok else PHASE_FAILED,
			"outcome": "success" if is_ok else "failure",
			"code": str(result.get("code", CODE_UNKNOWN)),
			"detail": str(result.get("detail", ""))
		}
	)


func _log_comment_rejected(code: String, detail: String) -> void:
	_logger.record_as(
		"business",
		"dynamics_comment_rejected",
		{"phase": PHASE_FAILED, "code": code, "level": ModuleLogger.LEVEL_WARN, "detail": detail}
	)


func _validate_page(result: Dictionary) -> Dictionary:
	if not bool(result.get("ok", false)):
		return result
	var rows: Variant = result.get("items")
	if not rows is Array or not result.get("has_more") is bool or not result.get("cursor") is String:
		return Result.fail(CODE_INVALID_RESPONSE, "invalid dynamics page shape")
	for row in rows:
		if not row is Dictionary or str(row.get("id", "")).is_empty():
			return Result.fail(CODE_INVALID_RESPONSE, "invalid dynamics row")
	return result


func _apply_comment_page(state: Dictionary, data: Dictionary, is_loaded: bool = false) -> void:
	var items := _typed_posts(data.get("comments", []))
	var meta := _dictionary(data.get("comment_state"))
	state["items"] = items
	state["cursor"] = str(meta.get("cursor", ""))
	state["has_more"] = bool(meta.get("has_more", false))
	state["loaded_at_ms"] = int(meta.get("loaded_at_ms", 0))
	state["loaded"] = is_loaded or not items.is_empty() or int(state.get("loaded_at_ms", 0)) > 0
	state["loading"] = false
