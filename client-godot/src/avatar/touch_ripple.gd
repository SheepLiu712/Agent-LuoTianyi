extends Panel
## 一次性点击波纹；动画结束后释放自身。

const APP_THEME := preload("res://theme/app_theme.tres")

const THEME_VARIATION := &"TouchRippleRing"
const RIPPLE_Z_INDEX := 1000
const RIPPLE_SIZE := Vector2(120.0, 120.0)
const RIPPLE_CENTER_OFFSET := RIPPLE_SIZE * 0.5
const RIPPLE_START_SCALE := Vector2.ONE * 0.35
const RIPPLE_LIFETIME_SECONDS := 0.26


func _init() -> void:
	name = "TouchRipple"
	theme = APP_THEME
	theme_type_variation = THEME_VARIATION
	z_index = RIPPLE_Z_INDEX
	size = RIPPLE_SIZE
	pivot_offset = RIPPLE_CENTER_OFFSET
	scale = RIPPLE_START_SCALE
	mouse_filter = MOUSE_FILTER_IGNORE


func _ready() -> void:
	var tween := create_tween().set_parallel()
	tween.set_trans(Tween.TRANS_QUART).set_ease(Tween.EASE_OUT)
	tween.tween_property(self, "scale", Vector2.ONE, RIPPLE_LIFETIME_SECONDS)
	tween.tween_property(self, "modulate:a", 0.0, RIPPLE_LIFETIME_SECONDS)
	tween.finished.connect(queue_free)
