extends RefCounted
## Deterministic layout and shadow-gutter placement for embedded & floating modal dialogs.

const PREFERRED_SIZE := Vector2i(580, 240)
const MINIMUM_SIZE := Vector2i(360, 200)
const SAFE_MARGIN := 32
const DIALOG_GUTTER := 24
const FALLBACK_HOST_SIZE := Vector2i(800, 600)
const REFINE_FRAME_BUDGET := 4
const WIDTH_TOLERANCE := 2.0
const HEIGHT_SAFETY_CUSHION := 2
const REFINE_METHOD := &"refine_modal_height_async"


static func present(
	dialog: Window,
	panel: Control,
	content: Control = null,
	min_content_height: int = MINIMUM_SIZE.y,
	preferred_size: Vector2i = PREFERRED_SIZE
) -> void:
	if not is_instance_valid(dialog) or not is_instance_valid(panel):
		return
	_inset_panel(panel)
	var host_size := _host_size(dialog)
	var max_width := maxi(1, host_size.x - SAFE_MARGIN * 2)
	var max_height := maxi(1, host_size.y - SAFE_MARGIN * 2)
	var min_width := MINIMUM_SIZE.x + DIALOG_GUTTER * 2
	var min_height := min_content_height + DIALOG_GUTTER * 2
	dialog.min_size = Vector2i(mini(min_width, max_width), mini(min_height, max_height))
	var width := clampi(preferred_size.x + DIALOG_GUTTER * 2, mini(min_width, max_width), max_width)
	var height := clampi(preferred_size.y + DIALOG_GUTTER * 2, mini(min_height, max_height), max_height)
	dialog.show()
	dialog.size = Vector2i(width, height)
	_recenter(dialog)
	if is_instance_valid(content):
		content.reset_size()
	if dialog.has_method(REFINE_METHOD):
		dialog.call_deferred(REFINE_METHOD)


static func refine_height(
	dialog: Window, panel: Control, content: Control = null, min_content_height: int = MINIMUM_SIZE.y
) -> void:
	if not is_instance_valid(dialog) or not is_instance_valid(panel) or not dialog.visible:
		return
	_inset_panel(panel)
	var host_size := _host_size(dialog)
	var max_height := maxi(1, host_size.y - SAFE_MARGIN * 2)
	var needed := _compute_needed_height(panel, content)
	var min_height := min_content_height + DIALOG_GUTTER * 2
	var height := clampi(needed, mini(min_height, max_height), max_height)
	if dialog.size.y != height:
		dialog.size.y = height
		_recenter(dialog)


static func refine_after_layout_async(
	dialog: Window, panel: Control, content: Control, current: Callable, min_height: int = MINIMUM_SIZE.y
) -> void:
	if not _can_refine(dialog, panel, content, current):
		return
	for _pass in REFINE_FRAME_BUDGET:
		await dialog.get_tree().process_frame
		# 释放后的对象不能作为强类型参数传入辅助函数，必须先在当前栈检查。
		if not is_instance_valid(dialog) or not is_instance_valid(panel):
			return
		if content != null and not is_instance_valid(content):
			return
		if not _can_refine(dialog, panel, content, current):
			return
		var width := float(dialog.size.x - DIALOG_GUTTER * 2)
		if absf(panel.size.x - width) <= WIDTH_TOLERANCE and (content == null or content.size.x > 1.0):
			break
	if _can_refine(dialog, panel, content, current):
		refine_height(dialog, panel, content, min_height)


static func handle_cancel(dialog: Window, event: InputEvent, dismiss: Callable) -> void:
	if dialog.visible and event.is_action_pressed("ui_cancel"):
		dialog.get_viewport().set_input_as_handled()
		dismiss.call()


static func _compute_needed_height(panel: Control, content: Control) -> int:
	var panel_min := ceili(panel.get_combined_minimum_size().y)
	if not is_instance_valid(content):
		return panel_min + DIALOG_GUTTER * 2
	var scroll := content.get_parent() as ScrollContainer
	if scroll != null:
		scroll.scroll_vertical = 0
		# ScrollContainer omits child content height from its minimum size.
		# Include the content plus a rounding cushion to avoid a spurious scrollbar.
		return panel_min + ceili(content.get_combined_minimum_size().y) + DIALOG_GUTTER * 2 + HEIGHT_SAFETY_CUSHION
	return panel_min + DIALOG_GUTTER * 2


static func _inset_panel(panel: Control) -> void:
	panel.offset_left = DIALOG_GUTTER
	panel.offset_top = DIALOG_GUTTER
	panel.offset_right = -DIALOG_GUTTER
	panel.offset_bottom = -DIALOG_GUTTER


static func _resolve_host(dialog: Window) -> Window:
	var parent := dialog.get_parent()
	if parent == null:
		return null
	var host := parent.get_window()
	return host if host != dialog else null


static func _recenter(dialog: Window) -> void:
	var host := _resolve_host(dialog)
	if host == null:
		return
	var origin := Vector2i.ZERO if dialog.is_embedded() else host.position
	# Explicit float division and integer conversion preserve pixel truncation.
	dialog.position = origin + Vector2i(Vector2(host.size - dialog.size) / 2.0)


static func _host_size(dialog: Window) -> Vector2i:
	var host := _resolve_host(dialog)
	if host == null or host.size.x <= 0 or host.size.y <= 0:
		return FALLBACK_HOST_SIZE
	return host.size


static func _can_refine(dialog: Window, panel: Control, content: Control, current: Callable) -> bool:
	return (
		is_instance_valid(dialog)
		and is_instance_valid(panel)
		and (content == null or is_instance_valid(content))
		and dialog.is_inside_tree()
		and current.is_valid()
		and dialog.visible
		and bool(current.call())
	)
