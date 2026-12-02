class_name BlockStructuralSolver
extends RefCounted
## Fast (<2 ms) loose-FEA structural stress-graph & progressive-fracture solver.
##
## Builds an automatic AABB face-contact joint graph from blocks, calibrates
## resting dead-load baseline equilibrium on setup(), and runs an on-the-fly
## top-down load-flow + cantilever bending-moment solver whenever blocks are
## removed — outputting immediate disconnected islands, timed progressive
## fracture waves with overturning pivot/tip axes, and a live stress heatmap.
##
## Zero game dependencies — operates purely on generic block entry dictionaries.

const JOINT_TOLERANCE := 0.22
const MIN_FACE_OVERLAP := 0.08
const GROUND_ANCHOR_TOLERANCE := 0.35
const SPATIAL_CELL_SIZE := 4.0
const MAX_CHUNK_BLOCKS := 22
const DEFAULT_LOCAL_RADIUS := 38.0
const DEFAULT_MAX_WAVES := 6
const WAVE_DELAY_STEP := 0.14
const CALIBRATION_TARGET := 0.50
const CALIBRATION_TRIGGER := 0.52

const PROFILES := {
	"pillar": {
		"name": "pillar",
		"density": 2.4,
		"compression_cap": 260.0,
		"shear_cap": 65.0,
		"tension_cap": 55.0,
		"max_cantilever_m": 3.6,
		"is_glass": false,
	},
	"slab": {
		"name": "slab",
		"density": 1.8,
		"compression_cap": 170.0,
		"shear_cap": 46.0,
		"tension_cap": 40.0,
		"max_cantilever_m": 3.4,
		"is_glass": false,
	},
	"concrete": {
		"name": "concrete",
		"density": 2.0,
		"compression_cap": 180.0,
		"shear_cap": 38.0,
		"tension_cap": 32.0,
		"max_cantilever_m": 2.8,
		"is_glass": false,
	},
	"wood": {
		"name": "wood",
		"density": 0.85,
		"compression_cap": 65.0,
		"shear_cap": 22.0,
		"tension_cap": 18.0,
		"max_cantilever_m": 2.2,
		"is_glass": false,
	},
	"neon": {
		"name": "neon",
		"density": 0.35,
		"compression_cap": 22.0,
		"shear_cap": 10.0,
		"tension_cap": 8.0,
		"max_cantilever_m": 1.4,
		"is_glass": false,
	},
	"glass": {
		"name": "glass",
		"density": 0.4,
		"compression_cap": 6.0,
		"shear_cap": 2.5,
		"tension_cap": 2.0,
		"max_cantilever_m": 0.6,
		"is_glass": true,
	},
}

var _ground_y: float = 0.0
var _local_radius: float = DEFAULT_LOCAL_RADIUS
var _max_waves: int = DEFAULT_MAX_WAVES
var _max_chunk_blocks: int = MAX_CHUNK_BLOCKS
var _wave_delay_step: float = WAVE_DELAY_STEP

## block_id -> node dict
var _nodes: Dictionary = {}
## Ordered list of joint dicts (index == joint id)
var _joints: Array[Dictionary] = []
## block_id -> Array[int] of incident joint indices
var _adj: Dictionary = {}
## Vector3i -> Array[String] spatial hash of all nodes
var _spatial_grid: Dictionary = {}


## Build the structural contact graph and calibrate resting dead-load equilibrium.
## `entries`: Dictionary mapping `block_id -> entry_dict` (from BlockDestructionSystem
## or lightweight `{id, center, size, aabb?, tags?, material?, is_anchor?, block?}`).
func setup(entries: Dictionary, ground_y: float = 0.0, config: Dictionary = {}) -> void:
	_clear()
	_ground_y = ground_y
	if config.has("local_radius"):
		_local_radius = maxf(float(config["local_radius"]), 4.0)
	if config.has("max_waves"):
		_max_waves = maxi(int(config["max_waves"]), 1)
	if config.has("max_chunk_blocks"):
		_max_chunk_blocks = maxi(int(config["max_chunk_blocks"]), 4)
	if config.has("wave_delay_step"):
		_wave_delay_step = maxf(float(config["wave_delay_step"]), 0.02)

	# 1. Create structural nodes
	for bid_var in entries:
		var bid := str(bid_var)
		var raw: Dictionary = entries[bid_var]
		var node := _make_node(bid, raw)
		_nodes[bid] = node
		_adj[bid] = [] as Array[int]
		_grid_insert(bid, node["aabb"] as AABB)

	# 2. Discover face-touching joints via spatial hash
	_build_joints()

	# 3. Initial dead-load equilibrium calibration (unless explicitly disabled)
	var calibrate: bool = bool(config.get("calibrate_baseline", true))
	var all_ids := _all_alive_ids()
	_compute_stress_for_subgraph(all_ids, false)
	if calibrate:
		_calibrate_baseline_scales(all_ids)
		_compute_stress_for_subgraph(all_ids, true)


## Solve structural redistribution and progressive fracture after `removed_ids`
## are destroyed by a blast or external event.
## Returns:
##   {
##     "immediate_islands": Array[Dictionary],
##     "fracture_waves": Array[Dictionary],
##     "all_detached_ids": Array[String],
##     "stress_map": Dictionary (block_id -> float [0.0..2.0]),
##   }
func solve_after_removal(removed_ids: Array, opts: Dictionary = {}) -> Dictionary:
	var max_waves: int = maxi(int(opts.get("max_waves", _max_waves)), 0)
	var local_radius: float = maxf(float(opts.get("local_radius", _local_radius)), 4.0)

	var newly_removed: Array[String] = []
	var removed_centers: Array[Vector3] = []
	for id_var in removed_ids:
		var bid := str(id_var)
		if not _nodes.has(bid):
			continue
		var node: Dictionary = _nodes[bid]
		if not bool(node["alive"]):
			continue
		node["alive"] = false
		node["stress"] = 0.0
		node["load_down"] = 0.0
		_sever_node_joints(bid)
		newly_removed.append(bid)
		removed_centers.append(node["center"] as Vector3)

	if newly_removed.is_empty():
		return {
			"immediate_islands": [] as Array[Dictionary],
			"fracture_waves": [] as Array[Dictionary],
			"all_detached_ids": [] as Array[String],
			"stress_map": get_stress_map(),
		}

	# Restrict solve to affected local subgraph around the blast
	var subgraph_set := _collect_local_subgraph(removed_centers, local_radius)
	var immediate_islands: Array[Dictionary] = []
	var fracture_waves: Array[Dictionary] = []
	var all_detached_ids: Array[String] = []

	# Wave 0: Immediate disconnected islands (zero non-glass path to any base)
	var wave0_comps := _find_disconnected_components(subgraph_set)
	for comp_ids: Array in wave0_comps:
		var sub_chunks := _split_large_island(comp_ids, _max_chunk_blocks)
		for chunk_ids: Array in sub_chunks:
			var island := _build_island_dict(chunk_ids, [])
			immediate_islands.append(island)
			for cid: String in chunk_ids:
				all_detached_ids.append(cid)
				var cn: Dictionary = _nodes[cid]
				cn["alive"] = false
				cn["stress"] = 0.0
				_sever_node_joints(cid)
				subgraph_set.erase(cid)

	# Waves 1 .. max_waves: Iterative progressive fracture
	for wave_idx in range(1, max_waves + 1):
		var alive_sub := _alive_keys_of(subgraph_set)
		if alive_sub.is_empty():
			break

		_compute_stress_for_subgraph(alive_sub, true)

		# Collect overloaded intact joints touching alive nodes in subgraph
		var overloaded: Array[int] = []
		var seen_j: Dictionary = {}
		var max_stress := 0.0
		for bid: String in alive_sub:
			for jid: int in _adj[bid]:
				if seen_j.has(jid):
					continue
				seen_j[jid] = true
				var j: Dictionary = _joints[jid]
				if not bool(j["intact"]):
					continue
				var sr: float = float(j["stress_ratio"])
				var is_g: bool = bool(j["is_glass"])
				if (not is_g and sr > 1.0) or (is_g and sr > 0.75):
					overloaded.append(jid)
					if not is_g and sr > max_stress:
						max_stress = sr

		if overloaded.is_empty():
			break

		# Snap peak-stress band so fractures propagate outward in timed waves
		var snap_threshold: float = maxf(1.0, max_stress * 0.85)
		var snapped_joints: Array[Dictionary] = []
		for jid: int in overloaded:
			var j: Dictionary = _joints[jid]
			var sr: float = float(j["stress_ratio"])
			var is_g: bool = bool(j["is_glass"])
			var should_snap: bool = (is_g and sr >= 0.75) or (not is_g and sr >= snap_threshold)
			if not should_snap:
				continue
			j["intact"] = false
			var mode: String = "glass" if is_g else ("compression" if bool(j["is_vertical"]) else "cantilever")
			snapped_joints.append({
				"joint_id": jid,
				"a": j["a"],
				"b": j["b"],
				"midpoint": j["midpoint"],
				"stress_ratio": sr,
				"mode": mode,
			})

		if snapped_joints.is_empty():
			break

		# Extract newly disconnected components caused by the snapped joints
		var detached_islands: Array[Dictionary] = []
		var comps := _find_disconnected_components(subgraph_set)
		for comp_ids: Array in comps:
			var sub_chunks := _split_large_island(comp_ids, _max_chunk_blocks)
			for chunk_ids: Array in sub_chunks:
				var island := _build_island_dict(chunk_ids, snapped_joints)
				detached_islands.append(island)
				for cid: String in chunk_ids:
					all_detached_ids.append(cid)
					var cn: Dictionary = _nodes[cid]
					cn["alive"] = false
					cn["stress"] = 0.0
					_sever_node_joints(cid)
					subgraph_set.erase(cid)

		fracture_waves.append({
			"wave_index": wave_idx,
			"delay_sec": _wave_delay_step * float(wave_idx),
			"snapped_joints": snapped_joints,
			"detached_islands": detached_islands,
		})

	# Final stress pass on surviving intact blocks for live Stress Vision
	var final_alive := _alive_keys_of(subgraph_set)
	if not final_alive.is_empty():
		_compute_stress_for_subgraph(final_alive, true)

	return {
		"immediate_islands": immediate_islands,
		"fracture_waves": fracture_waves,
		"all_detached_ids": all_detached_ids,
		"stress_map": get_stress_map(),
	}


## Return live stress map for all alive destructible blocks (`block_id -> [0.0..2.0]`).
func get_stress_map() -> Dictionary:
	var out: Dictionary = {}
	for bid: String in _nodes:
		var node: Dictionary = _nodes[bid]
		if not bool(node["alive"]) or bool(node["is_static_anchor"]):
			continue
		out[bid] = clampf(float(node["stress"]), 0.0, 2.0)
	return out


## Return live stress ratio `[0.0..2.0]` for a single block (0.0 if dead/unknown).
func get_block_stress(block_id: String) -> float:
	if not _nodes.has(block_id):
		return 0.0
	var node: Dictionary = _nodes[block_id]
	if not bool(node["alive"]):
		return 0.0
	return clampf(float(node["stress"]), 0.0, 2.0)


func get_joint_count() -> int:
	return _joints.size()


func get_intact_joint_count() -> int:
	var count := 0
	for j: Dictionary in _joints:
		if bool(j["intact"]):
			count += 1
	return count


## Inspect current equilibrium across all alive nodes & intact joints.
func validate_equilibrium() -> Dictionary:
	var max_stress := 0.0
	var overloaded := 0
	for j: Dictionary in _joints:
		if not bool(j["intact"]):
			continue
		var sr: float = float(j["stress_ratio"])
		if sr > max_stress:
			max_stress = sr
		var is_g: bool = bool(j["is_glass"])
		if (not is_g and sr > 1.0) or (is_g and sr > 0.75):
			overloaded += 1
	return {
		"stable": overloaded == 0,
		"max_stress": max_stress,
		"overloaded_joints": overloaded,
	}


## Restore all nodes to alive, restore all joints to intact, and recompute
## resting calibrated stress cleanly (O(N), zero graph rebuild).
func reset_all() -> void:
	for bid: String in _nodes:
		var node: Dictionary = _nodes[bid]
		node["alive"] = true
		node["stress"] = 0.0
		node["load_down"] = 0.0
		node["cantilever_dist"] = 0.0
	for j: Dictionary in _joints:
		j["intact"] = true
		j["stress_ratio"] = 0.0
		j["carried_load"] = 0.0
	var all_ids := _all_alive_ids()
	if not all_ids.is_empty():
		_compute_stress_for_subgraph(all_ids, true)


## Resolve structural material profile from tags, material_id, block name, and params.
static func resolve_profile(
	tags: PackedStringArray,
	material_id: String,
	block_name: String = "",
	params: Dictionary = {}
) -> Dictionary:
	var mat := material_id.to_lower()
	var nm := block_name.to_lower()

	var base_key := "concrete"
	if tags.has("glass") or mat.contains("glass") or nm.contains("glass"):
		base_key = "glass"
	elif tags.has("support") or tags.has("pillar") or mat.contains("steel") or mat.contains("metal") or mat.contains("pillar") or nm.contains("pillar"):
		base_key = "pillar"
	elif mat.contains("slab") or mat.contains("floor") or mat.contains("bridge") or mat.contains("deck") or nm.contains("slab") or nm.contains("floor") or nm.contains("bridge") or nm.contains("deck"):
		base_key = "slab"
	elif tags.has("neon") or mat.contains("neon") or mat.contains("glow") or mat.contains("trim"):
		base_key = "neon"
	elif tags.has("crate") or mat.contains("wood") or mat.contains("plank") or mat.contains("crate"):
		base_key = "wood"
	elif mat.contains("concrete") or mat.contains("stone") or mat.contains("brick") or mat.contains("masonry"):
		base_key = "concrete"

	var prof: Dictionary = (PROFILES[base_key] as Dictionary).duplicate()
	if params.has("density"):
		prof["density"] = maxf(float(params["density"]), 0.05)
	if params.has("compression_cap"):
		prof["compression_cap"] = maxf(float(params["compression_cap"]), 1.0)
	if params.has("shear_cap"):
		prof["shear_cap"] = maxf(float(params["shear_cap"]), 0.5)
	if params.has("tension_cap"):
		prof["tension_cap"] = maxf(float(params["tension_cap"]), 0.5)
	if params.has("max_cantilever_m"):
		prof["max_cantilever_m"] = maxf(float(params["max_cantilever_m"]), 0.25)
	return prof


# =========================================================================
# Internal Graph Construction & Calibration
# =========================================================================

func _clear() -> void:
	_nodes.clear()
	_joints.clear()
	_adj.clear()
	_spatial_grid.clear()


func _make_node(bid: String, raw: Dictionary) -> Dictionary:
	var center: Vector3 = raw.get("center", Vector3.ZERO)
	var size: Vector3 = raw.get("size", Vector3.ONE)
	var aabb: AABB = raw.get("aabb", AABB(center - size * 0.5, size))
	var mat: String = str(raw.get("material", "concrete"))
	var tags_raw = raw.get("tags", PackedStringArray())
	var tags: PackedStringArray = tags_raw if tags_raw is PackedStringArray else PackedStringArray(tags_raw)
	var blk = raw.get("block", null)
	var bname: String = str(blk.block_name) if (blk != null and "block_name" in blk) else bid
	var params: Dictionary = blk.params if (blk != null and "params" in blk) else raw.get("params", {})

	var profile := resolve_profile(tags, mat, bname, params)
	var is_glass: bool = bool(profile["is_glass"])
	var vol: float = maxf(size.x * size.y * size.z, 0.01)
	var mass: float = clampf(vol * float(profile["density"]), 0.25, 36.0)

	var is_static_anchor: bool = (
		bool(raw.get("is_anchor", false))
		or bool(raw.get("indestructible", false))
		or tags.has("indestructible")
		or tags.has("anchor")
	)
	var is_ground_supported: bool = (
		(not is_glass)
		and (aabb.position.y <= _ground_y + GROUND_ANCHOR_TOLERANCE)
	)
	var is_base: bool = is_static_anchor or is_ground_supported

	var color: Color = raw.get("color", BlockMaterials.get_color(mat))
	return {
		"id": bid,
		"center": center,
		"size": size,
		"aabb": aabb,
		"material": mat,
		"color": color,
		"tags": tags.duplicate(),
		"block": blk,
		"profile": profile,
		"is_glass": is_glass,
		"mass": mass,
		"is_static_anchor": is_static_anchor,
		"is_ground_supported": is_ground_supported,
		"is_anchor": is_base,
		"alive": true,
		"stress": 0.0,
		"load_down": 0.0,
		"cantilever_dist": 0.0,
		"explosion_radius": float(raw.get("explosion_radius", 5.5)),
		"explosion_damage": float(raw.get("explosion_damage", 120.0)),
	}


func _build_joints() -> void:
	var tested: Dictionary = {}
	for cell_key in _spatial_grid:
		var bucket: Array = _spatial_grid[cell_key]
		var n := bucket.size()
		for i in range(n):
			var id_a: String = bucket[i]
			var na: Dictionary = _nodes[id_a]
			for j in range(i + 1, n):
				var id_b: String = bucket[j]
				var pair_key: String = (id_a + "|" + id_b) if id_a < id_b else (id_b + "|" + id_a)
				if tested.has(pair_key):
					continue
				tested[pair_key] = true

				var nb: Dictionary = _nodes[id_b]
				# Two static anchors never need a structural joint between them
				if bool(na["is_static_anchor"]) and bool(nb["is_static_anchor"]):
					continue

				var joint := _try_make_joint(na, nb)
				if joint.is_empty():
					continue

				var jid := _joints.size()
				joint["id"] = jid
				_joints.append(joint)
				(_adj[id_a] as Array).append(jid)
				(_adj[id_b] as Array).append(jid)


func _try_make_joint(na: Dictionary, nb: Dictionary) -> Dictionary:
	var aa: AABB = na["aabb"]
	var ab: AABB = nb["aabb"]
	var amin: Vector3 = aa.position
	var amax: Vector3 = aa.end
	var bmin: Vector3 = ab.position
	var bmax: Vector3 = ab.end

	var ox: float = minf(amax.x, bmax.x) - maxf(amin.x, bmin.x)
	var oy: float = minf(amax.y, bmax.y) - maxf(amin.y, bmin.y)
	var oz: float = minf(amax.z, bmax.z) - maxf(amin.z, bmin.z)

	# Reject if separated beyond tolerance on any axis
	if ox < -JOINT_TOLERANCE or oy < -JOINT_TOLERANCE or oz < -JOINT_TOLERANCE:
		return {}

	# Identify contact normal axis (smallest overlap) and require meaningful
	# overlap on the two perpendicular axes so corner-only touches do not bridge.
	var overlaps := [ox, oy, oz]
	var contact_axis := 0
	if overlaps[1] < overlaps[contact_axis]:
		contact_axis = 1
	if overlaps[2] < overlaps[contact_axis]:
		contact_axis = 2

	var p1: int = (contact_axis + 1) % 3
	var p2: int = (contact_axis + 2) % 3
	if overlaps[p1] < MIN_FACE_OVERLAP or overlaps[p2] < MIN_FACE_OVERLAP:
		return {}

	# Contact face must actually be near-touching (or lightly overlapping) along contact_axis
	var contact_area: float = clampf(overlaps[p1] * overlaps[p2], 0.18, 6.0)
	var area_factor: float = sqrt(contact_area)

	var ca: Vector3 = na["center"]
	var cb: Vector3 = nb["center"]
	var delta: Vector3 = cb - ca
	var axis_dir: Vector3 = delta.normalized() if delta.length_squared() > 0.0001 else Vector3.UP
	var is_vertical: bool = (contact_axis == 1) or (absf(axis_dir.y) >= 0.62)

	var pa: Dictionary = na["profile"]
	var pb: Dictionary = nb["profile"]
	var is_glass: bool = bool(na["is_glass"]) or bool(nb["is_glass"])

	# Static anchors have effectively infinite capacity, so the destructible side governs
	var comp_cap: float
	var shear_cap: float
	var max_cant: float
	if bool(na["is_static_anchor"]):
		comp_cap = float(pb["compression_cap"]) * area_factor
		shear_cap = float(pb["shear_cap"]) * area_factor
		max_cant = float(pb["max_cantilever_m"])
	elif bool(nb["is_static_anchor"]):
		comp_cap = float(pa["compression_cap"]) * area_factor
		shear_cap = float(pa["shear_cap"]) * area_factor
		max_cant = float(pa["max_cantilever_m"])
	else:
		comp_cap = minf(float(pa["compression_cap"]), float(pb["compression_cap"])) * area_factor
		shear_cap = minf(float(pa["shear_cap"]), float(pb["shear_cap"])) * area_factor
		max_cant = minf(float(pa["max_cantilever_m"]), float(pb["max_cantilever_m"]))

	var midpoint := Vector3(
		0.5 * (maxf(amin.x, bmin.x) + minf(amax.x, bmax.x)),
		0.5 * (maxf(amin.y, bmin.y) + minf(amax.y, bmax.y)),
		0.5 * (maxf(amin.z, bmin.z) + minf(amax.z, bmax.z))
	)

	return {
		"id": -1,
		"a": na["id"],
		"b": nb["id"],
		"axis_dir": axis_dir,
		"is_vertical": is_vertical,
		"contact_area": contact_area,
		"compression_cap": comp_cap,
		"shear_cap": shear_cap,
		"max_cantilever_m": max_cant,
		"is_glass": is_glass,
		"midpoint": midpoint,
		"intact": true,
		"stress_ratio": 0.0,
		"carried_load": 0.0,
		"baseline_scale": 1.0,
	}


func _calibrate_baseline_scales(alive_ids: Array[String]) -> void:
	# Only calibrate joints between connected, grounded starting components so
	# valid multi-story towers & wide bridges start at <= 0.50 resting stress
	# while removing a support pillar pushes load to 1.2–3.0+.
	var alive_set: Dictionary = {}
	for bid: String in alive_ids:
		alive_set[bid] = true
	var supported := _find_supported_set(alive_set)

	for j: Dictionary in _joints:
		if not bool(j["intact"]):
			continue
		var a_id: String = j["a"]
		var b_id: String = j["b"]
		if not supported.has(a_id) or not supported.has(b_id):
			continue
		var raw_sr: float = float(j["stress_ratio"])
		var is_g: bool = bool(j["is_glass"])
		var trigger: float = 0.42 if is_g else CALIBRATION_TRIGGER
		var target: float = 0.38 if is_g else CALIBRATION_TARGET
		if raw_sr > trigger:
			j["baseline_scale"] = raw_sr / target


# =========================================================================
# Core Stress Solver (Vertical Columns + Cantilever Dijkstra + Load Flow)
# =========================================================================

func _compute_stress_for_subgraph(alive_ids: Array[String], use_baseline_scale: bool) -> void:
	if alive_ids.is_empty():
		return

	var sub_set: Dictionary = {}
	for bid: String in alive_ids:
		sub_set[bid] = true

	# Reset per-solve state for nodes and incident intact joints
	var touched_joints: Dictionary = {}
	for bid: String in alive_ids:
		var node: Dictionary = _nodes[bid]
		node["cantilever_dist"] = INF
		node["load_down"] = float(node["mass"])
		node["moment_down"] = 0.0
		node["stress"] = 0.0
		for jid: int in _adj[bid]:
			if not touched_joints.has(jid):
				touched_joints[jid] = true
				var j: Dictionary = _joints[jid]
				j["stress_ratio"] = 0.0
				j["carried_load"] = 0.0
				j["carried_moment"] = 0.0

	# Step A.1: Pure vertical compression chains from bases (cantilever_dist = 0)
	var vert_queue: Array[String] = []
	var has_vert_support: Dictionary = {}
	for bid: String in alive_ids:
		var node: Dictionary = _nodes[bid]
		if bool(node["is_anchor"]):
			node["cantilever_dist"] = 0.0
			has_vert_support[bid] = true
			vert_queue.append(bid)
			continue
		# Also treat subgraph boundary nodes connected to alive exterior nodes as anchored
		if not bool(node["is_glass"]):
			for jid: int in _adj[bid]:
				var j: Dictionary = _joints[jid]
				if not bool(j["intact"]) or bool(j["is_glass"]):
					continue
				var other_id: String = j["b"] if j["a"] == bid else j["a"]
				if not sub_set.has(other_id) and bool(_nodes[other_id]["alive"]):
					node["cantilever_dist"] = 0.0
					has_vert_support[bid] = true
					vert_queue.append(bid)
					break

	var q_head := 0
	while q_head < vert_queue.size():
		var cur_id: String = vert_queue[q_head]
		q_head += 1
		var cur_y: float = (_nodes[cur_id]["center"] as Vector3).y
		for jid: int in _adj[cur_id]:
			var j: Dictionary = _joints[jid]
			if not bool(j["intact"]) or bool(j["is_glass"]) or not bool(j["is_vertical"]):
				continue
			var nb_id: String = j["b"] if j["a"] == cur_id else j["a"]
			if not sub_set.has(nb_id) or has_vert_support.has(nb_id):
				continue
			var nb: Dictionary = _nodes[nb_id]
			if not bool(nb["alive"]) or bool(nb["is_glass"]):
				continue
			if (nb["center"] as Vector3).y > cur_y + 0.05:
				nb["cantilever_dist"] = 0.0
				has_vert_support[nb_id] = true
				vert_queue.append(nb_id)

	# Step A.2: Horizontal cantilever Dijkstra across intact non-glass joints
	# Simple min-extraction loop is very fast for local subgraphs (<500 nodes)
	var pq: Array[Dictionary] = []
	for bid: String in has_vert_support:
		pq.append({"id": bid, "d": 0.0})

	var settled: Dictionary = {}
	while not pq.is_empty():
		var best_idx := 0
		var best_d: float = float(pq[0]["d"])
		for k in range(1, pq.size()):
			var kd: float = float(pq[k]["d"])
			if kd < best_d:
				best_d = kd
				best_idx = k
		var item: Dictionary = pq[best_idx]
		pq[best_idx] = pq[pq.size() - 1]
		pq.pop_back()

		var cur_id: String = item["id"]
		if settled.has(cur_id):
			continue
		settled[cur_id] = true
		var cur_node: Dictionary = _nodes[cur_id]
		var cur_pos: Vector3 = cur_node["center"]
		var cur_dist: float = float(cur_node["cantilever_dist"])

		for jid: int in _adj[cur_id]:
			var j: Dictionary = _joints[jid]
			if not bool(j["intact"]) or bool(j["is_glass"]):
				continue
			var nb_id: String = j["b"] if j["a"] == cur_id else j["a"]
			if not sub_set.has(nb_id) or settled.has(nb_id):
				continue
			var nb: Dictionary = _nodes[nb_id]
			if not bool(nb["alive"]) or bool(nb["is_glass"]):
				continue
			var nb_pos: Vector3 = nb["center"]
			var step: float
			if bool(j["is_vertical"]):
				# Stacking directly above a cantilevered slab preserves its lever arm;
				# hanging below adds a small step.
				step = 0.0 if nb_pos.y > cur_pos.y + 0.05 else 0.25
			else:
				var h_dist := Vector2(nb_pos.x - cur_pos.x, nb_pos.z - cur_pos.z).length()
				step = maxf(h_dist, 0.25)
			var cand_d: float = cur_dist + step
			if cand_d < float(nb["cantilever_dist"]) - 0.0001:
				nb["cantilever_dist"] = cand_d
				pq.append({"id": nb_id, "d": cand_d})

	# Step B: Top-down load flow (sort descending Y, then descending cantilever_dist
	# so outer cantilever tips accumulate shear & bending moment inward!)
	var flow_order: Array[String] = []
	for bid: String in alive_ids:
		var node: Dictionary = _nodes[bid]
		if bool(node["is_static_anchor"]) or bool(node["is_ground_supported"]):
			continue
		flow_order.append(bid)

	flow_order.sort_custom(func(a_id: String, b_id: String) -> bool:
		var na: Dictionary = _nodes[a_id]
		var nb: Dictionary = _nodes[b_id]
		var ya: int = int(round((na["center"] as Vector3).y * 4.0))
		var yb: int = int(round((nb["center"] as Vector3).y * 4.0))
		if ya != yb:
			return ya > yb
		var da: float = float(na["cantilever_dist"])
		var db: float = float(nb["cantilever_dist"])
		if da == INF and db == INF:
			return a_id < b_id
		if da == INF:
			return true
		if db == INF:
			return false
		return da > db
	)

	for bid: String in flow_order:
		var node: Dictionary = _nodes[bid]
		if bool(node["is_glass"]):
			continue
		var my_y: float = (node["center"] as Vector3).y
		var my_cd: float = float(node["cantilever_dist"])
		var my_load: float = float(node["load_down"])

		var vert_supports: Array[Dictionary] = []
		var horiz_supports: Array[Dictionary] = []

		for jid: int in _adj[bid]:
			var j: Dictionary = _joints[jid]
			if not bool(j["intact"]) or bool(j["is_glass"]):
				continue
			var other_id: String = j["b"] if j["a"] == bid else j["a"]
			var other: Dictionary = _nodes[other_id]
			if not bool(other["alive"]):
				continue
			var other_cd: float = float(other["cantilever_dist"]) if sub_set.has(other_id) else 0.0
			var other_y: float = (other["center"] as Vector3).y

			if bool(j["is_vertical"]) and other_y < my_y - 0.05 and other_cd <= my_cd + 0.05:
				vert_supports.append({"jid": jid, "other_id": other_id, "weight": float(j["compression_cap"]), "is_vert": true})
			elif not bool(j["is_vertical"]) and other_cd < my_cd - 0.05:
				horiz_supports.append({"jid": jid, "other_id": other_id, "weight": float(j["shear_cap"]), "is_vert": false})

		var chosen: Array[Dictionary] = []
		if my_cd <= 0.01 and not vert_supports.is_empty():
			# On a pure vertical column: transfer straight down in compression
			chosen = vert_supports
		elif not vert_supports.is_empty() and not horiz_supports.is_empty():
			# Cantilevered upper wall/slab resting on a lower cantilevered slab AND
			# bonded horizontally toward the column: share load between both paths
			for vs: Dictionary in vert_supports:
				chosen.append({"jid": vs["jid"], "other_id": vs["other_id"], "weight": float(vs["weight"]) * 0.55, "is_vert": true})
			for hs: Dictionary in horiz_supports:
				chosen.append(hs)
		elif not vert_supports.is_empty():
			chosen = vert_supports
		else:
			chosen = horiz_supports

		if chosen.is_empty():
			continue

		var total_w := 0.0
		for s: Dictionary in chosen:
			total_w += maxf(float(s["weight"]), 0.01)

		var my_moment: float = float(node["moment_down"])
		var my_pos: Vector3 = node["center"]

		for s: Dictionary in chosen:
			var frac: float = maxf(float(s["weight"]), 0.01) / total_w
			var share: float = my_load * frac
			var jid: int = int(s["jid"])
			var other_id: String = s["other_id"]
			var j: Dictionary = _joints[jid]
			j["carried_load"] = float(j["carried_load"]) + share

			var other: Dictionary = _nodes[other_id]
			var other_pos: Vector3 = other["center"]
			var step_h: float = maxf(Vector2(my_pos.x - other_pos.x, my_pos.z - other_pos.z).length(), 0.35)
			var transferred_moment: float = my_moment * frac + (0.0 if bool(s["is_vert"]) else share * step_h)
			j["carried_moment"] = float(j["carried_moment"]) + transferred_moment

			if sub_set.has(other_id) and not bool(other["is_static_anchor"]) and not bool(other["is_ground_supported"]):
				other["load_down"] = float(other["load_down"]) + share
				if not bool(s["is_vert"]):
					other["moment_down"] = float(other["moment_down"]) + transferred_moment

			var carried: float = float(j["carried_load"])
			var carried_m: float = float(j["carried_moment"])
			var raw_stress: float
			if bool(s["is_vert"]):
				raw_stress = carried / maxf(float(j["compression_cap"]), 0.1)
			else:
				var lever: float = 1.0 + maxf(my_cd, 0.5) * 0.45
				raw_stress = (carried * lever + carried_m * 0.90) / maxf(float(j["shear_cap"]), 0.1)
				var max_c: float = maxf(float(j["max_cantilever_m"]), 0.1)
				if my_cd > max_c:
					raw_stress = maxf(raw_stress, my_cd / max_c)

			var scale: float = float(j["baseline_scale"]) if use_baseline_scale else 1.0
			var sr: float = raw_stress / maxf(scale, 1.0)
			if sr > float(j["stress_ratio"]):
				j["stress_ratio"] = sr

	# Update node stress from incident intact joints (and propagate stress to glass joints)
	for bid: String in alive_ids:
		var node: Dictionary = _nodes[bid]
		if bool(node["is_glass"]):
			continue
		var max_s := 0.0
		for jid: int in _adj[bid]:
			var j: Dictionary = _joints[jid]
			if not bool(j["intact"]) or bool(j["is_glass"]):
				continue
			var sr: float = float(j["stress_ratio"])
			if sr > max_s:
				max_s = sr
		node["stress"] = clampf(max_s, 0.0, 2.0)

	# Glass panes shatter when their framing blocks experience severe strain (>0.85)
	for jid_var in touched_joints:
		var jid: int = int(jid_var)
		var j: Dictionary = _joints[jid]
		if not bool(j["intact"]) or not bool(j["is_glass"]):
			continue
		var na: Dictionary = _nodes[j["a"]]
		var nb: Dictionary = _nodes[j["b"]]
		var frame_stress: float = maxf(
			0.0 if bool(na["is_glass"]) else float(na["stress"]),
			0.0 if bool(nb["is_glass"]) else float(nb["stress"])
		)
		var raw_g: float = frame_stress * 0.95
		var scale_g: float = float(j["baseline_scale"]) if use_baseline_scale else 1.0
		j["stress_ratio"] = raw_g / maxf(scale_g, 1.0)

	for bid: String in alive_ids:
		var node: Dictionary = _nodes[bid]
		if not bool(node["is_glass"]):
			continue
		var max_gs := 0.0
		for jid: int in _adj[bid]:
			var j: Dictionary = _joints[jid]
			if not bool(j["intact"]):
				continue
			max_gs = maxf(max_gs, float(j["stress_ratio"]))
		node["stress"] = clampf(max_gs, 0.0, 2.0)


# =========================================================================
# Disconnected Component Extraction, Splitting & Island Physics
# =========================================================================

## Return set of all alive node IDs in `scope_set` that have a valid non-glass
## structural path to a base (or to an alive exterior boundary node), plus any
## glass nodes attached to those supported non-glass nodes.
func _find_supported_set(scope_set: Dictionary) -> Dictionary:
	var supported: Dictionary = {}
	var queue: Array[String] = []

	for bid: String in scope_set:
		var node: Dictionary = _nodes[bid]
		if not bool(node["alive"]):
			continue
		if bool(node["is_anchor"]):
			supported[bid] = true
			queue.append(bid)
			continue
		if not bool(node["is_glass"]):
			for jid: int in _adj[bid]:
				var j: Dictionary = _joints[jid]
				if not bool(j["intact"]) or bool(j["is_glass"]):
					continue
				var other_id: String = j["b"] if j["a"] == bid else j["a"]
				if not scope_set.has(other_id) and bool(_nodes[other_id]["alive"]):
					supported[bid] = true
					queue.append(bid)
					break

	# BFS across intact non-glass joints
	var head := 0
	while head < queue.size():
		var cur_id: String = queue[head]
		head += 1
		for jid: int in _adj[cur_id]:
			var j: Dictionary = _joints[jid]
			if not bool(j["intact"]) or bool(j["is_glass"]):
				continue
			var nb_id: String = j["b"] if j["a"] == cur_id else j["a"]
			if not scope_set.has(nb_id) or supported.has(nb_id):
				continue
			var nb: Dictionary = _nodes[nb_id]
			if not bool(nb["alive"]) or bool(nb["is_glass"]):
				continue
			supported[nb_id] = true
			queue.append(nb_id)

	# Glass blocks attached to a supported non-glass block (up to 2 hops through glass)
	# stay attached to their window frame, but NEVER support non-glass blocks.
	var glass_frontier: Array[String] = []
	for bid: String in supported.keys():
		for jid: int in _adj[bid]:
			var j: Dictionary = _joints[jid]
			if not bool(j["intact"]) or not bool(j["is_glass"]):
				continue
			var nb_id: String = j["b"] if j["a"] == bid else j["a"]
			if scope_set.has(nb_id) and not supported.has(nb_id) and bool(_nodes[nb_id]["alive"]) and bool(_nodes[nb_id]["is_glass"]):
				supported[nb_id] = true
				glass_frontier.append(nb_id)

	for g_id: String in glass_frontier:
		for jid: int in _adj[g_id]:
			var j: Dictionary = _joints[jid]
			if not bool(j["intact"]):
				continue
			var nb_id: String = j["b"] if j["a"] == g_id else j["a"]
			if scope_set.has(nb_id) and not supported.has(nb_id) and bool(_nodes[nb_id]["alive"]) and bool(_nodes[nb_id]["is_glass"]):
				supported[nb_id] = true

	return supported


## Return Array of connected components (each an Array[String]) of unsupported
## alive blocks inside `scope_set`.
func _find_disconnected_components(scope_set: Dictionary) -> Array:
	var supported := _find_supported_set(scope_set)
	var visited: Dictionary = {}
	var components: Array = []

	for bid: String in scope_set:
		if supported.has(bid) or visited.has(bid):
			continue
		var node: Dictionary = _nodes[bid]
		if not bool(node["alive"]) or bool(node["is_anchor"]):
			continue

		var comp: Array[String] = []
		var queue: Array[String] = [bid]
		visited[bid] = true
		var head := 0
		while head < queue.size():
			var cur_id: String = queue[head]
			head += 1
			comp.append(cur_id)
			for jid: int in _adj[cur_id]:
				var j: Dictionary = _joints[jid]
				if not bool(j["intact"]):
					continue
				var nb_id: String = j["b"] if j["a"] == cur_id else j["a"]
				if not scope_set.has(nb_id) or supported.has(nb_id) or visited.has(nb_id):
					continue
				var nb: Dictionary = _nodes[nb_id]
				if not bool(nb["alive"]) or bool(nb["is_anchor"]):
					continue
				visited[nb_id] = true
				queue.append(nb_id)

		if not comp.is_empty():
			components.append(comp)

	return components


## Split any island larger than `max_blocks` cleanly along its longest AABB axis
## into cohesive architectural sub-chunks.
func _split_large_island(ids: Array, max_blocks: int) -> Array:
	if ids.size() <= max_blocks:
		return [ids]

	var min_p := Vector3(INF, INF, INF)
	var max_p := Vector3(-INF, -INF, -INF)
	for bid: String in ids:
		var c: Vector3 = _nodes[bid]["center"]
		min_p = Vector3(minf(min_p.x, c.x), minf(min_p.y, c.y), minf(min_p.z, c.z))
		max_p = Vector3(maxf(max_p.x, c.x), maxf(max_p.y, c.y), maxf(max_p.z, c.z))

	var span := max_p - min_p
	var axis := 0
	if span.y > span.x and span.y >= span.z:
		axis = 1
	elif span.z > span.x and span.z > span.y:
		axis = 2

	var sorted: Array[String] = []
	for bid: String in ids:
		sorted.append(bid)
	sorted.sort_custom(func(a: String, b: String) -> bool:
		return (_nodes[a]["center"] as Vector3)[axis] < (_nodes[b]["center"] as Vector3)[axis]
	)

	var mid := sorted.size() / 2
	var left: Array[String] = []
	var right: Array[String] = []
	for i in range(sorted.size()):
		if i < mid:
			left.append(sorted[i])
		else:
			right.append(sorted[i])

	var out: Array = []
	out.append_array(_split_large_island(left, max_blocks))
	out.append_array(_split_large_island(right, max_blocks))
	return out


func _build_island_dict(chunk_ids: Array, snapped_joints: Array[Dictionary]) -> Dictionary:
	var id_set: Dictionary = {}
	var block_ids: Array[String] = []
	var blocks: Array[Dictionary] = []
	var total_mass := 0.0
	var weighted_com := Vector3.ZERO
	var lowest_y := INF
	var lowest_center := Vector3.ZERO

	for bid_var in chunk_ids:
		var bid := str(bid_var)
		id_set[bid] = true
		block_ids.append(bid)
		var n: Dictionary = _nodes[bid]
		var m: float = float(n["mass"])
		var c: Vector3 = n["center"]
		total_mass += m
		weighted_com += c * m
		if c.y < lowest_y:
			lowest_y = c.y
			lowest_center = c
		blocks.append({
			"id": bid,
			"center": c,
			"size": n["size"],
			"color": n["color"],
			"material": n["material"],
			"tags": n["tags"],
			"is_collapsed": true,
			"block": n["block"],
			"mass": m,
			"explosion_radius": n["explosion_radius"],
			"explosion_damage": n["explosion_damage"],
		})

	var com: Vector3 = (weighted_com / total_mass) if total_mass > 0.001 else Vector3.ZERO

	# Pivot point: mean midpoint of snapped joints connecting this island to the
	# surviving structure; fallback to lowest-Y block edge if fully severed.
	var pivot_sum := Vector3.ZERO
	var pivot_cnt := 0
	for sj: Dictionary in snapped_joints:
		var a_in: bool = id_set.has(sj["a"])
		var b_in: bool = id_set.has(sj["b"])
		if a_in != b_in:
			pivot_sum += sj["midpoint"] as Vector3
			pivot_cnt += 1

	var pivot_point: Vector3
	if pivot_cnt > 0:
		pivot_point = pivot_sum / float(pivot_cnt)
	else:
		pivot_point = Vector3(lowest_center.x, lowest_y - 0.25, lowest_center.z)

	var lever_vec: Vector3 = com - pivot_point
	var raw_axis: Vector3 = lever_vec.cross(Vector3.DOWN)
	var tip_axis: Vector3
	if raw_axis.length_squared() > 0.0001:
		tip_axis = raw_axis.normalized()
	else:
		# Deterministic gentle horizontal tip axis when CoM is directly over pivot
		var h: float = float(absi(block_ids[0].hash()) % 360) * (PI / 180.0) if not block_ids.is_empty() else 0.0
		tip_axis = Vector3(cos(h), 0.0, sin(h)).normalized()

	return {
		"block_ids": block_ids,
		"blocks": blocks,
		"center_of_mass": com,
		"total_mass": total_mass,
		"pivot_point": pivot_point,
		"tip_axis": tip_axis,
	}


# =========================================================================
# Helpers
# =========================================================================

func _sever_node_joints(bid: String) -> void:
	if not _adj.has(bid):
		return
	for jid: int in _adj[bid]:
		_joints[jid]["intact"] = false
		_joints[jid]["stress_ratio"] = 0.0


func _collect_local_subgraph(centers: Array[Vector3], radius: float) -> Dictionary:
	var out: Dictionary = {}
	var r_vec := Vector3(radius, radius, radius)
	var r_sq := radius * radius
	for origin: Vector3 in centers:
		var box := AABB(origin - r_vec, r_vec * 2.0)
		var min_c := _cell_of(box.position)
		var max_c := _cell_of(box.end)
		for cx in range(min_c.x, max_c.x + 1):
			for cy in range(min_c.y, max_c.y + 1):
				for cz in range(min_c.z, max_c.z + 1):
					var key := Vector3i(cx, cy, cz)
					if not _spatial_grid.has(key):
						continue
					for bid: String in _spatial_grid[key]:
						if out.has(bid):
							continue
						var n: Dictionary = _nodes[bid]
						if not bool(n["alive"]):
							continue
						if (n["center"] as Vector3).distance_squared_to(origin) <= r_sq:
							out[bid] = true
	return out


func _all_alive_ids() -> Array[String]:
	var out: Array[String] = []
	for bid: String in _nodes:
		if bool(_nodes[bid]["alive"]):
			out.append(bid)
	return out


func _alive_keys_of(scope_set: Dictionary) -> Array[String]:
	var out: Array[String] = []
	for bid: String in scope_set:
		if _nodes.has(bid) and bool(_nodes[bid]["alive"]):
			out.append(bid)
	return out


func _grid_insert(bid: String, box: AABB) -> void:
	var expanded := box.grow(JOINT_TOLERANCE * 0.5)
	var min_c := _cell_of(expanded.position)
	var max_c := _cell_of(expanded.end)
	for cx in range(min_c.x, max_c.x + 1):
		for cy in range(min_c.y, max_c.y + 1):
			for cz in range(min_c.z, max_c.z + 1):
				var key := Vector3i(cx, cy, cz)
				if not _spatial_grid.has(key):
					_spatial_grid[key] = []
				(_spatial_grid[key] as Array).append(bid)


func _cell_of(p: Vector3) -> Vector3i:
	return Vector3i(
		int(floorf(p.x / SPATIAL_CELL_SIZE)),
		int(floorf(p.y / SPATIAL_CELL_SIZE)),
		int(floorf(p.z / SPATIAL_CELL_SIZE))
	)
