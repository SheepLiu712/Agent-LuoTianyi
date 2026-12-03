// 默认值仅供编辑器预览；运行时由 theme_transition.gd 写入过渡参数。
shader_type canvas_item;

uniform vec2 origin = vec2(0.0, 0.0);
uniform vec2 viewport_size = vec2(1280.0, 800.0);
uniform float radius = 0.0;
uniform float feather = 1.5;
uniform float shrink_old = 0.0;

void fragment() {
	vec4 old_px = texture(TEXTURE, UV);
	vec2 px = UV * viewport_size;
	float dist = distance(px, origin);
	float edge = smoothstep(radius - feather, radius + feather, dist);
	float mask = mix(edge, 1.0 - edge, shrink_old);
	COLOR = vec4(old_px.rgb, old_px.a * mask);
}
