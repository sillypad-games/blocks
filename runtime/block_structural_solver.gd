class_name BlockStructuralSolver
extends RefCounted
## High-performance (<5 ms) loose-FEA structural stress-graph & progressive-fracture solver.
##
## Uses dense integer-indexed PackedArrays for all hot solver loops (binary min-heap
## cantilever Dijkstra, bottom-up tension snapping for hanging blocks, top-down
## load-flow + bending moment, Center-of-Mass overturning collapse) and scopes each
## solve to the affected building component(s).
##
## Thread-safe speculative cloning (`clone_local_subgraph`) shares immutable topology
## PackedArrays read-only and duplicates only mutable state via C++ memcpy (<0.1 ms)
## so WorkerThreadPool can pre-solve rocket impacts off the main thread while rockets fly.
##
## A solve can also be split in two so the main thread only pays for what it must show
## this frame: `begin_removal()` takes the blocks out and finds what falls at once, then
## `continue_fracture()` runs the progressive waves on a clone in a worker and
## `adopt_component_state()` brings the answer back. Each building component carries a
## version (`get_component_versions`), so work done ahead of time for one building stays
## valid while a different building changes.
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
const MAX_BASELINE_SCALE := 10.0
const FOOTING_MARGIN := 0.85
const MIN_SUPPORT_RATIO := 0.30
const TENSION_STRENGTH_FACTOR := 0.18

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

# Metadata / ID maps (read-only after setup)
var _node_count: int = 0
var _joint_count: int = 0
var _id_to_idx: Dictionary = {}
var _idx_to_id: PackedStringArray = PackedStringArray()
var _node_meta: Array[Dictionary] = []

# Dense immutable node geometry & structural properties (safe to share read-only with worker clones)
var _n_x: PackedFloat32Array = PackedFloat32Array()
var _n_y: PackedFloat32Array = PackedFloat32Array()
var _n_z: PackedFloat32Array = PackedFloat32Array()
var _n_min_x: PackedFloat32Array = PackedFloat32Array()
var _n_max_x: PackedFloat32Array = PackedFloat32Array()
var _n_min_y: PackedFloat32Array = PackedFloat32Array()
var _n_max_y: PackedFloat32Array = PackedFloat32Array()
var _n_min_z: PackedFloat32Array = PackedFloat32Array()
var _n_max_z: PackedFloat32Array = PackedFloat32Array()
var _n_mass: PackedFloat32Array = PackedFloat32Array()
var _n_init_cd: PackedFloat32Array = PackedFloat32Array()
var _n_glass: PackedByteArray = PackedByteArray()
var _n_static: PackedByteArray = PackedByteArray()
var _n_ground: PackedByteArray = PackedByteArray()
var _n_anchor: PackedByteArray = PackedByteArray()
var _n_ground_bearing: PackedByteArray = PackedByteArray()
var _n_comp_id: PackedInt32Array = PackedInt32Array()
var _n_adj: Array[PackedInt32Array] = []
# Static half of the load-flow sort key: (quarter-metre Y bucket << 47) | node index.
# The cantilever distance of the moment is OR-ed into bits 20..46 each solve.
var _n_sort_base: PackedInt64Array = PackedInt64Array()

# Dense immutable joint properties
var _j_a: PackedInt32Array = PackedInt32Array()
var _j_b: PackedInt32Array = PackedInt32Array()
var _j_vert: PackedByteArray = PackedByteArray()
var _j_glass: PackedByteArray = PackedByteArray()
var _j_comp_cap: PackedFloat32Array = PackedFloat32Array()
var _j_shear_cap: PackedFloat32Array = PackedFloat32Array()
var _j_tension_cap: PackedFloat32Array = PackedFloat32Array()
var _j_max_cant: PackedFloat32Array = PackedFloat32Array()
var _j_bscale: PackedFloat32Array = PackedFloat32Array()
var _j_mx: PackedFloat32Array = PackedFloat32Array()
var _j_my: PackedFloat32Array = PackedFloat32Array()
var _j_mz: PackedFloat32Array = PackedFloat32Array()

# Dense MUTABLE solver state (duplicated via C++ memcpy for worker clones!)
var _n_alive: PackedByteArray = PackedByteArray()
var _n_stress: PackedFloat32Array = PackedFloat32Array()
var _n_cd: PackedFloat32Array = PackedFloat32Array()
var _n_load: PackedFloat32Array = PackedFloat32Array()
var _n_moment: PackedFloat32Array = PackedFloat32Array()
var _j_intact: PackedByteArray = PackedByteArray()
var _j_tension: PackedByteArray = PackedByteArray()
var _j_stress: PackedFloat32Array = PackedFloat32Array()
var _j_load: PackedFloat32Array = PackedFloat32Array()
var _j_moment: PackedFloat32Array = PackedFloat32Array()

# Building component lookup (comp_id -> PackedInt32Array of member node indices + anchor neighbors)
var _comp_members: Array[PackedInt32Array] = []
var _comp_init_supports: PackedInt32Array = PackedInt32Array()

# Spatial hash (Vector3i -> PackedInt32Array of node indices)
var _spatial_grid: Dictionary = {}
# Whether this instance is a worker clone (skips Block Object refs in island dicts)
var _is_worker_clone: bool = false

# Bumped per building component whenever its alive / joint state changes. A solve done
# ahead of time on a clone is only adopted while its components still carry the
# versions they had when the clone was taken.
var _comp_version: PackedInt32Array = PackedInt32Array()
# Bumped on EVERY state change, whichever component. A clone records the value it was
# taken at; if it still matches, nothing at all moved and its arrays are taken whole.
var _state_serial: int = 0
var _clone_serial: int = -1
# Set from the main thread to make a worker's continue_fracture() stop between waves.
var _cancel_requested: bool = false

# Sort key layout (63 bits, always positive): Y bucket 16 | cantilever 27 | node index 20.
const _SORT_IDX_BITS := 20
const _SORT_IDX_MASK := 0xFFFFF
const _SORT_CD_MAX := 0x7FFFFFF
const _SORT_Y_SHIFT := 47


## Build the structural contact graph and calibrate resting dead-load equilibrium.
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

	# 1. Create dense node arrays
	_node_count = entries.size()
	_idx_to_id.resize(_node_count)
	_node_meta.resize(_node_count)
	_n_x.resize(_node_count)
	_n_y.resize(_node_count)
	_n_z.resize(_node_count)
	_n_min_x.resize(_node_count)
	_n_max_x.resize(_node_count)
	_n_min_y.resize(_node_count)
	_n_max_y.resize(_node_count)
	_n_min_z.resize(_node_count)
	_n_max_z.resize(_node_count)
	_n_mass.resize(_node_count)
	_n_init_cd.resize(_node_count)
	_n_glass.resize(_node_count)
	_n_static.resize(_node_count)
	_n_ground.resize(_node_count)
	_n_anchor.resize(_node_count)
	_n_ground_bearing.resize(_node_count)
	_n_comp_id.resize(_node_count)
	_n_sort_base.resize(_node_count)
	_n_alive.resize(_node_count)
	_n_stress.resize(_node_count)
	_n_cd.resize(_node_count)
	_n_load.resize(_node_count)
	_n_moment.resize(_node_count)

	var adj_lists: Array = []
	adj_lists.resize(_node_count)

	var idx := 0
	for bid_var in entries:
		var bid := str(bid_var)
		var raw: Dictionary = entries[bid_var]
		_id_to_idx[bid] = idx
		_idx_to_id[idx] = bid
		adj_lists[idx] = [] as Array[int]
		_init_node(idx, bid, raw)
		idx += 1

	# 2. Discover face-touching joints via spatial hash
	_build_joints(adj_lists)

	# Convert adjacency lists to compact PackedInt32Arrays
	_n_adj.resize(_node_count)
	for i in range(_node_count):
		_n_adj[i] = PackedInt32Array(adj_lists[i])

	# Compute ground-bearing flags (directly grounded OR vertical joint onto static anchor below)
	for i in range(_node_count):
		if _n_static[i] == 1:
			_n_ground_bearing[i] = 0
		elif _n_ground[i] == 1:
			_n_ground_bearing[i] = 1
		else:
			var gb := 0
			var my_y := _n_y[i]
			for jid in _n_adj[i]:
				if _j_vert[jid] == 0:
					continue
				var other := _j_b[jid] if _j_a[jid] == i else _j_a[jid]
				if _n_static[other] == 1 and _n_y[other] < my_y - 0.05:
					gb = 1
					break
			_n_ground_bearing[i] = gb

	# Partition into per-building components (excluding static plaza anchors)
	_index_initial_buildings()

	# 3. Initial dead-load equilibrium calibration
	var calibrate: bool = bool(config.get("calibrate_baseline", true))
	var all_indices := PackedInt32Array()
	all_indices.resize(_node_count)
	for i in range(_node_count):
		all_indices[i] = i
	var all_mask := PackedByteArray()
	all_mask.resize(_node_count)
	all_mask.fill(1)

	_compute_stress_dense(all_indices, all_mask, false)
	for i in range(_node_count):
		_n_init_cd[i] = _n_cd[i]
	if calibrate:
		_calibrate_baseline_scales(all_mask)
		_compute_stress_dense(all_indices, all_mask, true)


## Solve structural redistribution and progressive fracture after `removed_ids`
## are destroyed by a blast or external event. Everything in one call, on this thread.
func solve_after_removal(removed_ids: Array, opts: Dictionary = {}) -> Dictionary:
	var max_waves: int = maxi(int(opts.get("max_waves", _max_waves)), 0)
	var local_radius: float = maxf(float(opts.get("local_radius", _local_radius)), 4.0)

	var newly_removed := _apply_removal(removed_ids)
	if newly_removed.is_empty():
		return {
			"immediate_islands": [] as Array[Dictionary],
			"fracture_waves": [] as Array[Dictionary],
			"all_detached_ids": [] as Array[String],
			"stress_map": {} if _is_worker_clone else get_stress_map(),
		}

	# Scope strictly to the affected building component(s) (O(building_size) instead of whole map!)
	var scope_mask := PackedByteArray()
	scope_mask.resize(_node_count)
	var scope_list := _collect_affected_building_scope(newly_removed, local_radius, scope_mask)

	var all_detached_ids: Array[String] = []
	# Wave 0: Immediate disconnected islands (zero non-glass path to any base)
	var no_joints: Array[Dictionary] = []
	var immediate_islands := _detach_unsupported(scope_list, scope_mask, no_joints, all_detached_ids)
	# Waves 1 .. max_waves: Iterative progressive fracture
	var fracture_waves := _solve_fracture_waves(scope_list, scope_mask, max_waves, all_detached_ids)

	return {
		"immediate_islands": immediate_islands,
		"fracture_waves": fracture_waves,
		"all_detached_ids": all_detached_ids,
		"stress_map": {} if _is_worker_clone else get_stress_map(),
	}


## Stage 1 of a split solve, for the thread that must show the blast this frame: take
## `removed_ids` out and find what is disconnected at once (wave 0). The progressive
## waves are NOT solved here.
##
## Returns `immediate_islands`, `all_detached_ids`, `fracture_waves` (empty unless
## `complete`), `component_ids` (the building components the removal touched),
## `removed_count` and `complete`. When `complete` is false, clone this solver and run
## `continue_fracture(component_ids)` on the clone (a worker thread is the point), then
## `adopt_component_state()`. `complete` is true when there was nothing to remove, when
## `max_waves` is 0, or when the removed blocks belong to no tracked building: that last
## case falls back to a radius scope and is solved here in full.
func begin_removal(removed_ids: Array, opts: Dictionary = {}) -> Dictionary:
	var max_waves: int = maxi(int(opts.get("max_waves", _max_waves)), 0)
	var local_radius: float = maxf(float(opts.get("local_radius", _local_radius)), 4.0)
	var out := {
		"immediate_islands": [] as Array[Dictionary],
		"fracture_waves": [] as Array[Dictionary],
		"all_detached_ids": [] as Array[String],
		"component_ids": PackedInt32Array(),
		"removed_count": 0,
		"complete": true,
	}
	var newly_removed := _apply_removal(removed_ids)
	if newly_removed.is_empty():
		return out
	out["removed_count"] = newly_removed.size()

	var scope_mask := PackedByteArray()
	scope_mask.resize(_node_count)
	var scope_list := _collect_affected_building_scope(newly_removed, local_radius, scope_mask)
	var all_detached_ids: Array[String] = []
	var no_joints: Array[Dictionary] = []
	out["immediate_islands"] = _detach_unsupported(scope_list, scope_mask, no_joints, all_detached_ids)

	var comp_ids := _component_ids_of(newly_removed)
	out["component_ids"] = comp_ids
	if comp_ids.is_empty() or max_waves <= 0:
		out["fracture_waves"] = _solve_fracture_waves(scope_list, scope_mask, max_waves, all_detached_ids)
	else:
		out["complete"] = false
	out["all_detached_ids"] = all_detached_ids
	return out


## Stage 2 of a split solve: the progressive fracture waves for `component_ids`, from
## whatever state this solver is in. Meant to run on a clone taken right after
## `begin_removal()`, where it produces exactly the waves `solve_after_removal()` would
## have. Returns `fracture_waves`, `all_detached_ids` and `cancelled`.
func continue_fracture(component_ids: PackedInt32Array, opts: Dictionary = {}) -> Dictionary:
	var max_waves: int = maxi(int(opts.get("max_waves", _max_waves)), 0)
	var scope_mask := PackedByteArray()
	scope_mask.resize(_node_count)
	var scope_list := _scope_of_components(component_ids, scope_mask)
	var all_detached_ids: Array[String] = []
	var fracture_waves := _solve_fracture_waves(scope_list, scope_mask, max_waves, all_detached_ids)
	return {
		"fracture_waves": fracture_waves,
		"all_detached_ids": all_detached_ids,
		"cancelled": _cancel_requested,
	}


## Ask a continue_fracture() / solve_after_removal() running on another thread to stop
## at its next wave. Its result is then partial and must be thrown away.
func request_cancel() -> void:
	_cancel_requested = true


## The building components `block_ids` belong to (unknown and static blocks have none).
func component_ids_for_blocks(block_ids: Array) -> PackedInt32Array:
	var indices := PackedInt32Array()
	for id_var in block_ids:
		var bid := str(id_var)
		if _id_to_idx.has(bid):
			indices.append(int(_id_to_idx[bid]))
	return _component_ids_of(indices)


## The current version of each of `component_ids`, to compare later with
## `components_unchanged()`.
func get_component_versions(component_ids: PackedInt32Array) -> PackedInt32Array:
	var out := PackedInt32Array()
	out.resize(component_ids.size())
	for i in range(component_ids.size()):
		var cid := component_ids[i]
		out[i] = _comp_version[cid] if (cid >= 0 and cid < _comp_version.size()) else -1
	return out


## True while none of `component_ids` has changed since `versions` was read.
func components_unchanged(component_ids: PackedInt32Array, versions: PackedInt32Array) -> bool:
	if component_ids.size() != versions.size():
		return false
	for i in range(component_ids.size()):
		var cid := component_ids[i]
		if cid < 0 or cid >= _comp_version.size() or _comp_version[cid] != versions[i]:
			return false
	return true


func get_component_count() -> int:
	return _comp_members.size()


func _apply_removal(removed_ids: Array) -> PackedInt32Array:
	var newly_removed: PackedInt32Array = PackedInt32Array()
	for id_var in removed_ids:
		var bid := str(id_var)
		if not _id_to_idx.has(bid):
			continue
		var idx: int = int(_id_to_idx[bid])
		if _n_alive[idx] == 0:
			continue
		_n_alive[idx] = 0
		_n_stress[idx] = 0.0
		_n_load[idx] = 0.0
		_sever_node_joints(idx)
		newly_removed.append(idx)
	if not newly_removed.is_empty():
		var comp_ids := _component_ids_of(newly_removed)
		if comp_ids.is_empty():
			# No tracked building: the solve falls back to a radius scope that can reach
			# into any component nearby, so every component counts as changed.
			_touch_all_components()
		else:
			_touch_components(comp_ids)
	return newly_removed


func _touch_components(component_ids: PackedInt32Array) -> void:
	_state_serial += 1
	for cid in component_ids:
		if cid >= 0 and cid < _comp_version.size():
			_comp_version[cid] += 1


func _touch_all_components() -> void:
	_state_serial += 1
	for cid in range(_comp_version.size()):
		_comp_version[cid] += 1


# Find everything in scope that lost its path to a base, cut it into chunk-sized
# islands, and take those blocks out of the graph. `snapped_joints` are the joints that
# just broke (they place each island's pivot); empty for wave 0.
func _detach_unsupported(
	scope_list: PackedInt32Array,
	scope_mask: PackedByteArray,
	snapped_joints: Array[Dictionary],
	all_detached_ids: Array[String]
) -> Array[Dictionary]:
	var islands: Array[Dictionary] = []
	var comps := _find_disconnected_components_dense(scope_list, scope_mask)
	for comp_indices: PackedInt32Array in comps:
		var sub_chunks := _split_large_island_dense(comp_indices, _max_chunk_blocks)
		for chunk_indices: PackedInt32Array in sub_chunks:
			islands.append(_build_island_dict_dense(chunk_indices, snapped_joints))
			for ci in chunk_indices:
				all_detached_ids.append(_idx_to_id[ci])
				_n_alive[ci] = 0
				_n_stress[ci] = 0.0
				scope_mask[ci] = 0
				_sever_node_joints(ci)
	return islands


func _solve_fracture_waves(
	scope_list: PackedInt32Array,
	scope_mask: PackedByteArray,
	max_waves: int,
	all_detached_ids: Array[String]
) -> Array[Dictionary]:
	var fracture_waves: Array[Dictionary] = []
	var joint_seen := PackedInt32Array()
	joint_seen.resize(_joint_count)
	var stamp := 0
	# True while _n_stress / _j_stress describe exactly the graph as it stands.
	var stress_current := false

	for wave_idx in range(1, max_waves + 1):
		if _cancel_requested:
			return fracture_waves
		var alive_sub := _alive_in_scope(scope_list, scope_mask)
		if alive_sub.is_empty():
			stress_current = true
			break

		_compute_stress_dense(alive_sub, scope_mask, true)
		stress_current = true

		# Collect overloaded intact joints touching alive nodes in scope
		stamp += 1
		var overloaded := PackedInt32Array()
		var max_stress := 0.0
		for ni in alive_sub:
			for jid in _n_adj[ni]:
				if joint_seen[jid] == stamp:
					continue
				joint_seen[jid] = stamp
				if _j_intact[jid] == 0:
					continue
				var sr := _j_stress[jid]
				var is_g := (_j_glass[jid] == 1)
				if (not is_g and sr > 1.0) or (is_g and sr > 0.75):
					overloaded.append(jid)
					if not is_g and sr > max_stress:
						max_stress = sr

		if overloaded.is_empty():
			# Check global Center-of-Mass / support-footprint overturning on surviving structures
			var overturn_jids := _find_overturning_joints_dense(alive_sub)
			if overturn_jids.is_empty():
				break
			var overturn_snapped: Array[Dictionary] = []
			for jid in overturn_jids:
				if _j_intact[jid] == 0:
					continue
				_j_intact[jid] = 0
				_j_stress[jid] = 1.65
				overturn_snapped.append({
					"joint_id": jid,
					"a": _idx_to_id[_j_a[jid]],
					"b": _idx_to_id[_j_b[jid]],
					"midpoint": Vector3(_j_mx[jid], _j_my[jid], _j_mz[jid]),
					"stress_ratio": 1.65,
					"mode": "overturn",
				})
			if overturn_snapped.is_empty():
				break
			stress_current = false
			var ov_islands := _detach_unsupported(scope_list, scope_mask, overturn_snapped, all_detached_ids)
			fracture_waves.append({
				"wave_index": wave_idx,
				"delay_sec": _wave_delay_step * float(wave_idx),
				"snapped_joints": overturn_snapped,
				"detached_islands": ov_islands,
			})
			continue

		# Snap peak-stress band so fractures propagate outward in timed waves
		var snap_threshold: float = maxf(1.0, max_stress * 0.82)
		var snapped_joints: Array[Dictionary] = []
		for jid in overloaded:
			var sr := _j_stress[jid]
			var is_g := (_j_glass[jid] == 1)
			var is_t := (_j_tension[jid] == 1)
			var should_snap := (is_g and sr >= 0.75) or is_t or (not is_g and sr >= snap_threshold)
			if not should_snap:
				continue
			_j_intact[jid] = 0
			var mode: String = "glass" if is_g else ("tension" if is_t else ("compression" if _j_vert[jid] == 1 else "cantilever"))
			snapped_joints.append({
				"joint_id": jid,
				"a": _idx_to_id[_j_a[jid]],
				"b": _idx_to_id[_j_b[jid]],
				"midpoint": Vector3(_j_mx[jid], _j_my[jid], _j_mz[jid]),
				"stress_ratio": sr,
				"mode": mode,
			})

		if snapped_joints.is_empty():
			break

		stress_current = false
		var detached_islands := _detach_unsupported(scope_list, scope_mask, snapped_joints, all_detached_ids)
		fracture_waves.append({
			"wave_index": wave_idx,
			"delay_sec": _wave_delay_step * float(wave_idx),
			"snapped_joints": snapped_joints,
			"detached_islands": detached_islands,
		})

	# Final stress pass on surviving intact blocks for live Stress Vision. Skipped when
	# the last wave computed stress and then broke nothing: it would redo that same solve.
	if not stress_current and not _cancel_requested:
		var final_alive := _alive_in_scope(scope_list, scope_mask)
		if not final_alive.is_empty():
			_compute_stress_dense(final_alive, scope_mask, true)

	return fracture_waves


## Return live stress map for all alive destructible blocks (`block_id -> float [0.0..2.0]`).
func get_stress_map() -> Dictionary:
	var out: Dictionary = {}
	for i in range(_node_count):
		if _n_alive[i] == 0 or _n_static[i] == 1:
			continue
		out[_idx_to_id[i]] = clampf(_n_stress[i], 0.0, 2.0)
	return out


## Return live stress ratio `[0.0..2.0]` for a single block (0.0 if dead/unknown).
func get_block_stress(block_id: String) -> float:
	if not _id_to_idx.has(block_id):
		return 0.0
	var idx: int = int(_id_to_idx[block_id])
	if _n_alive[idx] == 0:
		return 0.0
	return clampf(_n_stress[idx], 0.0, 2.0)


func get_joint_count() -> int:
	return _joint_count


func get_intact_joint_count() -> int:
	var count := 0
	for j in range(_joint_count):
		if _j_intact[j] == 1:
			count += 1
	return count


## Inspect current equilibrium across all alive nodes & intact joints.
func validate_equilibrium() -> Dictionary:
	var max_stress := 0.0
	var overloaded := 0
	for j in range(_joint_count):
		if _j_intact[j] == 0:
			continue
		var sr := _j_stress[j]
		if sr > max_stress:
			max_stress = sr
		var is_g := (_j_glass[j] == 1)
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
	_touch_all_components()
	_n_alive.fill(1)
	_n_stress.fill(0.0)
	_n_load.fill(0.0)
	_n_moment.fill(0.0)
	_n_cd.fill(0.0)
	_j_intact.fill(1)
	_j_tension.fill(0)
	_j_stress.fill(0.0)
	_j_load.fill(0.0)
	_j_moment.fill(0.0)
	if _node_count > 0:
		var all_indices := PackedInt32Array()
		all_indices.resize(_node_count)
		for i in range(_node_count):
			all_indices[i] = i
		var all_mask := PackedByteArray()
		all_mask.resize(_node_count)
		all_mask.fill(1)
		_compute_stress_dense(all_indices, all_mask, true)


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
# Ultra-Fast (<0.1 ms) Thread-Safe Worker Clone via C++ PackedArray memcpy
# =========================================================================

## Create a thread-safe worker clone in < 0.1 ms by sharing immutable topology
## arrays read-only and duplicating ONLY mutable solver state via C++ memcpy.
func clone_local_subgraph(_center: Vector3, _radius: float = DEFAULT_LOCAL_RADIUS) -> BlockStructuralSolver:
	var clone := BlockStructuralSolver.new()
	clone._is_worker_clone = true
	clone._ground_y = _ground_y
	clone._local_radius = _local_radius
	clone._max_waves = _max_waves
	clone._max_chunk_blocks = _max_chunk_blocks
	clone._wave_delay_step = _wave_delay_step

	clone._node_count = _node_count
	clone._joint_count = _joint_count
	# Read-only topology & metadata references (never mutated after setup())
	clone._id_to_idx = _id_to_idx
	clone._idx_to_id = _idx_to_id
	clone._node_meta = _node_meta
	clone._n_x = _n_x
	clone._n_y = _n_y
	clone._n_z = _n_z
	clone._n_min_x = _n_min_x
	clone._n_max_x = _n_max_x
	clone._n_min_y = _n_min_y
	clone._n_max_y = _n_max_y
	clone._n_min_z = _n_min_z
	clone._n_max_z = _n_max_z
	clone._n_mass = _n_mass
	clone._n_init_cd = _n_init_cd
	clone._n_glass = _n_glass
	clone._n_static = _n_static
	clone._n_ground = _n_ground
	clone._n_anchor = _n_anchor
	clone._n_ground_bearing = _n_ground_bearing
	clone._n_comp_id = _n_comp_id
	clone._n_adj = _n_adj
	clone._j_a = _j_a
	clone._j_b = _j_b
	clone._j_vert = _j_vert
	clone._j_glass = _j_glass
	clone._j_comp_cap = _j_comp_cap
	clone._j_shear_cap = _j_shear_cap
	clone._j_tension_cap = _j_tension_cap
	clone._j_max_cant = _j_max_cant
	clone._j_bscale = _j_bscale
	clone._j_mx = _j_mx
	clone._j_my = _j_my
	clone._j_mz = _j_mz
	clone._n_sort_base = _n_sort_base
	clone._comp_members = _comp_members
	clone._comp_init_supports = _comp_init_supports
	clone._spatial_grid = _spatial_grid
	# The clone bumps its own copy; what it was cloned at is what adoption checks.
	clone._comp_version = _comp_version.duplicate()
	clone._state_serial = _state_serial
	clone._clone_serial = _state_serial

	# Mutable state duplicated via C++ memcpy (~0.02 ms total!)
	clone._n_alive = _n_alive.duplicate()
	clone._n_stress = _n_stress.duplicate()
	clone._n_cd = _n_cd.duplicate()
	clone._n_load = _n_load.duplicate()
	clone._n_moment = _n_moment.duplicate()
	clone._j_intact = _j_intact.duplicate()
	clone._j_tension = _j_tension.duplicate()
	clone._j_stress = _j_stress.duplicate()
	clone._j_load = _j_load.duplicate()
	clone._j_moment = _j_moment.duplicate()
	return clone


## Adopt a pre-solved worker clone onto the main-thread solver and hand back its result
## with main-thread `block` references re-attached.
##
## With `component_ids` (what the clone's solve touched), only those components are
## taken, so anything that changed elsewhere since the clone was made is kept. Without
## them the clone's state replaces this solver's whole (only right if nothing at all
## changed in between). `with_stress_map = false` leaves `stress_map` empty for callers
## that read stress through `get_stress_map()` when they need it (it is a 1 ms build).
func adopt_speculative_clone(
	spec_clone: BlockStructuralSolver,
	spec_result: Dictionary,
	component_ids: PackedInt32Array = PackedInt32Array(),
	with_stress_map: bool = true
) -> Dictionary:
	if component_ids.is_empty():
		_take_clone_arrays(spec_clone)
		_touch_all_components()
	else:
		adopt_component_state(spec_clone, component_ids)
	rehydrate_result(spec_result)
	spec_result["stress_map"] = get_stress_map() if with_stress_map else {}
	return spec_result


## Bring a clone's solved state for `component_ids` onto this solver and mark those
## components changed. The caller checks first, with `components_unchanged()`, that
## they still are what the clone started from.
func adopt_component_state(spec_clone: BlockStructuralSolver, component_ids: PackedInt32Array) -> void:
	if spec_clone._clone_serial == _state_serial:
		# Nothing here moved since the clone was taken: its arrays ARE the new state.
		_take_clone_arrays(spec_clone)
	else:
		for cid in component_ids:
			if cid < 0 or cid >= _comp_members.size():
				continue
			for ni in _comp_members[cid]:
				# Static anchors are shared between buildings and carry no solved state.
				if _n_static[ni] == 1:
					continue
				_n_alive[ni] = spec_clone._n_alive[ni]
				_n_stress[ni] = spec_clone._n_stress[ni]
				_n_cd[ni] = spec_clone._n_cd[ni]
				_n_load[ni] = spec_clone._n_load[ni]
				_n_moment[ni] = spec_clone._n_moment[ni]
				for jid in _n_adj[ni]:
					# Each joint once: from its `a` end, or from `b` when `a` is static.
					var ja := _j_a[jid]
					if ja != ni and _n_static[ja] == 0:
						continue
					_j_intact[jid] = spec_clone._j_intact[jid]
					_j_tension[jid] = spec_clone._j_tension[jid]
					_j_stress[jid] = spec_clone._j_stress[jid]
					_j_load[jid] = spec_clone._j_load[jid]
					_j_moment[jid] = spec_clone._j_moment[jid]
	_touch_components(component_ids)


## Re-attach main-thread `block` references inside the islands of a worker result
## (a worker clone leaves them null: Block objects stay on the main thread).
func rehydrate_result(result: Dictionary) -> void:
	for isl_var in result.get("immediate_islands", []):
		_rehydrate_island_blocks(isl_var as Dictionary)
	for w_var in result.get("fracture_waves", []):
		var w: Dictionary = w_var as Dictionary
		for isl_var in w.get("detached_islands", []):
			_rehydrate_island_blocks(isl_var as Dictionary)


func _take_clone_arrays(spec_clone: BlockStructuralSolver) -> void:
	_n_alive = spec_clone._n_alive
	_n_stress = spec_clone._n_stress
	_n_cd = spec_clone._n_cd
	_n_load = spec_clone._n_load
	_n_moment = spec_clone._n_moment
	_j_intact = spec_clone._j_intact
	_j_tension = spec_clone._j_tension
	_j_stress = spec_clone._j_stress
	_j_load = spec_clone._j_load
	_j_moment = spec_clone._j_moment


func _rehydrate_island_blocks(island: Dictionary) -> void:
	for b_var in island.get("blocks", []):
		if b_var is Dictionary:
			var bd: Dictionary = b_var as Dictionary
			var bid: String = str(bd.get("id", ""))
			if _id_to_idx.has(bid):
				var idx: int = int(_id_to_idx[bid])
				bd["block"] = _node_meta[idx]["block"]


# =========================================================================
# Internal Graph Construction & Calibration
# =========================================================================

func _clear() -> void:
	_node_count = 0
	_joint_count = 0
	_id_to_idx.clear()
	_idx_to_id.clear()
	_node_meta.clear()
	_n_adj.clear()
	_comp_members.clear()
	_comp_init_supports.clear()
	_comp_version.clear()
	_state_serial = 0
	_clone_serial = -1
	_cancel_requested = false
	_spatial_grid.clear()


func _init_node(idx: int, bid: String, raw: Dictionary) -> void:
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

	_n_x[idx] = center.x
	_n_y[idx] = center.y
	_n_z[idx] = center.z
	_n_min_x[idx] = aabb.position.x
	_n_max_x[idx] = aabb.end.x
	_n_min_y[idx] = aabb.position.y
	_n_max_y[idx] = aabb.end.y
	_n_min_z[idx] = aabb.position.z
	_n_max_z[idx] = aabb.end.z
	_n_mass[idx] = mass
	_n_init_cd[idx] = 0.0
	_n_glass[idx] = 1 if is_glass else 0
	_n_static[idx] = 1 if is_static_anchor else 0
	_n_ground[idx] = 1 if is_ground_supported else 0
	_n_anchor[idx] = 1 if is_base else 0
	_n_ground_bearing[idx] = 0
	_n_comp_id[idx] = -1
	# Read Y back from the float32 array so the bucket matches what the solver compares.
	_n_sort_base[idx] = (clampi(int(roundf(_n_y[idx] * 4.0)) + 32768, 0, 65535) << _SORT_Y_SHIFT) | idx
	_n_alive[idx] = 1
	_n_stress[idx] = 0.0
	_n_cd[idx] = 0.0
	_n_load[idx] = 0.0
	_n_moment[idx] = 0.0

	_node_meta[idx] = {
		"size": size,
		"material": mat,
		"color": color,
		"tags": tags.duplicate(),
		"block": blk,
		"profile": profile,
		"explosion_radius": float(raw.get("explosion_radius", 5.5)),
		"explosion_damage": float(raw.get("explosion_damage", 120.0)),
	}

	_grid_insert(idx, aabb)


func _build_joints(adj_lists: Array) -> void:
	var tested: Dictionary = {}
	var tmp_a: Array[int] = []
	var tmp_b: Array[int] = []
	var tmp_vert: Array[int] = []
	var tmp_glass: Array[int] = []
	var tmp_cc: Array[float] = []
	var tmp_sc: Array[float] = []
	var tmp_tc: Array[float] = []
	var tmp_mc: Array[float] = []
	var tmp_mx: Array[float] = []
	var tmp_my: Array[float] = []
	var tmp_mz: Array[float] = []

	for cell_key in _spatial_grid:
		var bucket: Array = _spatial_grid[cell_key]
		var n := bucket.size()
		for i in range(n):
			var ia: int = bucket[i]
			for j in range(i + 1, n):
				var ib: int = bucket[j]
				var lo: int = mini(ia, ib)
				var hi: int = maxi(ia, ib)
				var pair_key: int = (lo << 20) | hi
				if tested.has(pair_key):
					continue
				tested[pair_key] = true

				if _n_static[ia] == 1 and _n_static[ib] == 1:
					continue

				var ox: float = minf(_n_max_x[ia], _n_max_x[ib]) - maxf(_n_min_x[ia], _n_min_x[ib])
				if ox < -JOINT_TOLERANCE:
					continue
				var oy: float = minf(_n_max_y[ia], _n_max_y[ib]) - maxf(_n_min_y[ia], _n_min_y[ib])
				if oy < -JOINT_TOLERANCE:
					continue
				var oz: float = minf(_n_max_z[ia], _n_max_z[ib]) - maxf(_n_min_z[ia], _n_min_z[ib])
				if oz < -JOINT_TOLERANCE:
					continue

				var contact_axis := 0
				var min_o := ox
				if oy < min_o:
					min_o = oy
					contact_axis = 1
				if oz < min_o:
					contact_axis = 2

				var p1: float = oy if contact_axis == 0 else (oz if contact_axis == 1 else ox)
				var p2: float = oz if contact_axis == 0 else (ox if contact_axis == 1 else oy)
				if p1 < MIN_FACE_OVERLAP or p2 < MIN_FACE_OVERLAP:
					continue

				var area_factor: float = sqrt(clampf(p1 * p2, 0.18, 6.0))
				var dx := _n_x[ib] - _n_x[ia]
				var dy := _n_y[ib] - _n_y[ia]
				var dz := _n_z[ib] - _n_z[ia]
				var dlen := sqrt(dx * dx + dy * dy + dz * dz)
				var ay: float = absf(dy / dlen) if dlen > 0.0001 else 1.0
				var is_vertical: bool = (contact_axis == 1) or (ay >= 0.62)

				var pa: Dictionary = _node_meta[ia]["profile"]
				var pb: Dictionary = _node_meta[ib]["profile"]
				var is_glass: bool = (_n_glass[ia] == 1) or (_n_glass[ib] == 1)

				var comp_cap: float
				var shear_cap: float
				var tension_cap: float
				var max_cant: float
				if _n_static[ia] == 1:
					comp_cap = float(pb["compression_cap"]) * area_factor
					shear_cap = float(pb["shear_cap"]) * area_factor
					tension_cap = float(pb.get("tension_cap", pb["shear_cap"])) * area_factor * TENSION_STRENGTH_FACTOR
					max_cant = float(pb["max_cantilever_m"])
				elif _n_static[ib] == 1:
					comp_cap = float(pa["compression_cap"]) * area_factor
					shear_cap = float(pa["shear_cap"]) * area_factor
					tension_cap = float(pa.get("tension_cap", pa["shear_cap"])) * area_factor * TENSION_STRENGTH_FACTOR
					max_cant = float(pa["max_cantilever_m"])
				else:
					comp_cap = minf(float(pa["compression_cap"]), float(pb["compression_cap"])) * area_factor
					shear_cap = minf(float(pa["shear_cap"]), float(pb["shear_cap"])) * area_factor
					tension_cap = minf(float(pa.get("tension_cap", pa["shear_cap"])), float(pb.get("tension_cap", pb["shear_cap"]))) * area_factor * TENSION_STRENGTH_FACTOR
					max_cant = minf(float(pa["max_cantilever_m"]), float(pb["max_cantilever_m"]))

				var jid := tmp_a.size()
				tmp_a.append(ia)
				tmp_b.append(ib)
				tmp_vert.append(1 if is_vertical else 0)
				tmp_glass.append(1 if is_glass else 0)
				tmp_cc.append(maxf(comp_cap, 0.1))
				tmp_sc.append(maxf(shear_cap, 0.1))
				tmp_tc.append(maxf(tension_cap, 0.5))
				tmp_mc.append(maxf(max_cant, 0.1))
				tmp_mx.append(0.5 * (maxf(_n_min_x[ia], _n_min_x[ib]) + minf(_n_max_x[ia], _n_max_x[ib])))
				tmp_my.append(0.5 * (maxf(_n_min_y[ia], _n_min_y[ib]) + minf(_n_max_y[ia], _n_max_y[ib])))
				tmp_mz.append(0.5 * (maxf(_n_min_z[ia], _n_min_z[ib]) + minf(_n_max_z[ia], _n_max_z[ib])))
				(adj_lists[ia] as Array).append(jid)
				(adj_lists[ib] as Array).append(jid)

	_joint_count = tmp_a.size()
	_j_a = PackedInt32Array(tmp_a)
	_j_b = PackedInt32Array(tmp_b)
	_j_vert = PackedByteArray(tmp_vert)
	_j_glass = PackedByteArray(tmp_glass)
	_j_comp_cap = PackedFloat32Array(tmp_cc)
	_j_shear_cap = PackedFloat32Array(tmp_sc)
	_j_tension_cap = PackedFloat32Array(tmp_tc)
	_j_max_cant = PackedFloat32Array(tmp_mc)
	_j_mx = PackedFloat32Array(tmp_mx)
	_j_my = PackedFloat32Array(tmp_my)
	_j_mz = PackedFloat32Array(tmp_mz)

	_j_bscale.resize(_joint_count)
	_j_bscale.fill(1.0)
	_j_intact.resize(_joint_count)
	_j_intact.fill(1)
	_j_tension.resize(_joint_count)
	_j_tension.fill(0)
	_j_stress.resize(_joint_count)
	_j_stress.fill(0.0)
	_j_load.resize(_joint_count)
	_j_load.fill(0.0)
	_j_moment.resize(_joint_count)
	_j_moment.fill(0.0)


func _index_initial_buildings() -> void:
	_comp_members.clear()
	_comp_init_supports.clear()
	_n_comp_id.fill(-1)

	for i in range(_node_count):
		if _n_comp_id[i] != -1 or _n_static[i] == 1:
			continue
		var cid := _comp_members.size()
		var queue: Array[int] = [i]
		_n_comp_id[i] = cid
		var head := 0
		var support_cnt := 0
		var members: Array[int] = []
		var static_touching: Dictionary = {}

		while head < queue.size():
			var cur: int = queue[head]
			head += 1
			members.append(cur)
			if _n_glass[cur] == 0 and _n_ground_bearing[cur] == 1:
				support_cnt += 1
			for jid in _n_adj[cur]:
				var nb := _j_b[jid] if _j_a[jid] == cur else _j_a[jid]
				if _n_static[nb] == 1:
					static_touching[nb] = true
					continue
				if _n_comp_id[nb] != -1:
					continue
				_n_comp_id[nb] = cid
				queue.append(nb)

		for s_idx in static_touching:
			members.append(int(s_idx))

		_comp_members.append(PackedInt32Array(members))
		_comp_init_supports.append(support_cnt)

	_comp_version.resize(_comp_members.size())
	_comp_version.fill(0)


func _calibrate_baseline_scales(all_mask: PackedByteArray) -> void:
	var all_list := PackedInt32Array()
	all_list.resize(_node_count)
	for i in range(_node_count):
		all_list[i] = i
	var supported := _find_supported_mask_dense(all_list, all_mask)

	for jid in range(_joint_count):
		if _j_intact[jid] == 0:
			continue
		if supported[_j_a[jid]] == 0 or supported[_j_b[jid]] == 0:
			continue
		var raw_sr := _j_stress[jid]
		var is_g := (_j_glass[jid] == 1)
		var trigger: float = 0.42 if is_g else CALIBRATION_TRIGGER
		var target: float = 0.38 if is_g else CALIBRATION_TARGET
		if raw_sr > trigger:
			_j_bscale[jid] = clampf(raw_sr / target, 1.0, MAX_BASELINE_SCALE)


# =========================================================================
# Core Dense Stress Solver (O(building) PackedArrays — ~1 ms per wave!)
# =========================================================================

func _compute_stress_dense(alive_ids: PackedInt32Array, scope_mask: PackedByteArray, use_baseline_scale: bool) -> void:
	var n_alive := alive_ids.size()
	if n_alive == 0:
		return

	# Reset per-solve state for nodes and incident joints
	var touched_joints := PackedInt32Array()
	var j_touched := PackedByteArray()
	j_touched.resize(_joint_count)

	for k in range(n_alive):
		var ni := alive_ids[k]
		_n_cd[ni] = INF
		_n_load[ni] = _n_mass[ni]
		_n_moment[ni] = 0.0
		_n_stress[ni] = 0.0
		for jid in _n_adj[ni]:
			if j_touched[jid] == 0:
				j_touched[jid] = 1
				touched_joints.append(jid)
				_j_stress[jid] = 0.0
				_j_load[jid] = 0.0
				_j_moment[jid] = 0.0
				_j_tension[jid] = 0

	# Step A.1: Pure vertical compression chains from bases (cantilever_dist = 0)
	var vert_q: Array[int] = []
	var has_vert := PackedByteArray()
	has_vert.resize(_node_count)

	for k in range(n_alive):
		var ni := alive_ids[k]
		if _n_anchor[ni] == 1:
			_n_cd[ni] = 0.0
			has_vert[ni] = 1
			vert_q.append(ni)
			continue
		if _n_glass[ni] == 0:
			for jid in _n_adj[ni]:
				if _j_intact[jid] == 0 or _j_glass[jid] == 1:
					continue
				var other := _j_b[jid] if _j_a[jid] == ni else _j_a[jid]
				if scope_mask[other] == 0 and _n_alive[other] == 1:
					_n_cd[ni] = 0.0
					has_vert[ni] = 1
					vert_q.append(ni)
					break

	var q_head := 0
	while q_head < vert_q.size():
		var cur: int = vert_q[q_head]
		q_head += 1
		var cur_y := _n_y[cur]
		for jid in _n_adj[cur]:
			if _j_intact[jid] == 0 or _j_glass[jid] == 1 or _j_vert[jid] == 0:
				continue
			var nb := _j_b[jid] if _j_a[jid] == cur else _j_a[jid]
			if scope_mask[nb] == 0 or has_vert[nb] == 1 or _n_alive[nb] == 0 or _n_glass[nb] == 1:
				continue
			if _n_y[nb] > cur_y + 0.05:
				_n_cd[nb] = 0.0
				has_vert[nb] = 1
				vert_q.append(nb)

	# Step A.2: Dijkstra over cantilever distance (integer node indices only!).
	# Every vertical-chain node sits at distance 0, the smallest there is, so those are
	# settled straight off the list; only cantilevered nodes go through the binary heap.
	var heap_idx := PackedInt32Array()
	var heap_d := PackedFloat32Array()
	var settled := PackedByteArray()
	settled.resize(_node_count)
	var src_n := vert_q.size()
	for si in range(src_n):
		settled[vert_q[si]] = 1
	var src_i := 0
	while true:
		var cur: int
		if src_i < src_n:
			cur = vert_q[src_i]
			src_i += 1
		elif not heap_idx.is_empty():
			cur = _heap_pop_i(heap_idx, heap_d)
			if settled[cur] == 1:
				continue
			settled[cur] = 1
		else:
			break
		var cx := _n_x[cur]
		var cy := _n_y[cur]
		var cz := _n_z[cur]
		var cur_d := _n_cd[cur]

		for jid in _n_adj[cur]:
			if _j_intact[jid] == 0 or _j_glass[jid] == 1:
				continue
			var nb := _j_b[jid] if _j_a[jid] == cur else _j_a[jid]
			if scope_mask[nb] == 0 or settled[nb] == 1 or _n_alive[nb] == 0 or _n_glass[nb] == 1:
				continue
			var step: float
			if _j_vert[jid] == 1:
				step = 0.0 if _n_y[nb] > cy + 0.05 else 0.45
			else:
				var ddx := _n_x[nb] - cx
				var ddz := _n_z[nb] - cz
				step = maxf(sqrt(ddx * ddx + ddz * ddz), 0.25)
			var cand_d := cur_d + step
			if cand_d < _n_cd[nb] - 0.0001:
				_n_cd[nb] = cand_d
				_heap_push_i(heap_idx, heap_d, nb, cand_d)

	# Step B.0: Bottom-up tension pass for hanging blocks (kills floating green stalactites!)
	# Order: ascending Y (quarter-metre buckets), then ascending cantilever distance.
	# Iterated forward for the bottom-up tension pass and backward for top-down flow.
	# Each node's key is one int64 (Y bucket | cantilever | index), so the sort is the
	# engine's own, with no script comparator; equal keys cannot happen (the index is in).
	var keys := PackedInt64Array()
	keys.resize(n_alive)
	var dyn_count := 0
	for k in range(n_alive):
		var ni := alive_ids[k]
		if _n_static[ni] == 1 or _n_ground[ni] == 1 or _n_glass[ni] == 1:
			continue
		var cd_now := _n_cd[ni]
		var cd_q: int = _SORT_CD_MAX if cd_now >= 2000.0 else int(cd_now * 65536.0)
		keys[dyn_count] = _n_sort_base[ni] | (cd_q << _SORT_IDX_BITS)
		dyn_count += 1
	keys.resize(dyn_count)
	keys.sort()
	var dyn_nodes := PackedInt32Array()
	dyn_nodes.resize(dyn_count)
	for k in range(dyn_count):
		dyn_nodes[k] = keys[k] & _SORT_IDX_MASK

	var hanging := PackedByteArray()
	hanging.resize(_node_count)
	var up_jids := PackedInt32Array()
	var up_others := PackedInt32Array()
	var up_w := PackedFloat32Array()

	for ni in dyn_nodes:
		var my_y := _n_y[ni]
		var my_cd := _n_cd[ni]
		var has_support := false
		up_jids.clear()
		up_others.clear()
		up_w.clear()

		for jid in _n_adj[ni]:
			if _j_intact[jid] == 0 or _j_glass[jid] == 1:
				continue
			var other := _j_b[jid] if _j_a[jid] == ni else _j_a[jid]
			if _n_alive[other] == 0:
				continue
			var other_cd: float = _n_cd[other] if scope_mask[other] == 1 else 0.0
			var other_y := _n_y[other]
			if _j_vert[jid] == 1 and other_y < my_y - 0.05 and other_cd <= my_cd + 0.05:
				has_support = true
				break
			elif _j_vert[jid] == 0 and other_cd < my_cd - 0.05:
				has_support = true
				break
			elif _j_vert[jid] == 1 and other_y > my_y + 0.05 and other_cd < my_cd - 0.05:
				up_jids.append(jid)
				up_others.append(other)
				up_w.append(_j_tension_cap[jid])

		if has_support or up_jids.is_empty():
			continue

		hanging[ni] = 1
		var my_hload := _n_load[ni]
		var tw := 0.0
		for u in range(up_w.size()):
			tw += up_w[u]
		var inv_tw := 1.0 / maxf(tw, 0.01)
		for u in range(up_jids.size()):
			var jid := up_jids[u]
			var other := up_others[u]
			var share := my_hload * (up_w[u] * inv_tw)
			_j_load[jid] += share
			_j_tension[jid] = 1
			if scope_mask[other] == 1 and _n_static[other] == 0:
				_n_load[other] += share
			var t_sr := _j_load[jid] / _j_tension_cap[jid]
			if t_sr > _j_stress[jid]:
				_j_stress[jid] = t_sr

	# Step B.1: Top-down load flow (reverse of dyn_nodes == descending Y, descending cantilever_dist!)
	var v_jids := PackedInt32Array()
	var v_others := PackedInt32Array()
	var v_w := PackedFloat32Array()
	var h_jids := PackedInt32Array()
	var h_others := PackedInt32Array()
	var h_w := PackedFloat32Array()

	for rev_i in range(dyn_count - 1, -1, -1):
		var ni: int = dyn_nodes[rev_i]
		if hanging[ni] == 1:
			continue
		var my_y := _n_y[ni]
		var my_cd := _n_cd[ni]
		var my_load := _n_load[ni]
		var my_moment := _n_moment[ni]
		var my_x := _n_x[ni]
		var my_z := _n_z[ni]

		v_jids.clear()
		v_others.clear()
		v_w.clear()
		h_jids.clear()
		h_others.clear()
		h_w.clear()

		for jid in _n_adj[ni]:
			if _j_intact[jid] == 0 or _j_glass[jid] == 1:
				continue
			var other := _j_b[jid] if _j_a[jid] == ni else _j_a[jid]
			if _n_alive[other] == 0:
				continue
			var other_cd: float = _n_cd[other] if scope_mask[other] == 1 else 0.0
			var other_y := _n_y[other]
			if _j_vert[jid] == 1 and other_y < my_y - 0.05 and other_cd <= my_cd + 0.05:
				v_jids.append(jid)
				v_others.append(other)
				v_w.append(_j_comp_cap[jid])
			elif _j_vert[jid] == 0 and other_cd < my_cd - 0.05:
				h_jids.append(jid)
				h_others.append(other)
				h_w.append(_j_shear_cap[jid])

		var use_v := false
		var use_h := false
		var v_scale := 1.0
		if my_cd <= 0.01 and not v_jids.is_empty():
			use_v = true
		elif not v_jids.is_empty() and not h_jids.is_empty():
			use_v = true
			use_h = true
			v_scale = 0.55
		elif not v_jids.is_empty():
			use_v = true
		elif not h_jids.is_empty():
			use_h = true
		else:
			continue

		var total_w := 0.0
		if use_v:
			for k in range(v_w.size()):
				total_w += v_w[k] * v_scale
		if use_h:
			for k in range(h_w.size()):
				total_w += h_w[k]
		var inv_tw := 1.0 / maxf(total_w, 0.01)

		if use_v:
			for k in range(v_jids.size()):
				var frac := (v_w[k] * v_scale) * inv_tw
				var share := my_load * frac
				var jid := v_jids[k]
				var other := v_others[k]
				_j_load[jid] += share
				_j_moment[jid] += my_moment * frac
				if scope_mask[other] == 1 and _n_static[other] == 0 and _n_ground[other] == 0:
					_n_load[other] += share
				var sc: float = _j_bscale[jid] if use_baseline_scale else 1.0
				var sr := (_j_load[jid] / _j_comp_cap[jid]) / sc
				if sr > _j_stress[jid]:
					_j_stress[jid] = sr

		if use_h:
			var init_cd := _n_init_cd[ni]
			var lever := 1.0 + maxf(my_cd, 0.5) * 0.45
			for k in range(h_jids.size()):
				var frac := h_w[k] * inv_tw
				var share := my_load * frac
				var jid := h_jids[k]
				var other := h_others[k]
				_j_load[jid] += share
				var ddx := my_x - _n_x[other]
				var ddz := my_z - _n_z[other]
				var step_h := maxf(sqrt(ddx * ddx + ddz * ddz), 0.35)
				var tm := my_moment * frac + share * step_h
				_j_moment[jid] += tm
				if scope_mask[other] == 1 and _n_static[other] == 0 and _n_ground[other] == 0:
					_n_load[other] += share
					_n_moment[other] += tm
				var sc: float = _j_bscale[jid] if use_baseline_scale else 1.0
				var load_sr := ((_j_load[jid] * lever + _j_moment[jid] * 0.90) / _j_shear_cap[jid]) / sc
				var max_c := _j_max_cant[jid]
				var cant_sr := 0.0
				if use_baseline_scale and my_cd > init_cd + 0.45:
					cant_sr = my_cd / maxf(max_c, init_cd + 0.45)
				elif not use_baseline_scale and my_cd > max_c:
					cant_sr = my_cd / max_c
				var sr := maxf(load_sr, cant_sr)
				if sr > _j_stress[jid]:
					_j_stress[jid] = sr

	# Update non-glass node stress from incident intact joints
	for k in range(n_alive):
		var ni := alive_ids[k]
		if _n_glass[ni] == 1:
			continue
		var max_s := 0.0
		for jid in _n_adj[ni]:
			if _j_intact[jid] == 0 or _j_glass[jid] == 1:
				continue
			var sr := _j_stress[jid]
			if sr > max_s:
				max_s = sr
		_n_stress[ni] = clampf(max_s, 0.0, 2.0)

	# Glass panes shatter when framing blocks experience severe strain
	for jid in touched_joints:
		if _j_intact[jid] == 0 or _j_glass[jid] == 0:
			continue
		var ia := _j_a[jid]
		var ib := _j_b[jid]
		var frame_s := maxf(0.0 if _n_glass[ia] == 1 else _n_stress[ia], 0.0 if _n_glass[ib] == 1 else _n_stress[ib])
		var sc: float = _j_bscale[jid] if use_baseline_scale else 1.0
		_j_stress[jid] = (frame_s * 0.95) / sc

	for k in range(n_alive):
		var ni := alive_ids[k]
		if _n_glass[ni] == 0:
			continue
		var max_gs := 0.0
		for jid in _n_adj[ni]:
			if _j_intact[jid] == 0:
				continue
			max_gs = maxf(max_gs, _j_stress[jid])
		_n_stress[ni] = clampf(max_gs, 0.0, 2.0)


# =========================================================================
# Center-of-Mass / Support-Footprint Overturning Instability Check
# =========================================================================

func _find_overturning_joints_dense(alive_sub: PackedInt32Array) -> PackedInt32Array:
	var visited := PackedByteArray()
	visited.resize(_node_count)
	var snap_seen := PackedByteArray()
	snap_seen.resize(_joint_count)
	var snap_jids := PackedInt32Array()

	for k in range(alive_sub.size()):
		var start := alive_sub[k]
		if visited[start] == 1 or _n_alive[start] == 0 or _n_static[start] == 1 or _n_glass[start] == 1:
			continue

		var comp: Array[int] = [start]
		visited[start] = 1
		var head := 0
		var orig_cid := _n_comp_id[start]
		while head < comp.size():
			var cur: int = comp[head]
			head += 1
			for jid in _n_adj[cur]:
				if _j_intact[jid] == 0 or _j_glass[jid] == 1:
					continue
				var nb := _j_b[jid] if _j_a[jid] == cur else _j_a[jid]
				if visited[nb] == 1 or _n_alive[nb] == 0 or _n_static[nb] == 1 or _n_glass[nb] == 1:
					continue
				visited[nb] = 1
				comp.append(nb)

		if comp.size() < 8:
			continue

		var min_sx := INF
		var max_sx := -INF
		var min_sz := INF
		var max_sz := -INF
		var support_blocks: Array[int] = []
		var elev_mass := 0.0
		var com_x := 0.0
		var com_z := 0.0
		var max_y := -INF

		for ci in comp:
			max_y = maxf(max_y, _n_max_y[ci])
			if _n_ground_bearing[ci] == 1:
				support_blocks.append(ci)
				min_sx = minf(min_sx, _n_min_x[ci])
				max_sx = maxf(max_sx, _n_max_x[ci])
				min_sz = minf(min_sz, _n_min_z[ci])
				max_sz = maxf(max_sz, _n_max_z[ci])
			if _n_y[ci] > _ground_y + 1.5:
				var m := _n_mass[ci]
				elev_mass += m
				com_x += _n_x[ci] * m
				com_z += _n_z[ci] * m

		if support_blocks.is_empty() or elev_mass <= 1.0 or (max_y - _ground_y) < 3.0:
			continue

		com_x /= elev_mass
		com_z /= elev_mass

		var com_outside: bool = (
			com_x < min_sx - FOOTING_MARGIN
			or com_x > max_sx + FOOTING_MARGIN
			or com_z < min_sz - FOOTING_MARGIN
			or com_z > max_sz + FOOTING_MARGIN
		)
		var orig_supports: int = _comp_init_supports[orig_cid] if (orig_cid >= 0 and orig_cid < _comp_init_supports.size()) else support_blocks.size()
		var min_req: int = maxi(2, int(ceilf(float(orig_supports) * MIN_SUPPORT_RATIO)))
		var support_loss: bool = (orig_supports >= 4) and (support_blocks.size() < min_req)

		if not com_outside and not support_loss:
			continue

		for sbi in support_blocks:
			var sy := _n_y[sbi]
			for jid in _n_adj[sbi]:
				if snap_seen[jid] == 1 or _j_intact[jid] == 0:
					continue
				var other := _j_b[jid] if _j_a[jid] == sbi else _j_a[jid]
				if _n_static[other] == 1:
					continue
				if _n_y[other] > sy + 0.05 or _j_vert[jid] == 0:
					snap_seen[jid] = 1
					snap_jids.append(jid)

	return snap_jids


# =========================================================================
# Disconnected Components, Splitting & Island Construction (Dense)
# =========================================================================

func _find_supported_mask_dense(scope_list: PackedInt32Array, scope_mask: PackedByteArray) -> PackedByteArray:
	var supported := PackedByteArray()
	supported.resize(_node_count)
	var queue: Array[int] = []

	for ni in scope_list:
		if scope_mask[ni] == 0 or _n_alive[ni] == 0:
			continue
		if _n_anchor[ni] == 1:
			supported[ni] = 1
			queue.append(ni)
			continue
		if _n_glass[ni] == 0:
			for jid in _n_adj[ni]:
				if _j_intact[jid] == 0 or _j_glass[jid] == 1:
					continue
				var other := _j_b[jid] if _j_a[jid] == ni else _j_a[jid]
				if scope_mask[other] == 0 and _n_alive[other] == 1:
					supported[ni] = 1
					queue.append(ni)
					break

	var head := 0
	while head < queue.size():
		var cur: int = queue[head]
		head += 1
		for jid in _n_adj[cur]:
			if _j_intact[jid] == 0 or _j_glass[jid] == 1:
				continue
			var nb := _j_b[jid] if _j_a[jid] == cur else _j_a[jid]
			if scope_mask[nb] == 0 or supported[nb] == 1 or _n_alive[nb] == 0 or _n_glass[nb] == 1:
				continue
			supported[nb] = 1
			queue.append(nb)

	# Glass attached to a supported non-glass frame (up to 2 hops)
	var glass_frontier: Array[int] = []
	for cur in queue:
		for jid in _n_adj[cur]:
			if _j_intact[jid] == 0 or _j_glass[jid] == 0:
				continue
			var nb := _j_b[jid] if _j_a[jid] == cur else _j_a[jid]
			if scope_mask[nb] == 1 and supported[nb] == 0 and _n_alive[nb] == 1 and _n_glass[nb] == 1:
				supported[nb] = 1
				glass_frontier.append(nb)

	for g in glass_frontier:
		for jid in _n_adj[g]:
			if _j_intact[jid] == 0:
				continue
			var nb := _j_b[jid] if _j_a[jid] == g else _j_a[jid]
			if scope_mask[nb] == 1 and supported[nb] == 0 and _n_alive[nb] == 1 and _n_glass[nb] == 1:
				supported[nb] = 1

	return supported


func _find_disconnected_components_dense(scope_list: PackedInt32Array, scope_mask: PackedByteArray) -> Array:
	var supported := _find_supported_mask_dense(scope_list, scope_mask)
	var visited := PackedByteArray()
	visited.resize(_node_count)
	var components: Array = []

	for ni in scope_list:
		if scope_mask[ni] == 0 or supported[ni] == 1 or visited[ni] == 1 or _n_alive[ni] == 0 or _n_anchor[ni] == 1:
			continue
		var comp: Array[int] = [ni]
		visited[ni] = 1
		var head := 0
		while head < comp.size():
			var cur: int = comp[head]
			head += 1
			for jid in _n_adj[cur]:
				if _j_intact[jid] == 0:
					continue
				var nb := _j_b[jid] if _j_a[jid] == cur else _j_a[jid]
				if scope_mask[nb] == 0 or supported[nb] == 1 or visited[nb] == 1 or _n_alive[nb] == 0 or _n_anchor[nb] == 1:
					continue
				visited[nb] = 1
				comp.append(nb)
		if not comp.is_empty():
			components.append(PackedInt32Array(comp))

	return components


func _split_large_island_dense(indices: PackedInt32Array, max_blocks: int) -> Array:
	if indices.size() <= max_blocks:
		return [indices]

	var min_x := INF
	var max_x := -INF
	var min_y := INF
	var max_y := -INF
	var min_z := INF
	var max_z := -INF
	for ni in indices:
		min_x = minf(min_x, _n_x[ni])
		max_x = maxf(max_x, _n_x[ni])
		min_y = minf(min_y, _n_y[ni])
		max_y = maxf(max_y, _n_y[ni])
		min_z = minf(min_z, _n_z[ni])
		max_z = maxf(max_z, _n_z[ni])

	var sx := max_x - min_x
	var sy := max_y - min_y
	var sz := max_z - min_z
	var axis_arr: PackedFloat32Array = _n_x
	if sy > sx and sy >= sz:
		axis_arr = _n_y
	elif sz > sx and sz > sy:
		axis_arr = _n_z

	var sorted: Array[int] = []
	for ni in indices:
		sorted.append(ni)
	sorted.sort_custom(func(a: int, b: int) -> bool:
		return axis_arr[a] < axis_arr[b]
	)

	var mid := sorted.size() / 2
	var left := PackedInt32Array()
	left.resize(mid)
	for i in range(mid):
		left[i] = sorted[i]
	var right := PackedInt32Array()
	right.resize(sorted.size() - mid)
	for i in range(mid, sorted.size()):
		right[i - mid] = sorted[i]

	var out: Array = []
	out.append_array(_split_large_island_dense(left, max_blocks))
	out.append_array(_split_large_island_dense(right, max_blocks))
	return out


func _build_island_dict_dense(chunk_indices: PackedInt32Array, snapped_joints: Array[Dictionary]) -> Dictionary:
	var id_set: Dictionary = {}
	var block_ids: Array[String] = []
	var blocks: Array[Dictionary] = []
	var total_mass := 0.0
	var weighted_com := Vector3.ZERO
	var lowest_y := INF
	var lowest_center := Vector3.ZERO

	for ni in chunk_indices:
		var bid := _idx_to_id[ni]
		id_set[bid] = true
		block_ids.append(bid)
		var m := _n_mass[ni]
		var c := Vector3(_n_x[ni], _n_y[ni], _n_z[ni])
		var meta: Dictionary = _node_meta[ni]
		total_mass += m
		weighted_com += c * m
		if c.y < lowest_y:
			lowest_y = c.y
			lowest_center = c
		blocks.append({
			"id": bid,
			"center": c,
			"size": meta["size"],
			"color": meta["color"],
			"material": meta["material"],
			"tags": meta["tags"],
			"is_collapsed": true,
			"block": null if _is_worker_clone else meta["block"],
			"mass": m,
			"explosion_radius": meta["explosion_radius"],
			"explosion_damage": meta["explosion_damage"],
		})

	var com: Vector3 = (weighted_com / total_mass) if total_mass > 0.001 else Vector3.ZERO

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
# Fast Scope & Binary Min-Heap Helpers
# =========================================================================

# The building components `node_indices` belong to, in first-seen order.
func _component_ids_of(node_indices: PackedInt32Array) -> PackedInt32Array:
	var seen: Dictionary = {}
	var out := PackedInt32Array()
	for ni in node_indices:
		var cid := _n_comp_id[ni]
		if cid >= 0 and cid < _comp_members.size() and not seen.has(cid):
			seen[cid] = true
			out.append(cid)
	return out


# Every alive member of `component_ids`, marked in `scope_mask` and listed in order.
func _scope_of_components(component_ids: PackedInt32Array, scope_mask: PackedByteArray) -> PackedInt32Array:
	var out := PackedInt32Array()
	for cid in component_ids:
		if cid < 0 or cid >= _comp_members.size():
			continue
		for mi in _comp_members[cid]:
			if _n_alive[mi] == 1 and scope_mask[mi] == 0:
				scope_mask[mi] = 1
				out.append(mi)
	return out


func _collect_affected_building_scope(removed_indices: PackedInt32Array, fallback_radius: float, scope_mask: PackedByteArray) -> PackedInt32Array:
	var out := _scope_of_components(_component_ids_of(removed_indices), scope_mask)

	# Fallback only if removed blocks weren't part of a tracked building component
	if out.is_empty():
		var r := minf(fallback_radius, 12.0)
		var r_sq := r * r
		var r_vec := Vector3(r, r, r)
		for ri in removed_indices:
			var origin := Vector3(_n_x[ri], _n_y[ri], _n_z[ri])
			var box := AABB(origin - r_vec, r_vec * 2.0)
			var min_c := _cell_of(box.position)
			var max_c := _cell_of(box.end)
			for cx in range(min_c.x, max_c.x + 1):
				for cy in range(min_c.y, max_c.y + 1):
					for cz in range(min_c.z, max_c.z + 1):
						var key := Vector3i(cx, cy, cz)
						if not _spatial_grid.has(key):
							continue
						for ni in (_spatial_grid[key] as Array):
							if scope_mask[ni] == 1 or _n_alive[ni] == 0:
								continue
							var dx := _n_x[ni] - origin.x
							var dy := _n_y[ni] - origin.y
							var dz := _n_z[ni] - origin.z
							if dx * dx + dy * dy + dz * dz <= r_sq:
								scope_mask[ni] = 1
								out.append(ni)

	return out


func _alive_in_scope(scope_list: PackedInt32Array, scope_mask: PackedByteArray) -> PackedInt32Array:
	var out := PackedInt32Array()
	for ni in scope_list:
		if scope_mask[ni] == 1 and _n_alive[ni] == 1:
			out.append(ni)
	return out


func _sever_node_joints(ni: int) -> void:
	for jid in _n_adj[ni]:
		_j_intact[jid] = 0
		_j_stress[jid] = 0.0


func _grid_insert(idx: int, box: AABB) -> void:
	var expanded := box.grow(JOINT_TOLERANCE * 0.5)
	var min_c := _cell_of(expanded.position)
	var max_c := _cell_of(expanded.end)
	for cx in range(min_c.x, max_c.x + 1):
		for cy in range(min_c.y, max_c.y + 1):
			for cz in range(min_c.z, max_c.z + 1):
				var key := Vector3i(cx, cy, cz)
				if not _spatial_grid.has(key):
					_spatial_grid[key] = []
				(_spatial_grid[key] as Array).append(idx)


func _cell_of(p: Vector3) -> Vector3i:
	return Vector3i(
		int(floorf(p.x / SPATIAL_CELL_SIZE)),
		int(floorf(p.y / SPATIAL_CELL_SIZE)),
		int(floorf(p.z / SPATIAL_CELL_SIZE))
	)


static func _heap_push_i(ids: PackedInt32Array, dists: PackedFloat32Array, id: int, d: float) -> void:
	var idx := ids.size()
	ids.append(id)
	dists.append(d)
	while idx > 0:
		var parent := (idx - 1) >> 1
		if dists[parent] <= dists[idx]:
			break
		var ti := ids[parent]
		ids[parent] = ids[idx]
		ids[idx] = ti
		var td := dists[parent]
		dists[parent] = dists[idx]
		dists[idx] = td
		idx = parent


static func _heap_pop_i(ids: PackedInt32Array, dists: PackedFloat32Array) -> int:
	var top := ids[0]
	var last_idx := ids.size() - 1
	if last_idx == 0:
		ids.clear()
		dists.clear()
		return top
	ids[0] = ids[last_idx]
	dists[0] = dists[last_idx]
	ids.resize(last_idx)
	dists.resize(last_idx)
	var idx := 0
	var n := ids.size()
	while true:
		var left := (idx << 1) + 1
		if left >= n:
			break
		var right := left + 1
		var smallest := left
		if right < n and dists[right] < dists[left]:
			smallest = right
		if dists[idx] <= dists[smallest]:
			break
		var ti := ids[idx]
		ids[idx] = ids[smallest]
		ids[smallest] = ti
		var td := dists[idx]
		dists[idx] = dists[smallest]
		dists[smallest] = td
		idx = smallest
	return top
