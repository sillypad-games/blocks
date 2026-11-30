class_name Block
extends Resource
## Core building block primitive.
##
## Every game world object is composed of Blocks. A Block carries its own
## identity, collision geometry, interaction rules, visual description,
## metadata, and links to other blocks. The framework validates, builds,
## registers, and exports blocks automatically.
##
## Use as a Resource so blocks can be saved to .tres, loaded from disk,
## and inspected in the Godot editor.

# =========================================================================
# Identity
# =========================================================================

## Unique identifier (auto-generated if empty on registration).
@export var block_id: String = ""

## Human-readable name.
@export var block_name: String = ""

## Category — what kind of object this block represents.
## Use BlockCategories constants: TERRAIN, PROP, STRUCTURE, CREATURE, EFFECT, TRIGGER_CAT.
@export var category: int = BlockCategories.PROP

## Optional tags for filtering and search.
@export var tags: PackedStringArray = PackedStringArray()

# =========================================================================
# Collision
# =========================================================================

## Shape type for physics collision.
## Use BlockCategories constants: SHAPE_BOX, SHAPE_CYLINDER, SHAPE_CAPSULE, SHAPE_NONE.
@export var collision_shape: int = BlockCategories.SHAPE_BOX

## Dimensions of the collision shape.
## BOX/RAMP: Vector3(width, height, depth).
## CYLINDER/CAPSULE: Vector3(radius, height, 0) — z unused.
@export var collision_size: Vector3 = Vector3(1.0, 1.0, 1.0)

## Offset of collision center relative to block origin.
@export var collision_offset: Vector3 = Vector3.ZERO

## Which collision layer this block lives on (1-32).
## Configured via BlockLayers.register() by the host game (default: WORLD = 1).
@export var collision_layer: int = BlockLayers.DEFAULT_WORLD

## Additional layers this block should detect (empty = static, doesn't detect).
@export var collision_mask_layers: Array[int] = []

# =========================================================================
# Interaction
# =========================================================================

## How entities interact with this block.
## Use BlockCategories constants: INTERACT_SOLID, INTERACT_WALKABLE, etc.
@export var interaction: int = BlockCategories.INTERACT_SOLID

## Trigger radius (only meaningful when interaction is INTERACT_TRIGGER).
@export var trigger_radius: float = 0.0

## Whether to include in server-side collision export.
@export var server_collidable: bool = true

# =========================================================================
# Visual
# =========================================================================

## 0 = primitive mesh (derived from collision_shape), 1 = custom scene, 2 = GLB model.
@export var mesh_type: int = 0

## Primitive mesh dimensions (if Vector3.ZERO, uses collision_size).
@export var mesh_size: Vector3 = Vector3.ZERO

## Material palette key (looked up via BlockMaterials).
@export var material_id: String = "default"

## Optional shader resource path.
@export var shader_path: String = ""

## Optional custom scene path (when mesh_type == 1).
@export var scene_path: String = ""

## Whether this block casts shadows.
@export var cast_shadow: bool = false

## Per-element color tint multiplied against palette material color.
## White (1,1,1,1) = no tint (default). Parsed from visual.color in JSON.
@export var color_tint: Color = Color.WHITE

## Per-element shader parameter overrides (roughness, metallic, surface_noise_scale, surface_noise_strength).
## Empty dict = use palette defaults. Keys are shader uniform names.
@export var material_params: Dictionary = {}

## Procedural material type. Empty string = use standard palette pipeline.
## Parsed from visual.material_type in JSON.
## Valid values: "bark", "stone", "moss", "water", "wood"
@export var material_type_id: String = ""

## Multi-material slot definitions. Empty = single material from material_id.
## Each dict: { "palette_key": String, "params": Dictionary (optional) }
## When non-empty, block is excluded from BlockMeshMerger batching.
@export var materials_list: Array = []

## Noise vertex displacement strength (0 = disabled). Applied post-merge to visual mesh only.
@export var noise_strength: float = 0.0

## Noise frequency scale (lower = smoother, higher = rougher). Applied post-merge.
@export var noise_scale: float = 3.0

## Light configuration from JSON "light" section. Empty = no light.
## Keys: type (String: "omni"|"spot"), color (Color), energy (float),
##        range (float), group (String), shadow (bool), spot_angle (float).
@export var light_config: Dictionary = {}

## Per-block audio material override. When non-empty, impact sounds use this
## instead of the visual material_id. Parsed from "audio.material" in JSON.
## Valid values: "wood", "metal", "stone", "glass", "organic" (or any palette key).
@export var audio_material: String = ""

# =========================================================================
# Placement (instance-specific)
# =========================================================================

## World position.
@export var position: Vector3 = Vector3.ZERO

## Y-axis rotation in radians.
@export var rotation_y: float = 0.0

## X / Z axis rotation in radians — full per-element tilt. 0 = upright.
## Kept as separate fields so all existing Y-only callers stay unaffected.
@export var rotation_x: float = 0.0
@export var rotation_z: float = 0.0

## Uniform scale factor.
@export var scale_factor: float = 1.0

# =========================================================================
# Metadata
# =========================================================================

## Who created this block.
## Use BlockCategories constants: CREATOR_HUMAN, CREATOR_AI, CREATOR_SYSTEM.
@export var creator: int = BlockCategories.CREATOR_SYSTEM

## Schema version for forward compatibility.
@export var version: int = 1

## Creation timestamp (Unix seconds, 0 = unset).
@export var created_at: int = 0

## Game-defined per-block parameters parsed from JSON "properties.params"
## (e.g. rider_speed, spring_k, heat_rate). Overridable via "params.<key>".
@export var params: Dictionary = {}

# =========================================================================
# Links (parent/child hierarchy for compound objects)
# =========================================================================

## Parent block ID (empty = root / standalone).
@export var parent_id: String = ""

## Child block IDs.
@export var child_ids: PackedStringArray = PackedStringArray()

# =========================================================================
# Runtime state (not exported — managed by BlockRegistry)
# =========================================================================

## Monotonic counter for unique ID generation (shared across all instances).
static var _id_counter: int = 0

## The Node3D instance built from this block (null until built).
var node: Node3D = null

## Whether this block is currently active in the world.
var active: bool = false

## Timestamps for lifecycle tracking.
var instantiated_at: int = 0
var destroyed_at: int = 0

## Mutable runtime state dictionary (e.g. "_blend_group", "skin_spec").
var state: Dictionary = {}

## Path to the .json file this was loaded from (empty if programmatic).
var source_file: String = ""

# =========================================================================
# Methods
# =========================================================================

## Generate a unique block ID if none is set.
##
## NOTE: Uses Time.get_ticks_msec() + a per-process counter, so the same JSON
## block gets a DIFFERENT id every time it's loaded — fine within a session,
## fatal for any sidecar / cache that stores block_ids and expects to find
## the same block on next launch. Prefer ensure_stable_id() for that case.
func ensure_id() -> void:
	if block_id.is_empty():
		_id_counter += 1
		block_id = "%s_%s_%d_%d" % [
			BlockCategories.category_name(category),
			block_name.to_snake_case() if not block_name.is_empty() else "unnamed",
			Time.get_ticks_msec(),
			_id_counter,
		]


## Generate a deterministic block ID from a stable seed. The same seed always
## produces the same id, so the id survives game restarts, world-compile bakes,
## and stale-cache reloads. Use this for JSON-loaded blocks where the Design
## Studio sidecar / cache loader needs to match by id across sessions.
##
## Seed must uniquely identify the block: typically `source_path:child_index:
## element_ref` for assembly children, `source_path:_root` for assembly roots.
## A short SHA1 prefix gives 48 bits of entropy — collision risk negligible
## within a single map.
func ensure_stable_id(stable_seed: String) -> void:
	if not block_id.is_empty():
		return
	if stable_seed.is_empty():
		ensure_id()
		return
	var name_part: String = block_name.to_snake_case() if not block_name.is_empty() else "unnamed"
	var seed_hash: String = stable_seed.sha1_text().substr(0, 12)
	block_id = "%s_%s_%s" % [
		BlockCategories.category_name(category),
		name_part,
		seed_hash,
	]


## Convert to server-side collision box dictionary.
## Format: {min_x, max_x, min_z, max_z, height, one_way?, bridge?}
## Returns empty dict if not server_collidable or no collision shape.
func to_collision_dict() -> Dictionary:
	if not server_collidable or collision_shape == BlockCategories.SHAPE_NONE:
		return {}

	var half_x: float
	var half_z: float
	var height: float

	# GC-56: the authored position is the shape's vertical CENTRE — every Godot
	# primitive the builder creates is centered on its node origin, and the
	# content was authored against that rendering. `height` is therefore the
	# position plus HALF the vertical extent. The old `+ full size.y` convention
	# inflated every exported box upward by half its height, which told the
	# server that players standing on rendered surfaces were metres inside solid
	# terrain (SV-28). Keep in lockstep with collision-math.ts localExtents.
	match collision_shape:
		BlockCategories.SHAPE_BOX, BlockCategories.SHAPE_RAMP:
			half_x = collision_size.x * scale_factor / 2.0
			half_z = collision_size.z * scale_factor / 2.0
			height = position.y + collision_offset.y + collision_size.y * scale_factor / 2.0
		BlockCategories.SHAPE_CYLINDER, BlockCategories.SHAPE_CAPSULE, BlockCategories.SHAPE_SPHERE:
			half_x = collision_size.x * scale_factor  # radius
			half_z = collision_size.x * scale_factor
			height = position.y + collision_offset.y + collision_size.y * scale_factor / 2.0
		BlockCategories.SHAPE_CONE, BlockCategories.SHAPE_ROCK:
			half_x = collision_size.x * scale_factor  # radius
			half_z = collision_size.x * scale_factor
			height = position.y + collision_offset.y + collision_size.y * scale_factor / 2.0
		BlockCategories.SHAPE_TORUS, BlockCategories.SHAPE_ARCH:
			half_x = collision_size.y * scale_factor  # outer_radius
			half_z = collision_size.y * scale_factor
			var ring_r := (collision_size.y - collision_size.x) * scale_factor
			height = position.y + collision_offset.y + ring_r
		_:
			return {}

	var cx := position.x + collision_offset.x
	var cz := position.z + collision_offset.z

	var result := {
		"min_x": cx - half_x,
		"max_x": cx + half_x,
		"min_z": cz - half_z,
		"max_z": cz + half_z,
		"height": height,
	}

	if interaction == BlockCategories.INTERACT_ONE_WAY:
		result["one_way"] = true
	if interaction == BlockCategories.INTERACT_BRIDGE:
		result["bridge"] = true

	return result


## Clone this block with a new auto-generated ID.
func duplicate_block() -> Block:
	var b := duplicate(true) as Block
	b.block_id = ""
	b.ensure_id()
	b.node = null
	b.active = false
	b.instantiated_at = 0
	b.destroyed_at = 0
	b.state = {}
	b.params = params.duplicate(true)
	b.color_tint = color_tint
	b.material_params = material_params.duplicate()
	b.material_type_id = material_type_id
	b.materials_list = materials_list.duplicate()
	b.light_config = light_config.duplicate()
	b.audio_material = audio_material
	return b


## Add a child link (by block_id).
func add_child_link(child_block_id: String) -> void:
	if child_block_id not in child_ids:
		child_ids.append(child_block_id)


## Remove a child link.
func remove_child_link(child_block_id: String) -> void:
	var idx := -1
	for i in range(child_ids.size()):
		if child_ids[i] == child_block_id:
			idx = i
			break
	if idx >= 0:
		child_ids.remove_at(idx)


## Check if this block carries a given tag.
func has_tag(tag: String) -> bool:
	return tags.has(tag)


## Check if this block has a parent.
func has_parent() -> bool:
	return not parent_id.is_empty()


## Check if this block has children.
func has_children() -> bool:
	return not child_ids.is_empty()


## Human-readable summary for debugging.
func summary() -> String:
	var extras := ""
	if not light_config.is_empty():
		extras += " light=%s" % light_config.get("group", "omni")
	if not state.is_empty():
		extras += " state=%s" % str(state.keys())
	if not params.is_empty():
		extras += " params=%s" % str(params.keys())
	return "[Block '%s' id=%s cat=%s shape=%s interact=%s pos=(%s)%s]" % [
		block_name, block_id,
		BlockCategories.category_name(category),
		BlockCategories.shape_name(collision_shape),
		BlockCategories.interaction_name(interaction),
		"%.1f, %.1f, %.1f" % [position.x, position.y, position.z],
		extras,
	]
