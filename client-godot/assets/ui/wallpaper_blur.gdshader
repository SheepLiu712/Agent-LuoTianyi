shader_type canvas_item;

// 范围与 client_preferences.gd 的 chat_wallpaper_blur 设置保持一致。
// 未传 rect_size 时单位为源纹理像素；传入有效控件尺寸后为控件逻辑像素。
uniform vec2 rect_size = vec2(0.0);
uniform float blur_radius : hint_range(0.0, 20.0) = 6.0;
uniform vec4 mask_color : source_color = vec4(1.0, 1.0, 1.0, 0.35);
uniform float brightness : hint_range(0.2, 1.2) = 1.0;

void fragment() {
	vec2 px = TEXTURE_PIXEL_SIZE * blur_radius;
	if (rect_size.x > 0.0 && rect_size.y > 0.0) {
		px = vec2(blur_radius) / rect_size;
	}
	vec4 c = texture(TEXTURE, UV) * 0.24;
	c += texture(TEXTURE, UV + vec2(px.x, 0.0)) * 0.11;
	c += texture(TEXTURE, UV - vec2(px.x, 0.0)) * 0.11;
	c += texture(TEXTURE, UV + vec2(0.0, px.y)) * 0.11;
	c += texture(TEXTURE, UV - vec2(0.0, px.y)) * 0.11;
	c += texture(TEXTURE, UV + vec2(px.x, px.y) * 0.707) * 0.08;
	c += texture(TEXTURE, UV + vec2(-px.x, px.y) * 0.707) * 0.08;
	c += texture(TEXTURE, UV + vec2(px.x, -px.y) * 0.707) * 0.08;
	c += texture(TEXTURE, UV + vec2(-px.x, -px.y) * 0.707) * 0.08;
	vec3 lit = c.rgb * brightness;
	// shader 侧限制外部材质输入的蒙版 alpha。
	vec3 mixed = mix(lit, mask_color.rgb, clamp(mask_color.a, 0.0, 1.0));
	// 保留原有采样 alpha；此材质沿用不使用节点 modulate 的行为。
	COLOR = vec4(mixed, c.a);
}
