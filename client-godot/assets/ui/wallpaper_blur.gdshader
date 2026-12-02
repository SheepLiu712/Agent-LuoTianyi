shader_type canvas_item;

uniform float blur_radius : hint_range(0.0, 20.0) = 6.0;
uniform vec4 mask_color : source_color = vec4(1.0, 1.0, 1.0, 0.35);
uniform float brightness : hint_range(0.2, 1.2) = 1.0;

void fragment() {
	vec2 px = TEXTURE_PIXEL_SIZE * blur_radius;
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
	vec3 mixed = mix(lit, mask_color.rgb, clamp(mask_color.a, 0.0, 1.0));
	COLOR = vec4(mixed, c.a);
}
