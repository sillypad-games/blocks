shader_type spatial;

uniform vec4 albedo_color : source_color = vec4(0.5, 0.5, 0.5, 1.0);
uniform vec4 tint_color : source_color = vec4(1.0, 1.0, 1.0, 1.0);
uniform float roughness : hint_range(0.0, 1.0) = 0.8;
uniform float metallic : hint_range(0.0, 1.0) = 0.0;
uniform float surface_noise_scale = 3.0;
uniform float surface_noise_strength = 0.0;

void fragment() {
	ALBEDO = albedo_color.rgb * tint_color.rgb;
	ROUGHNESS = roughness;
	METALLIC = metallic;
}
