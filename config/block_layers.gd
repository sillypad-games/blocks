class_name BlockLayers
## Configurable collision layer registry for the Blocks library.
##
## Ships minimal generic defaults (WORLD=1, PLATFORM=2, WATER=7, TRIGGER=8) so
## addons/blocks runs with ZERO external game dependencies. A game registers its
## own layer names, bits, interaction defaults, and default trigger mask once at
## startup (e.g. from a game style autoload), identical to BlockMaterials.

const DEFAULT_WORLD := 1
const DEFAULT_PLATFORM := 2
const DEFAULT_WATER := 7
const DEFAULT_TRIGGER := 8

## Named layers (name -> 1-based Godot physics layer 1..32).
static var _layers: Dictionary = {
	"WORLD": DEFAULT_WORLD,
	"PLATFORM": DEFAULT_PLATFORM,
	"WATER": DEFAULT_WATER,
	"TRIGGER": DEFAULT_TRIGGER,
}

## Interaction type (BlockCategories.INTERACT_*) -> layer name.
static var _interaction_defaults: Dictionary = {
	0: "WORLD",     # INTERACT_SOLID
	1: "PLATFORM",  # INTERACT_WALKABLE
	2: "WORLD",     # INTERACT_CLIMBABLE (games override e.g. "TRUNK")
	3: "TRIGGER",   # INTERACT_TRIGGER
	4: "WORLD",     # INTERACT_DESTRUCTIBLE
	5: "WATER",     # INTERACT_WATER
	6: "PLATFORM",  # INTERACT_ONE_WAY
	7: "PLATFORM",  # INTERACT_BRIDGE (games override e.g. "BRIDGE")
}

## Default collision_mask bitmask for Area3D triggers that don't declare an explicit mask.
static var _default_trigger_mask: int = 1 << 4  # Layer 5 (typical player layer)


## Register game-specific collision layers at startup.
## Merges onto the generic defaults (game wins on conflicts).
static func register(layer_map: Dictionary, interaction_map: Dictionary = {},
		trigger_mask_bits: int = -1) -> void:
	for k: String in layer_map:
		_layers[k] = int(layer_map[k])
	for k in interaction_map:
		_interaction_defaults[int(k)] = String(interaction_map[k])
	if trigger_mask_bits >= 0:
		_default_trigger_mask = trigger_mask_bits


## Resolve a layer name (e.g. "WORLD", "TRUNK", "POCKET") to its 1-based layer number.
## Also accepts a stringified integer ("14"). Falls back to `fallback` if unknown.
static func resolve(layer_name: String, fallback: int = DEFAULT_WORLD) -> int:
	if _layers.has(layer_name):
		return int(_layers[layer_name])
	if layer_name.is_valid_int():
		var n := int(layer_name)
		if n >= 1 and n <= 32:
			return n
	return fallback


## Resolve the default 1-based layer number for an interaction type.
static func default_for_interaction(interaction_type: int) -> int:
	var lname: String = str(_interaction_defaults.get(interaction_type, "WORLD"))
	return resolve(lname, DEFAULT_WORLD)


## Convert a 1-based Godot collision layer (1..32) to its bitmask value.
static func to_bit(layer: int) -> int:
	return 1 << (layer - 1)


## Default collision_mask bitmask for triggers.
static func trigger_mask() -> int:
	return _default_trigger_mask
