shader_type canvas_item;

// 可选的控件逻辑尺寸；未传入时直接使用顶点阶段保存的局部坐标。
uniform vec2 rect_size = vec2(0.0);
uniform float cell_px : hint_range(1.0, 64.0) = 12.0;
uniform vec4 light_color : source_color = vec4(0.969, 0.980, 0.988, 1.0);
uniform vec4 dim_color : source_color = vec4(0.929, 0.953, 0.969, 1.0);
varying vec2 local_position;

void vertex() {
	local_position = VERTEX;
}

void fragment() {
	// 图案随控件一起移动，不依赖滚动时变化的视口坐标。
	vec2 point = local_position;
	if (rect_size.x > 0.0 && rect_size.y > 0.0) {
		point = UV * rect_size;
	}
	vec2 cell = floor(point / cell_px);
	float checker = mod(cell.x + cell.y, 2.0);
	COLOR = mix(light_color, dim_color, checker);
}
