extends ScrollContainer
## 虚拟化聊天时间线：管理可见消息、测量高度、稳定阅读锚点与翻页请求。

signal avatar_edit_requested
signal visible_messages_changed(ids: Array[String])
signal at_latest_changed(at_latest: bool)
signal older_history_requested
signal user_interacted
signal audio_action_requested(id: String, action: String)
signal image_action_requested(id: String, action: String)
signal delivery_action_requested(id: String, action: String)

enum OlderState { IDLE, LOADING, EXHAUSTED }

const BUBBLE_SCENE = preload("res://scenes/ui/chat/message_bubble.tscn")
const MessageBubble = preload("res://src/ui/message_bubble.gd")
const UiStyleController = preload("res://src/application/ui_style_controller.gd")
const ClientPreferences = preload("res://src/application/client_preferences.gd")
const ChatTimeFormatter = preload("res://src/ui/chat_time_formatter.gd")

const ANCHOR_ID := "id"
const ANCHOR_OFFSET := "offset"
const SYSTEM_SPACING := 4.0
const COMPACT_SPACING := 8.0
const STANDARD_SPACING := 17.0
const SPACIOUS_SPACING := 24.0
const DEFAULT_ROW_HEIGHT := 100.0
const MIN_SYSTEM_HEIGHT := 18.0
const MIN_MESSAGE_HEIGHT := 54.0
const LATEST_TOLERANCE := 24.0
const GEOMETRY_EPSILON := 1.0
const OLDER_REQUEST_VIEWPORT_RATIO := 0.5
const OVERSCAN_ROWS := 2
const MAX_MEASURE_PASSES := 16
const TRACKED_PREFERENCE_KEYS: Array[String] = [
	"time_group_minutes", "timestamp_format", "chat_density", "chat_font_size", "font_family", "image_thumb_max",
]

var _messages: Array[Dictionary] = []
var _offsets: Array[float] = []
var _heights: Dictionary[String, float] = {}
var _nodes: Dictionary[String, MessageBubble] = {}
var _indices: Dictionary[String, int] = {}
var _time_markers: Dictionary[String, String] = {}
var _total := 0.0
var _width := 0.0
var _is_laying := false
var _is_programmatic_scroll := false
var _visible: Array[String] = []
var _is_restore_pending := false
var _is_restore_queued := false
var _is_measure_queued := false
var _pending_anchor: Dictionary = {}
var _is_pending_follow := false
var _stable_anchor: Dictionary = {}
var _is_stable_follow := true
var _is_stable_ready := false
var _was_at_latest := true
var _ui_style: UiStyleController
var _prefs: ClientPreferences
var _last_tail_id := ""
var _older_state: OlderState = OlderState.IDLE
var _measure_passes := 0
var _is_older_armed := false
var _user_avatar: Texture2D
var _agent_avatar: Texture2D

@onready var _canvas: Control = %Canvas


func _enter_tree() -> void:
	_connect_sources()


func _ready() -> void:
	get_v_scroll_bar().value_changed.connect(_on_v_scroll_bar_value_changed)
	get_v_scroll_bar().gui_input.connect(_on_gui_input)
	gui_input.connect(_on_gui_input)
	resized.connect(_on_resized)
	if not _messages.is_empty():
		_layout({}, _is_stable_follow)


func _exit_tree() -> void:
	_disconnect_sources()
	_is_measure_queued = false
	_is_restore_queued = false
	_is_restore_pending = false
	_is_laying = false


func _input(event: InputEvent) -> void:
	if not is_visible_in_tree() or not event is InputEventMouseButton or not event.pressed:
		return
	if event.button_index not in [MOUSE_BUTTON_WHEEL_UP, MOUSE_BUTTON_WHEEL_DOWN]:
		return
	if get_global_rect().has_point(get_global_mouse_position()):
		_is_restore_pending = false
		_measure_passes = 0
		_capture_anchor_now()
		user_interacted.emit()


func set_user_avatar(texture: Texture2D) -> void:
	_user_avatar = texture
	for bubble: MessageBubble in _nodes.values():
		bubble.set_user_avatar(texture)


func set_agent_avatar(texture: Texture2D) -> void:
	_agent_avatar = texture
	for bubble: MessageBubble in _nodes.values():
		bubble.set_agent_avatar(texture)


func set_ui_style(style: UiStyleController) -> void:
	_disconnect_sources()
	_ui_style = style
	_connect_sources()
	for bubble: MessageBubble in _nodes.values():
		bubble.set_ui_style(style)
	_on_style_or_prefs_changed()


func set_preferences(prefs: ClientPreferences) -> void:
	_disconnect_sources()
	_prefs = prefs
	_connect_sources()
	_on_style_or_prefs_changed()


func set_messages(messages: Array[Dictionary]) -> void:
	_capture_anchor_now()
	var should_follow := _layout_follow()
	var anchor := _layout_anchor()
	var anchor_index := int(_indices.get(str(anchor.get(ANCHOR_ID, "")), -1))
	_messages = messages.duplicate()
	_sync_time_markers()
	_rebuild_indices()
	_prune_missing()
	if _messages.is_empty():
		_stable_anchor = {}
		_is_stable_follow = true
		_is_stable_ready = true
		_is_older_armed = false
		_last_tail_id = ""
		_layout({}, true)
		return
	var next_tail := str(_messages.back().get(ANCHOR_ID, ""))
	var appended_new := not _last_tail_id.is_empty() and next_tail != _last_tail_id and _indices.has(_last_tail_id)
	_last_tail_id = next_tail
	if appended_new and _should_auto_scroll_new_reply():
		should_follow = true
		_is_stable_follow = true
		anchor = {}
	anchor = _resolve_anchor(anchor, anchor_index)
	_is_older_armed = false
	_layout(anchor, should_follow)


func set_older_state(state: OlderState) -> void:
	_older_state = state
	if state != OlderState.LOADING:
		_is_older_armed = false


func scroll_to_message(id: String) -> bool:
	if not _indices.has(id):
		return false
	_stable_anchor = {ANCHOR_ID: id, ANCHOR_OFFSET: 0.0}
	_is_stable_follow = false
	_is_stable_ready = true
	_layout({ANCHOR_ID: id, ANCHOR_OFFSET: 0.0}, false)
	_notify_at_latest()
	return true


func scroll_to_latest() -> void:
	_stable_anchor = {}
	_is_stable_follow = true
	_is_stable_ready = true
	_layout({}, true)
	_notify_at_latest()


func get_visible_ids() -> Array[String]:
	return _visible.duplicate()


func has_message(id: String) -> bool:
	return _indices.has(id)


func is_empty() -> bool:
	return _messages.is_empty()


## 会话只在 status/code 变化时传入新行。失败提示换行或按钮显隐由原有测高回调处理。
func update_delivery(message: Dictionary) -> bool:
	var id := str(message.get(ANCHOR_ID, ""))
	var index: int = _indices.get(id, -1)
	if index < 0:
		return false
	# 屏外行沿用当前偏移，重新进入渲染窗口时由 _create_bubble 触发测量。
	_messages[index] = message
	if _nodes.has(id):
		_capture_anchor_now()
		_nodes[id].update_delivery(message)
	return true


func is_at_latest() -> bool:
	if _messages.is_empty() or size.y <= 0.0:
		return true
	var bottom := maxf(0.0, _total - size.y)
	if _is_restore_pending:
		return _is_pending_at_latest(bottom)
	if _is_measure_queued and _is_stable_ready and _is_stable_follow:
		return true
	return float(scroll_vertical) >= bottom - LATEST_TOLERANCE


func set_audio_state(id: String, state: Dictionary) -> void:
	if _nodes.has(id):
		_capture_anchor_now()
		_nodes[id].set_audio_state(state)


func set_user_audio_state(id: String, state: Dictionary) -> void:
	if _nodes.has(id):
		_capture_anchor_now()
		_nodes[id].set_user_audio_state(state)


func set_image_state(id: String, state: Dictionary) -> void:
	if _nodes.has(id):
		_capture_anchor_now()
		_nodes[id].set_image_state(state)


func _on_prefs_changed(keys: Array[String]) -> void:
	for key in TRACKED_PREFERENCE_KEYS:
		if keys.has(key):
			_on_style_or_prefs_changed()
			return


func _on_style_or_prefs_changed() -> void:
	if not is_node_ready() or _messages.is_empty():
		return
	_heights.clear()
	_sync_time_markers()
	_layout(_layout_anchor(), _layout_follow())


func _on_v_scroll_bar_value_changed(_value: float) -> void:
	if _is_laying or _is_restore_pending or _is_programmatic_scroll:
		return
	_capture_stable_now()
	_measure_passes = 0
	_render()
	_notify_at_latest()
	_request_older()


func _should_auto_scroll_new_reply() -> bool:
	return (
		_prefs != null
		and str(_prefs.get_value("history_new_reply_behavior")) == ClientPreferences.HISTORY_NEW_REPLY_SCROLL
	)


func _bubble_spacing(is_system_message: bool) -> float:
	if is_system_message:
		return SYSTEM_SPACING
	var density := _ui_style.get_chat_density() if _ui_style != null else ClientPreferences.CHAT_DENSITY_STANDARD
	match density:
		ClientPreferences.CHAT_DENSITY_COMPACT:
			return COMPACT_SPACING
		ClientPreferences.CHAT_DENSITY_SPACIOUS:
			return SPACIOUS_SPACING
		_:
			return STANDARD_SPACING


func _sync_time_markers() -> void:
	var gap := ChatTimeFormatter.GAP_SECONDS
	var time_format: ChatTimeFormatter.TimestampFormat = ChatTimeFormatter.TimestampFormat.ABSOLUTE
	if _prefs != null:
		gap = float(_prefs.get_value("time_group_minutes")) * ChatTimeFormatter.SECONDS_PER_MINUTE
		if str(_prefs.get_value("timestamp_format")) == ClientPreferences.TIMESTAMP_RELATIVE:
			time_format = ChatTimeFormatter.TimestampFormat.RELATIVE
	var next_markers := ChatTimeFormatter.build_markers(_messages, gap, time_format)
	for id in _heights.keys():
		if _time_markers.get(id, "") != next_markers.get(id, ""):
			_heights.erase(id)
	_time_markers = next_markers


func _rebuild_indices() -> void:
	_indices.clear()
	for index in _messages.size():
		_indices[str(_messages[index].get(ANCHOR_ID, ""))] = index


func _prune_missing() -> void:
	for id in _nodes.keys():
		if not _indices.has(id):
			_remove(id)
	for id in _heights.keys():
		if not _indices.has(id):
			_heights.erase(id)


func _resolve_anchor(anchor: Dictionary, anchor_index: int) -> Dictionary:
	if anchor.is_empty() or _indices.has(str(anchor.get(ANCHOR_ID, ""))):
		return anchor
	var replacement: Dictionary = _messages[clampi(anchor_index, 0, _messages.size() - 1)]
	var id := str(replacement.get(ANCHOR_ID, ""))
	var spacing := _bubble_spacing(str(replacement.get("role", "")) == "system")
	var maximum := maxf(0.0, _heights.get(id, DEFAULT_ROW_HEIGHT) - spacing)
	return {ANCHOR_ID: id, ANCHOR_OFFSET: clampf(float(anchor.get(ANCHOR_OFFSET, 0.0)), 0.0, maximum)}


func _request_older() -> void:
	if not _can_request_older():
		return
	_is_older_armed = true
	older_history_requested.emit()


func _can_request_older() -> bool:
	if _is_older_armed or _older_state in [OlderState.LOADING, OlderState.EXHAUSTED] or _messages.is_empty():
		return false
	return float(scroll_vertical) <= size.y * OLDER_REQUEST_VIEWPORT_RATIO


func _capture_anchor_now() -> void:
	if _is_laying or _is_restore_pending or _is_programmatic_scroll:
		return
	_capture_stable_now()


func _current_anchor() -> Dictionary:
	if _messages.is_empty() or _offsets.is_empty():
		return {}
	var index := _index_at_position(float(scroll_vertical))
	return {
		ANCHOR_ID: str(_messages[index].get(ANCHOR_ID, "")),
		ANCHOR_OFFSET: float(scroll_vertical) - _offsets[index],
	}


func _capture_stable_now() -> void:
	var anchor := _current_anchor()
	if anchor.is_empty():
		_stable_anchor = {}
		_is_stable_follow = true
		_is_stable_ready = true
		return
	_stable_anchor = anchor
	_is_stable_follow = float(scroll_vertical) >= _total - size.y - LATEST_TOLERANCE
	_is_stable_ready = true


func _layout_anchor() -> Dictionary:
	if _is_stable_ready:
		if _stable_anchor.is_empty():
			return {}
		if _indices.has(str(_stable_anchor.get(ANCHOR_ID, ""))):
			return _stable_anchor.duplicate(true)
	return _current_anchor()


func _write_scroll(value: int) -> void:
	_is_programmatic_scroll = true
	scroll_vertical = value
	_is_programmatic_scroll = false


func _layout_follow() -> bool:
	return _is_stable_follow if _is_stable_ready else is_at_latest()


func _is_pending_at_latest(bottom: float) -> bool:
	if _is_pending_follow:
		return true
	var id := str(_pending_anchor.get(ANCHOR_ID, ""))
	if not _indices.has(id):
		return false
	var index := int(_indices[id])
	if index < 0 or index >= _offsets.size():
		return false
	var target := _offsets[index] + float(_pending_anchor.get(ANCHOR_OFFSET, 0.0))
	return target >= bottom - LATEST_TOLERANCE


func _notify_at_latest() -> void:
	var is_latest := is_at_latest()
	if is_latest == _was_at_latest:
		return
	_was_at_latest = is_latest
	at_latest_changed.emit(is_latest)


func _on_gui_input(event: InputEvent) -> void:
	var is_pressed: bool = (
		(event is InputEventMouseButton and event.pressed)
		or event is InputEventPanGesture
		or (event is InputEventKey and event.pressed)
	)
	if is_pressed:
		_is_restore_pending = false
		_measure_passes = 0
		_capture_anchor_now()
		user_interacted.emit()


func _on_resized() -> void:
	var should_follow := _is_stable_follow if _is_stable_ready else is_at_latest()
	var anchor := _layout_anchor()
	if absf(_width - size.x) > GEOMETRY_EPSILON:
		_heights.clear()
		_width = size.x
	_layout(anchor, should_follow)


func _queue_measure() -> void:
	if not is_inside_tree() or _is_measure_queued or _measure_passes >= MAX_MEASURE_PASSES:
		return
	_is_measure_queued = true
	_measure_heights.call_deferred()


func _measure_heights() -> void:
	_is_measure_queued = false
	if _is_laying:
		_queue_measure()
		return
	if not is_inside_tree() or _messages.is_empty() or _measure_passes >= MAX_MEASURE_PASSES:
		return
	_measure_passes += 1
	# 测量期间的临时滚动值不能覆盖稳定阅读位置。
	var should_follow := _layout_follow()
	var anchor := _layout_anchor()
	var has_changed := _collect_bubble_heights()
	if has_changed:
		_layout(anchor, should_follow, false)
	elif should_follow and not _is_restore_pending:
		var bottom := maxi(0, roundi(_total - size.y))
		if absf(float(scroll_vertical) - float(bottom)) > GEOMETRY_EPSILON:
			_write_scroll(bottom)
			_notify_at_latest()


func _collect_bubble_heights() -> bool:
	var has_changed := false
	for id in _nodes:
		if not _indices.has(id):
			continue
		var is_system_message := _nodes[id].is_system_message()
		var minimum_height := MIN_SYSTEM_HEIGHT if is_system_message else MIN_MESSAGE_HEIGHT
		var spacing := _bubble_spacing(is_system_message)
		var height: float = maxf(minimum_height, _nodes[id].get_combined_minimum_size().y) + spacing
		if absf(float(_heights.get(id, DEFAULT_ROW_HEIGHT)) - height) > GEOMETRY_EPSILON:
			_heights[id] = height
			has_changed = true
	return has_changed


func _on_bubble_minimum_size_changed(id: String) -> void:
	if _nodes.has(id):
		if not _is_restore_pending:
			_measure_passes = 0
		_queue_measure()


func _layout(anchor: Dictionary, should_follow: bool, is_new_request: bool = true) -> void:
	if not is_inside_tree():
		return
	if is_new_request:
		_measure_passes = 0
	_is_laying = true
	_pending_anchor = anchor.duplicate()
	_is_pending_follow = should_follow
	_is_restore_pending = true
	_offsets.clear()
	_total = 0.0
	for message in _messages:
		_offsets.append(_total)
		_total += float(_heights.get(str(message.get(ANCHOR_ID, "")), DEFAULT_ROW_HEIGHT))
	_canvas.custom_minimum_size = Vector2(0, _total)
	_canvas.size = Vector2(size.x, _total)
	_sync_scrollbar_range()
	_apply_target_scroll(anchor, should_follow)
	_is_laying = false
	_render()
	_queue_measure()
	_notify_at_latest()
	if not _is_restore_queued:
		_is_restore_queued = true
		_defer_scroll_restore.call_deferred()


func _sync_scrollbar_range() -> void:
	var bar := get_v_scroll_bar()
	bar.max_value = maxf(_total, size.y)
	bar.page = size.y


func _apply_target_scroll(anchor: Dictionary, should_follow: bool) -> void:
	if should_follow:
		_write_scroll(maxi(0, roundi(_total - size.y)))
	else:
		var id := str(anchor.get(ANCHOR_ID, ""))
		if _indices.has(id):
			_write_scroll(roundi(_offsets[_indices[id]] + float(anchor.get(ANCHOR_OFFSET, 0.0))))


func _defer_scroll_restore() -> void:
	_finish_scroll_restore.call_deferred()


func _finish_scroll_restore() -> void:
	_is_restore_queued = false
	if not _is_restore_pending or not is_inside_tree():
		return
	if _messages.is_empty():
		_is_restore_pending = false
		return
	if _is_measure_queued:
		_measure_heights()
		if not _is_restore_queued:
			_is_restore_queued = true
			_finish_scroll_restore.call_deferred()
		return
	_is_laying = true
	_sync_scrollbar_range()
	_apply_target_scroll(_pending_anchor, _is_pending_follow)
	_is_restore_pending = false
	_is_laying = false
	_render()
	_capture_stable_now()
	_notify_at_latest()


func _render() -> void:
	var wanted: Dictionary[String, bool] = {}
	var visible_ids: Array[String] = []
	if not _messages.is_empty():
		var first := maxi(0, _index_at_position(float(scroll_vertical)) - OVERSCAN_ROWS)
		var last := mini(_messages.size() - 1, _index_at_position(float(scroll_vertical) + size.y) + OVERSCAN_ROWS)
		for index in range(first, last + 1):
			var message: Dictionary = _messages[index]
			var id := str(message.get(ANCHOR_ID, ""))
			wanted[id] = true
			_ensure_bubble(id, message)
			var spacing := _bubble_spacing(str(message.get("role", "")) == "system")
			var height := float(_heights.get(id, DEFAULT_ROW_HEIGHT)) - spacing
			_nodes[id].position = Vector2(0, _offsets[index])
			_nodes[id].size = Vector2(_get_bubble_width(), height)
			if _offsets[index] + height > scroll_vertical and _offsets[index] < scroll_vertical + size.y:
				visible_ids.append(id)
	_prune_unwanted(wanted)
	if visible_ids != _visible:
		_visible = visible_ids
		visible_messages_changed.emit(get_visible_ids())


func _ensure_bubble(id: String, message: Dictionary) -> void:
	if not _nodes.has(id):
		_create_bubble(id, message)
	else:
		_nodes[id].update_message(message)
	_nodes[id].set_time_marker(_time_markers.get(id, ""))


func _prune_unwanted(wanted: Dictionary[String, bool]) -> void:
	for id in _nodes.keys():
		if not wanted.has(id):
			_remove(id)


func _remove(id: String) -> void:
	var node: MessageBubble = _nodes[id]
	_canvas.remove_child(node)
	node.queue_free()
	_nodes.erase(id)


func _index_at_position(position_y: float) -> int:
	var low := 0
	var high := _offsets.size() - 1
	while low < high:
		var middle := (low + high + 1) >> 1
		if _offsets[middle] <= position_y:
			low = middle
		else:
			high = middle - 1
	return low


func _create_bubble(id: String, message: Dictionary) -> void:
	var bubble := BUBBLE_SCENE.instantiate() as MessageBubble
	if _ui_style != null:
		bubble.set_ui_style(_ui_style)
	bubble.set_user_avatar(_user_avatar)
	bubble.set_agent_avatar(_agent_avatar)
	_canvas.add_child(bubble)
	bubble.configure(message)
	bubble.audio_action_requested.connect(func(action: String) -> void: audio_action_requested.emit(id, action))
	bubble.avatar_edit_requested.connect(avatar_edit_requested.emit)
	bubble.image_action_requested.connect(func(action: String) -> void: image_action_requested.emit(id, action))
	bubble.delivery_action_requested.connect(func(action: String) -> void: delivery_action_requested.emit(id, action))
	_nodes[id] = bubble
	bubble.minimum_size_changed.connect(_on_bubble_minimum_size_changed.bind(id))
	_queue_measure()


func _connect_sources() -> void:
	if _ui_style != null and not _ui_style.style_changed.is_connected(_on_style_or_prefs_changed):
		_ui_style.style_changed.connect(_on_style_or_prefs_changed)
	if _prefs != null and not _prefs.values_changed.is_connected(_on_prefs_changed):
		_prefs.values_changed.connect(_on_prefs_changed)


func _disconnect_sources() -> void:
	if _ui_style != null and _ui_style.style_changed.is_connected(_on_style_or_prefs_changed):
		_ui_style.style_changed.disconnect(_on_style_or_prefs_changed)
	if _prefs != null and _prefs.values_changed.is_connected(_on_prefs_changed):
		_prefs.values_changed.disconnect(_on_prefs_changed)


func _get_bubble_width() -> float:
	var bar := get_v_scroll_bar()
	var scrollbar_width := bar.get_combined_minimum_size().x if bar.visible else 0.0
	return maxf(1.0, size.x - scrollbar_width)
