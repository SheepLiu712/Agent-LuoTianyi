shader_type canvas_item;

// 需要正方形控件，否则 UV 圆形遮罩会被拉伸成椭圆。
// 圆外透明，圆内以底色与头像像素按纹理 alpha 混合。
uniform vec4 backdrop_color : source_color = vec4(0.91, 0.97, 1.0, 1.0);
uniform float mask_inset = 0.47;
uniform float mask_feather = 0.03;

void fragment() {
	vec4 p = texture(TEXTURE, UV);
	float a = 1.0 - smoothstep(mask_inset, mask_inset + mask_feather, length(UV - vec2(0.5)));
	COLOR = vec4(mix(backdrop_color.rgb, p.rgb, p.a), a * mix(backdrop_color.a, 1.0, p.a));
}
