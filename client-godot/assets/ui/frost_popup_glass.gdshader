shader_type canvas_item;
render_mode unshaded;

uniform sampler2D screen_texture : hint_screen_texture, repeat_disable, filter_linear_mipmap;
uniform vec4 tint : source_color = vec4(0.95, 0.98, 1.0, 0.86);
// 模糊强度以屏幕纹理的 mip 级别计量，并非像素半径。
uniform float blur_mip : hint_range(0.0, 8.0) = 4.0;

void fragment() {
	vec3 blur = textureLod(screen_texture, SCREEN_UV, blur_mip).rgb;
	vec3 mixed = mix(blur, tint.rgb, tint.a);
	// 保留 Shade 的颜色透明度与调制透明度；当前 Shade.color.a 为 1。
	COLOR = vec4(mixed, COLOR.a);
}
