extends RefCounted
## 主工作区和离线预览共享的角色分栏比例、持久化键及 SplitContainer 偏移换算。

## 0 表示自动取景。手动拖动后才按可用宽度的比例恢复。
const DEFAULT_SPLIT_RATIO := 0.0
const AVATAR_ASPECT := 3.0 / 4.0
const MIN_SPLIT_RATIO := 0.3
const MAX_SPLIT_RATIO := 0.6
const LAYOUT_SECTION := "layout"
const RATIO_KEY := "ratio"
const COMPOSER_HEIGHT_KEY := "composer_height"
const MIN_STRETCH_RATIO_SUM := 0.001


static func normalize_ratio(value: Variant) -> float:
	if (value is float or value is int) and is_finite(float(value)) and float(value) > 0.0:
		return clampf(float(value), MIN_SPLIT_RATIO, MAX_SPLIT_RATIO)
	return DEFAULT_SPLIT_RATIO


static func get_composer_height_key(scope_key: String) -> String:
	return COMPOSER_HEIGHT_KEY if scope_key.is_empty() else COMPOSER_HEIGHT_KEY + "." + scope_key


static func get_avatar_ratio(split: HSplitContainer, avatar: Control) -> float:
	return normalize_ratio(avatar.size.x / maxf(split.size.x, 1.0))


static func apply_ratio(split: HSplitContainer, avatar: Control, chat: Control, ratio: float) -> void:
	if split.size.x <= 1.0 or split.get_child_count() != 2:
		return
	var first := split.get_child(0) as Control
	var second := chat if first == avatar else avatar
	var available := maxf(0.0, split.size.x - float(split.get_theme_constant("separation")))
	var first_min := first.get_combined_minimum_size().x
	var max_first := maxf(first_min, available - second.get_combined_minimum_size().x)
	var avatar_width := floorf(split.size.y * AVATAR_ASPECT)
	if ratio != DEFAULT_SPLIT_RATIO:
		avatar_width = split.size.x * normalize_ratio(ratio)
	var target_width := avatar_width if first == avatar else available - avatar_width
	target_width = clampf(target_width, first_min, max_first)
	# Godot 4.7.1 的偏移原点由伸展标志决定，角色在右时不能把绝对宽度直接写入 split_offset。
	split.split_offset = roundi(target_width - _get_offset_origin(available, first, second))


static func _get_offset_origin(available: float, first: Control, second: Control) -> float:
	if not (first.size_flags_horizontal & Control.SIZE_EXPAND):
		return 0.0
	if not (second.size_flags_horizontal & Control.SIZE_EXPAND):
		return available
	var total_stretch := first.size_flags_stretch_ratio + second.size_flags_stretch_ratio
	return available * first.size_flags_stretch_ratio / maxf(total_stretch, MIN_STRETCH_RATIO_SUM)
