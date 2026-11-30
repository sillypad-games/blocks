shader_type spatial;

uniform int material_type = 0;
uniform vec4 albedo_color : source_color = vec4(0.5, 0.5, 0.5, 1.0);
uniform vec4 tint_color : source_color = vec4(1.0, 1.0, 1.0, 1.0);
uniform float roughness : hint_range(0.0, 1.0) = 0.8;

void fragment() {
	ALBEDO = albedo_color.rgb * tint_color.rgb;
	ROUGHNESS = roughness;
}
