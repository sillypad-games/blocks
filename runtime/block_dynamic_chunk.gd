class_name BlockDynamicChunk
extends RigidBody3D
## Compound falling rigid building chunk spawned from a detached structural
## island produced by BlockStructuralSolver.
##
## Combines multiple detached blocks into a single RigidBody3D positioned at
## their center of mass, applies a physical gravity-overturning angular impulse
## around the fracture pivot edge, emits `impact_shattered` on heavy landing,
## and shrinks cleanly out after its lifetime expires.
##
## Zero game dependencies.

signal impact_shattered(chunk: BlockDynamicChunk, impact_pos: Vector3, impact_speed: float, blocks: Array)

const MAX_COLLISION_SHAPES := 16
const DEFAULT_SHATTER_SPEED := 5.8
const DEFAULT_MIN_SHATTER_BLOCKS := 3
const DEFAULT_LIFETIME := 9.0
const DEFAULT_SHRINK_WINDOW := 1.2
const SHATTER_GRACE_SEC := 0.16
## The fastest a blast may throw a piece, metres a second.
const MAX_BLAST_KICK := 11.0

## Lightweight material cache keyed by visual signature so tumbling chunks
## share StandardMaterial3D instances instead of allocating per block.
static var _mat_cache: Dictionary = {}

var _blocks: Array[Dictionary] = []
var _visual_root: Node3D = null
var _shatter_speed: float = DEFAULT_SHATTER_SPEED
var _min_shatter_blocks: int = DEFAULT_MIN_SHATTER_BLOCKS
var _lifetime: float = DEFAULT_LIFETIME
var _shrink_window: float = DEFAULT_SHRINK_WINDOW
var _age: float = 0.0
var _prev_speed: float = 0.0
var _has_shattered: bool = false
var _shape_count: int = 0


## Construct a ready-to-add BlockDynamicChunk from an island dictionary produced
## by BlockStructuralSolver (`{block_ids, blocks, center_of_mass, total_mass,
## pivot_point, tip_axis}`).
##
## Optional `config` keys:
##   "collision_layer": int (default 0 — non-blocking for player)
##   "collision_mask": int (default 1 — collides with world geometry)
##   "gravity_scale": float (default 0.92)
##   "linear_damp": float (default 0.25)
##   "angular_damp": float (default 0.35)
##   "shatter_speed": float (default 5.8 m/s)
##   "min_shatter_blocks": int (default 3)
##   "lifetime": float (default 9.0 s)
##   "shrink_window": float (default 1.2 s)
##   "cast_shadow": bool (default false)
##   "blast_origin": Vector3 and "blast_force": float (default 0, no shove): the blast
##       that freed the piece shoves it away, by force over the piece's mass, fading to
##       nothing at "blast_reach" metres (default 12). A light piece is thrown; a heavy
##       one only topples.
static func create_from_island(island: Dictionary, config: Dictionary = {}) -> BlockDynamicChunk:
	var chunk := BlockDynamicChunk.new()
	chunk.name = "DynamicChunk"

	var raw_blocks: Array = island.get("blocks", [])
	var com: Vector3 = island.get("center_of_mass", Vector3.ZERO)
	var total_mass: float = float(island.get("total_mass", 5.0))
	var pivot: Vector3 = island.get("pivot_point", com + Vector3.DOWN)
	var tip_axis: Vector3 = island.get("tip_axis", Vector3.RIGHT)

	chunk.position = com
	chunk.mass = clampf(total_mass, 1.5, 45.0)
	chunk.gravity_scale = float(config.get("gravity_scale", 0.92))
	chunk.linear_damp = float(config.get("linear_damp", 0.25))
	chunk.angular_damp = float(config.get("angular_damp", 0.35))
	chunk.contact_monitor = true
	chunk.max_contacts_reported = 2
	chunk.collision_layer = int(config.get("collision_layer", 0))
	chunk.collision_mask = int(config.get("collision_mask", 1))

	chunk._shatter_speed = maxf(float(config.get("shatter_speed", DEFAULT_SHATTER_SPEED)), 1.0)
	chunk._min_shatter_blocks = maxi(int(config.get("min_shatter_blocks", DEFAULT_MIN_SHATTER_BLOCKS)), 1)
	chunk._lifetime = maxf(float(config.get("lifetime", DEFAULT_LIFETIME)), 1.5)
	chunk._shrink_window = clampf(float(config.get("shrink_window", DEFAULT_SHRINK_WINDOW)), 0.2, chunk._lifetime * 0.5)

	var cast_shadow := bool(config.get("cast_shadow", false))
	var shadow_setting := GeometryInstance3D.SHADOW_CASTING_SETTING_ON if cast_shadow else GeometryInstance3D.SHADOW_CASTING_SETTING_OFF

	var vis_root := Node3D.new()
	vis_root.name = "VisualRoot"
	chunk.add_child(vis_root)
	chunk._visual_root = vis_root

	var local_boxes: Array[Dictionary] = []
	for item in raw_blocks:
		if not (item is Dictionary):
			continue
		var b: Dictionary = item as Dictionary
		chunk._blocks.append(b)
		var b_center: Vector3 = b.get("center", com)
		var b_size: Vector3 = b.get("size", Vector3.ONE)
		var local_pos: Vector3 = b_center - com
		var safe_size := Vector3(
			maxf(b_size.x, 0.1),
			maxf(b_size.y, 0.1),
			maxf(b_size.z, 0.1)
		)

		var mi := MeshInstance3D.new()
		var mesh := BoxMesh.new()
		mesh.size = safe_size
		mesh.subdivide_width = 0
		mesh.subdivide_height = 0
		mesh.subdivide_depth = 0
		mi.mesh = mesh
		mi.position = local_pos
		mi.cast_shadow = shadow_setting
		mi.material_override = _get_chunk_material(b)
		vis_root.add_child(mi)

		local_boxes.append({
			"min": local_pos - safe_size * 0.5,
			"max": local_pos + safe_size * 0.5,
		})

	# Build collision shapes (capped <= MAX_COLLISION_SHAPES by merging
	# outermost box pairs when an island has 17..22+ blocks).
	var merged_boxes := _cap_collision_boxes(local_boxes, MAX_COLLISION_SHAPES)
	for box_d: Dictionary in merged_boxes:
		var bmin: Vector3 = box_d["min"]
		var bmax: Vector3 = box_d["max"]
		var ext: Vector3 = bmax - bmin
		var shape := BoxShape3D.new()
		shape.size = Vector3(maxf(ext.x, 0.1), maxf(ext.y, 0.1), maxf(ext.z, 0.1))
		var cs := CollisionShape3D.new()
		cs.shape = shape
		cs.position = (bmin + bmax) * 0.5
		chunk.add_child(cs)
	chunk._shape_count = merged_boxes.size()

	# Apply gentle gravity-driven overturning velocity around pivot/tip_axis
	var overhang: float = Vector2(com.x - pivot.x, com.z - pivot.z).length()
	var axis: Vector3 = tip_axis.normalized() if tip_axis.length_squared() > 0.0001 else Vector3.RIGHT
	chunk.angular_velocity = axis * clampf(1.1 + overhang * 0.25, 0.8, 2.6)

	var out_vec := Vector3(com.x - pivot.x, 0.0, com.z - pivot.z)
	var out_dir: Vector3 = out_vec.normalized() if out_vec.length_squared() > 0.01 else Vector3.ZERO
	chunk.linear_velocity = out_dir * clampf(0.55 + overhang * 0.18, 0.35, 2.2) + Vector3(0.0, -0.75, 0.0)
	chunk.linear_velocity += blast_kick(com, total_mass, config)

	return chunk


## The velocity a blast gives a piece of `mass` whose centre of mass is `com`: away from
## config "blast_origin" and a little up, "blast_force" over the mass, fading with distance
## out to "blast_reach". Zero without a force or an origin.
static func blast_kick(com: Vector3, mass: float, config: Dictionary) -> Vector3:
	var force: float = float(config.get("blast_force", 0.0))
	if force <= 0.0 or not (config.get("blast_origin") is Vector3):
		return Vector3.ZERO
	var away: Vector3 = com - (config["blast_origin"] as Vector3)
	var dist: float = away.length()
	var reach: float = maxf(float(config.get("blast_reach", 12.0)), 0.5)
	if dist >= reach:
		return Vector3.ZERO
	var dir: Vector3 = (away / dist) if dist > 0.05 else Vector3.UP
	dir = (dir + Vector3(0.0, 0.35, 0.0)).normalized()
	var speed: float = minf(force * (1.0 - dist / reach) / maxf(mass, 0.5), MAX_BLAST_KICK)
	return dir * speed


## @rate physics: Rigid chunk impact shatter detection & shrink-out lifecycle
func _physics_process(delta: float) -> void:
	_age += delta

	var cur_speed: float = linear_velocity.length()
	var impact_speed: float = maxf(_prev_speed, cur_speed)
	if not _has_shattered and _age >= SHATTER_GRACE_SEC and _blocks.size() >= _min_shatter_blocks:
		if get_contact_count() > 0 and impact_speed >= _shatter_speed:
			_has_shattered = true
			impact_shattered.emit(self, global_position, impact_speed, _blocks)
	_prev_speed = cur_speed

	var shrink_start: float = _lifetime - _shrink_window
	if _age >= _lifetime:
		queue_free()
	elif _age >= shrink_start and _visual_root != null:
		var t: float = clampf((_lifetime - _age) / _shrink_window, 0.02, 1.0)
		_visual_root.scale = Vector3.ONE * t


## Return the array of block dictionaries represented by this chunk.
func get_blocks() -> Array[Dictionary]:
	return _blocks


## Return number of source blocks inside this compound chunk.
func get_block_count() -> int:
	return _blocks.size()


## Return number of CollisionShape3D children attached to this chunk (<= 16).
func get_shape_count() -> int:
	return _shape_count


## Clear the shared chunk material cache (optional cleanup on scene unload).
static func clear_material_cache() -> void:
	_mat_cache.clear()


static func _get_chunk_material(b: Dictionary) -> StandardMaterial3D:
	var col: Color = b.get("color", Color(0.5, 0.5, 0.5))
	var mat_id: String = str(b.get("material", "")).to_lower()
	var tags_raw = b.get("tags", PackedStringArray())
	var tags: PackedStringArray = tags_raw if tags_raw is PackedStringArray else PackedStringArray(tags_raw)
	var is_glass: bool = tags.has("glass") or mat_id.contains("glass") or col.a < 0.95
	var is_neon: bool = tags.has("neon") or mat_id.contains("neon") or mat_id.contains("glow")

	var key := "%s|%d|%d" % [col.to_html(true), 1 if is_glass else 0, 1 if is_neon else 0]
	if _mat_cache.has(key):
		return _mat_cache[key] as StandardMaterial3D

	var std := StandardMaterial3D.new()
	std.albedo_color = col
	std.roughness = 0.15 if is_glass else 0.78
	if is_glass:
		std.albedo_color.a = minf(col.a, 0.52)
		std.transparency = BaseMaterial3D.TRANSPARENCY_ALPHA
	if is_neon:
		std.emission_enabled = true
		std.emission = Color(col.r, col.g, col.b, 1.0)
		std.emission_energy_multiplier = 1.6

	if _mat_cache.size() < 128:
		_mat_cache[key] = std
	return std


## Reduce a list of `{min: Vector3, max: Vector3}` boxes to at most `max_shapes`
## by merging the pair of outermost boxes with smallest combined volume growth.
static func _cap_collision_boxes(boxes: Array[Dictionary], max_shapes: int) -> Array[Dictionary]:
	var work: Array[Dictionary] = boxes.duplicate(true)
	while work.size() > max_shapes:
		# Find the two closest boxes (preferring outermost from CoM) to merge
		var best_i := 0
		var best_j := 1
		var best_dist := INF
		var n := work.size()
		for i in range(n):
			var ci: Vector3 = ((work[i]["min"] as Vector3) + (work[i]["max"] as Vector3)) * 0.5
			for j in range(i + 1, n):
				var cj: Vector3 = ((work[j]["min"] as Vector3) + (work[j]["max"] as Vector3)) * 0.5
				var d := ci.distance_squared_to(cj)
				if d < best_dist:
					best_dist = d
					best_i = i
					best_j = j
		var a: Dictionary = work[best_i]
		var b: Dictionary = work[best_j]
		var amin: Vector3 = a["min"]
		var amax: Vector3 = a["max"]
		var bmin: Vector3 = b["min"]
		var bmax: Vector3 = b["max"]
		work[best_i] = {
			"min": Vector3(minf(amin.x, bmin.x), minf(amin.y, bmin.y), minf(amin.z, bmin.z)),
			"max": Vector3(maxf(amax.x, bmax.x), maxf(amax.y, bmax.y), maxf(amax.z, bmax.z)),
		}
		work.remove_at(best_j)
	return work
