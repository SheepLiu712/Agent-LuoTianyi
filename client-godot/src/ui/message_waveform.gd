extends Control
## 消息语音波形：按归一化振幅绘制竖条，并用颜色区分已播与未播部分。

const Tokens = preload("res://src/ui/design_tokens.gd")
const MAX_BARS := 24
const BAR_WIDTH := 2.0
const MIN_BAR_HEIGHT := 2.0

@export var played_color: Color = Tokens.WAVE_BAR_ACTIVE:
	set(value):
		played_color = value
		queue_redraw()
@export var remaining_color: Color = Tokens.WAVE_BAR_INACTIVE:
	set(value):
		remaining_color = value
		queue_redraw()

var values: PackedFloat32Array = PackedFloat32Array():
	set(value):
		values = value
		queue_redraw()
var progress: float = 0.0:
	set(value):
		progress = clampf(value, 0.0, 1.0) if is_finite(value) else 0.0
		queue_redraw()


func _ready() -> void:
	resized.connect(queue_redraw)
	queue_redraw()


func _draw() -> void:
	var count := get_bar_count()
	if count <= 0 or size.x <= 0.0 or size.y <= 0.0:
		return
	var slot_width := size.x / float(count)
	for index in count:
		var amplitude := clampf(values[index], 0.0, 1.0) if is_finite(values[index]) else 0.0
		var bar_height := maxf(MIN_BAR_HEIGHT, amplitude * size.y)
		var x := slot_width * float(index) + (slot_width - BAR_WIDTH) * 0.5
		var y := (size.y - bar_height) * 0.5
		draw_rect(Rect2(x, y, BAR_WIDTH, bar_height), get_bar_color(index, count))


func get_bar_count() -> int:
	return mini(values.size(), MAX_BARS)


func get_bar_color(index: int, count: int) -> Color:
	return played_color if count > 0 and float(index) / float(count) < progress else remaining_color
