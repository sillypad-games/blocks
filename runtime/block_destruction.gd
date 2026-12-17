class_name BlockDestructionSystem
extends RefCounted
## Reusable, zero-dependency destructible-blocks & structural-collapse engine.
##
## Works with BlockVoxelSlicer, BlockMeshMerger (track_blocks=true), and
## BlockCollisionMerger to support:
##   - Radial blast damage with linear distance falloff and per-block HP
##   - HP by thickness ("hp_by_thickness"): a thick block takes more blasts than a thin
##     one of the same material, so a pillar outlasts the planks hung from it
##   - Indestructible / anchor immunity
##   - In-place merged-mesh hole punching (BlockMeshMerger.hide_blocks) and
##     blast-rim charring (BlockMeshMerger.scorch_blocks)
##   - Merged collision shape removal (BlockCollisionMerger.remove_shapes_of)
##   - Local bounded BFS structural collapse of unsupported floating fragments
##   - Explosive chain-reaction trigger reporting for staggered detonation
##   - Instant, repeatable full arena restore via reset_all()
##
## Keeping a blast off the frame it lands on (structural FEA + defer_fracture_waves):
##   - begin_predictive_blast() solves a rocket's whole collapse on a worker while it
##     flies; apply_blast({"prediction_key": k}) adopts it on impact.
##   - With "async_fracture": true a blast with no usable prediction solves only what
##     falls at once on this thread; its progressive waves are solved on a worker and
##     handed back by poll_fracture_results() a few frames later, well inside the
##     0.14 s before the first wave is due. apply_blast() then returns
##     "fracture_waves": [] and a "pending_fracture_id".

const DEFAULT_HP := 50.0
const DEFAULT_SUPPORT_RADIUS := 28.0
const DEFAULT_MAX_COLLAPSE_DEPTH := 256
const DEFAULT_EXPLOSION_RADIUS := 5.5
const DEFAULT_EXPLOSION_DAMAGE := 120.0
const GROUND_ANCHOR_TOLERANCE := 0.35
const ADJACENCY_TOLERANCE := 0.18
const COLLAPSE_SEED_MARGIN := 1.6
const SPATIAL_CELL_SIZE := 4.0
## The share of a blast's damage that reaches its rim ("edge_damage").
const DEFAULT_EDGE_DAMAGE := 0.3
## "hp_by_thickness": a block this thick (structural_thickness(), metres) has its
## material's HP; twice as thick, twice the HP ("thickness_ref").
const DEFAULT_THICKNESS_REF := 0.25
## The least and the most a block's thickness can scale its material's HP by.
const THICKNESS_HP_MIN_SCALE := 0.1
const THICKNESS_HP_MAX_SCALE := 80.0

var _world_root: Node3D = null
var _registry: BlockRegistry = null
var _ground_y: float = 0.0
var _support_radius: float = DEFAULT_SUPPORT_RADIUS
var _max_collapse_depth: int = DEFAULT_MAX_COLLAPSE_DEPTH
var _default_hp: float = DEFAULT_HP
var _edge_damage: float = DEFAULT_EDGE_DAMAGE
var _hp_by_thickness: bool = false
var _thickness_ref: float = DEFAULT_THICKNESS_REF
## material_id -> HP, the game's own table ("material_hp"); read before the built-in one.
var _material_hp: Dictionary = {}
var _anchor_checker: Callable = Callable()
var _use_structural_fea: bool = true
var _defer_fracture_waves: bool = false
var _max_fracture_waves: int = BlockStructuralSolver.DEFAULT_MAX_WAVES
var _fea_config: Dictionary = {}
var _structural_solver: BlockStructuralSolver = null
var _stress_overlay_enabled: bool = false
## Cached block_id -> last uploaded Stress Vision Color for delta-only GPU updates
var _last_stress_colors: Dictionary = {}
## Solve a cold blast's progressive waves on a worker instead of this thread
## (config "async_fracture"; needs defer_fracture_waves and the structural solver).
var _async_fracture: bool = false
## prediction_key (int) -> {task_id, component_ids, versions, predicted_pos, radius,
## damage, direct_ids, spec_clone, result}. A prediction stays usable while the building
## components it solved still carry `versions` (BlockStructuralSolver.components_unchanged).
var _predictions: Dictionary = {}
var _predictive_hits: int = 0
var _predictive_misses: int = 0
var _last_blast_profile: Dictionary = {}
## "defer_scorch": char marks wait here (block id -> amount) for apply_deferred_scorch().
var _defer_scorch: bool = false
var _pending_scorch: Dictionary = {}
var _pending_scorch_frame: int = -1
## "scorch_budget_usec": how long one apply_deferred_scorch() may paint; 0 = everything waiting.
var _scorch_budget_usec: int = 0
## continuation id (int) -> {id, task_id, component_ids, versions, clone, origin,
## started_usec, result}: cold blasts whose waves a worker is still solving.
var _continuations: Dictionary = {}
var _next_continuation_id: int = 1
## Worker tasks whose answer was thrown away. WorkerThreadPool wants every task waited
## on once, so they are kept here until they finish.
var _abandoned_tasks: Array[int] = []

## block_id -> internal entry dictionary
var _entries: Dictionary = {}
## block_id -> current HP (float)
var _hp: Dictionary = {}
## block_id -> true for destroyed/collapsed blocks
var _destroyed: Dictionary = {}
## Total number of destructible blocks tracked
var _destructible_total: int = 0
## Vector3i cell -> Array[String] of block_ids overlapping that cell
var _spatial_grid: Dictionary = {}
## instance_id -> snapshot dict for merged StaticBody3D collision restore
var _collision_snapshots: Dictionary = {}

## What the world under `_world_root` looked like the first time a blast needed it,
## so a blast does not walk every node again (that walk cost more than a rocket's
## whole mesh edit). Built on first use, dropped by setup() and refresh_world_cache().
var _mesh_indices: Array[Dictionary] = []
var _mesh_index_owners: Array = []  # the Node each index is the meta of
## block_id -> the merged StaticBody3D holding its collision shapes (an Array of them
## for the rare block whose shapes landed in two bodies).
var _shape_bodies: Dictionary = {}
## Array[{node: Node3D, disabled_shapes: Array[CollisionShape3D]}] for unmerged nodes
var _hidden_unmerged: Array[Dictionary] = []


## Initialize the destruction system. Supports BOTH calling conventions:
##   1. setup(world_root: Node3D, blocks: Array, config: Dictionary = {})
##      config keys (all optional):
##        "ground_y": float (default 0.0)
##        "registry": BlockRegistry (default null)
##        "support_radius": float (default 28.0)
##        "max_collapse_depth": int (default 256)
##        "default_hp": float (default 50.0)
##        "material_hp": Dictionary material_id -> HP, read before the built-in table
##        "hp_by_thickness": bool (default false): scale each block's material HP by
##            how thick it is (structural_thickness() / "thickness_ref"). A block's own
##            params.hp is still taken as written.
##        "thickness_ref": float metres (default 0.25): the thickness that has exactly
##            the material's HP
##        "edge_damage": float 0..1 (default 0.3): the share of a blast's damage left
##            at its rim; damage falls in a straight line from the centre to there
##        "anchor_checker": Callable(block: Block) -> bool
##        "use_structural_fea": bool (default true)
##        "defer_fracture_waves": bool (default false): the caller commits each wave
##        "max_fracture_waves": int
##        "async_fracture": bool (default false): solve a cold blast's waves on a
##            worker; needs defer_fracture_waves, and poll_fracture_results() each tick
##        "defer_scorch": bool (default false): a blast removes blocks at once but
##            leaves its char marks for a later frame (apply_deferred_scorch(), which
##            poll_fracture_results() also calls). Painting them is most of what a blast
##            costs the mesh, and nobody sees a char mark arrive one frame late.
##        "scorch_budget_usec": int (default 0: all at once): with defer_scorch, each
##            apply_deferred_scorch() (poll_fracture_results() included) paints one surface
##            buffer's blocks after another until this much time is spent, buffers that
##            need no GPU read back first and at most one that does; the rest waits for the
##            next call. A big blast's marks then arrive over a few frames instead of
##            stalling one (30-80 ms on a phone, 2026-12-15).
##   2. setup(registry: BlockRegistry, world_root: Node3D, ground_y: float = 0.0,
##            anchor_checker: Callable = Callable())
func setup(
	root_or_registry,
	blocks_or_root,
	config_or_ground_y = {},
	anchor_checker: Callable = Callable()
) -> void:
	_clear_state()

	var blocks_list: Array = []
	if root_or_registry is BlockRegistry:
		_registry = root_or_registry as BlockRegistry
		_world_root = blocks_or_root as Node3D
		if config_or_ground_y is Dictionary:
			_apply_config(config_or_ground_y as Dictionary)
		elif config_or_ground_y is float or config_or_ground_y is int:
			_ground_y = float(config_or_ground_y)
		if anchor_checker.is_valid():
			_anchor_checker = anchor_checker
		blocks_list = _registry.get_all_blocks()
	else:
		_world_root = root_or_registry as Node3D
		if blocks_or_root is Array:
			blocks_list = blocks_or_root as Array
		if config_or_ground_y is Dictionary:
			_apply_config(config_or_ground_y as Dictionary)
		elif config_or_ground_y is float or config_or_ground_y is int:
			_ground_y = float(config_or_ground_y)
		if anchor_checker.is_valid():
			_anchor_checker = anchor_checker

	for item in blocks_list:
		if not (item is Block):
			continue
		var block: Block = item as Block
		if block.collision_shape == BlockCategories.SHAPE_NONE:
			continue
		block.ensure_id()
		if _entries.has(block.block_id):
			continue
		_index_block(block)

	_snapshot_merged_bodies()
	# Find the merged meshes now too: the first blast otherwise pays for a walk of the
	# whole tree under the root (20 ms in a 37,000-node world).
	_world_mesh_indices()

	if _use_structural_fea:
		_structural_solver = BlockStructuralSolver.new()
		_structural_solver.setup(_entries, _ground_y, _fea_config)


## Apply a radial blast at `world_pos` and return a rich result Dictionary with
## Dictionary entries in `destroyed`, `collapsed`, and `chain_triggers`.
## With "async_fracture" on and no usable prediction, `fracture_waves` comes back empty
## and `pending_fracture_id` is non-zero: the waves arrive from poll_fracture_results().
## `stress_map` is then empty too; read get_stress_map() when you need it.
## `opts` optional keys:
##   "force": float (default 20.0)
##   "max_collapse_depth": int (overrides config for this blast)
##   "scorch_multiplier": float (default 1.45)
func apply_blast(
	world_pos: Vector3,
	radius: float,
	damage: float = 100.0,
	opts: Dictionary = {}
) -> Dictionary:
	var force: float = float(opts.get("force", 20.0))
	var collapse_cap: int = int(opts.get("max_collapse_depth", _max_collapse_depth))
	var scorch_mult: float = float(opts.get("scorch_multiplier", 1.45))
	var pred_key: int = int(opts.get("prediction_key", -1))

	var raw := _execute_blast(world_pos, radius, force, damage, collapse_cap, scorch_mult, pred_key)

	var destroyed_dicts: Array[Dictionary] = []
	for b: Block in raw["destroyed_blocks"]:
		destroyed_dicts.append(_format_block_result(_entries[b.block_id], false))

	var collapsed_dicts: Array[Dictionary] = []
	for b: Block in raw["collapsed_blocks"]:
		collapsed_dicts.append(_format_block_result(_entries[b.block_id], true))

	var chain_dicts: Array[Dictionary] = []
	for b: Block in raw["chain_blocks"]:
		var is_col: bool = raw["collapsed_set"].has(b.block_id)
		chain_dicts.append(_format_block_result(_entries[b.block_id], is_col))

	var ratio := get_destruction_ratio()
	return {
		"origin": world_pos,
		"radius": radius,
		"force": force,
		"destroyed": destroyed_dicts,
		"collapsed": collapsed_dicts,
		"damaged": raw["damaged_ids"],
		"scorched": raw["scorch_map"],
		"chain_triggers": chain_dicts,
		"immediate_islands": raw["immediate_islands"],
		"fracture_waves": raw["fracture_waves"],
		"pending_fracture_id": raw["pending_fracture_id"],
		"stress_map": raw["stress_map"],
		"total_removed": destroyed_dicts.size() + collapsed_dicts.size(),
		"total_destroyed": _destroyed.size(),
		"total_destructible": _destructible_total,
		"destroyed_ratio": ratio,
		"destruction_ratio": ratio,
	}


## Spec §3.3 blast method — runs the exact same engine as `apply_blast()` and
## returns `Array[Block]` in `destroyed`, `collapsed`, and `chains` (plus
## `chain_triggers` dicts, `immediate_islands`, `fracture_waves`, `stress_map`).
func explode(
	origin: Vector3,
	radius: float,
	force: float = 20.0,
	damage: float = 100.0
) -> Dictionary:
	var raw := _execute_blast(origin, radius, force, damage, _max_collapse_depth, 1.45)
	var chain_dicts: Array[Dictionary] = []
	for b: Block in raw["chain_blocks"]:
		var is_col: bool = raw["collapsed_set"].has(b.block_id)
		chain_dicts.append(_format_block_result(_entries[b.block_id], is_col))

	var ratio := get_destruction_ratio()
	return {
		"origin": origin,
		"radius": radius,
		"force": force,
		"destroyed": raw["destroyed_blocks"],
		"collapsed": raw["collapsed_blocks"],
		"damaged": raw["damaged_ids"],
		"scorched": raw["scorch_map"],
		"chains": raw["chain_blocks"],
		"chain_triggers": chain_dicts,
		"immediate_islands": raw["immediate_islands"],
		"fracture_waves": raw["fracture_waves"],
		"pending_fracture_id": raw["pending_fracture_id"],
		"stress_map": raw["stress_map"],
		"total_removed": (raw["destroyed_blocks"] as Array).size() + (raw["collapsed_blocks"] as Array).size(),
		"total_destroyed": _destroyed.size(),
		"total_destructible": _destructible_total,
		"destroyed_ratio": ratio,
		"destruction_ratio": ratio,
	}


## Commit a deferred progressive fracture wave previously returned in
## `apply_blast()["fracture_waves"]` (when `defer_fracture_waves == true`).
## Hides wave island blocks from merged meshes, removes their merged collision
## shapes, updates destruction stats, and returns surviving filtered islands.
func commit_fracture_wave(wave: Dictionary) -> Dictionary:
	var raw_islands: Array = wave.get("detached_islands", [])
	var committed_ids: Array[String] = []
	var committed_blocks_objs: Array[Block] = []
	var committed_dicts: Array[Dictionary] = []
	var removed_set: Dictionary = {}
	var chain_triggers: Array[Dictionary] = []
	var live_islands: Array[Dictionary] = []

	for isl_var in raw_islands:
		if not (isl_var is Dictionary):
			continue
		var isl: Dictionary = isl_var as Dictionary
		var filt_ids: Array[String] = []
		var filt_blocks: Array[Dictionary] = []
		for b_var in isl.get("blocks", []):
			if not (b_var is Dictionary):
				continue
			var bdict: Dictionary = b_var as Dictionary
			var bid: String = str(bdict.get("id", ""))
			if bid.is_empty() or _destroyed.has(bid) or not _entries.has(bid):
				continue
			_destroyed[bid] = true
			_hp[bid] = 0.0
			removed_set[bid] = true
			committed_ids.append(bid)
			filt_ids.append(bid)
			filt_blocks.append(bdict)
			var entry: Dictionary = _entries[bid]
			var fmt := _format_block_result(entry, true)
			committed_dicts.append(fmt)
			if entry["block"] != null:
				committed_blocks_objs.append(entry["block"] as Block)
			if bool(entry["explosive"]):
				chain_triggers.append(fmt)

		if not filt_ids.is_empty():
			var live_isl := isl.duplicate()
			live_isl["block_ids"] = filt_ids
			live_isl["blocks"] = filt_blocks
			live_islands.append(live_isl)

	if _world_root != null and is_instance_valid(_world_root) and not committed_ids.is_empty():
		var delta_tints: Dictionary = _compute_delta_stress_colors() if _stress_overlay_enabled else {}
		BlockMeshMerger.apply_batch_updates(_world_root, committed_ids, {}, delta_tints, _world_mesh_indices())
		_remove_merged_collision_shapes(removed_set)
		_hide_unmerged_block_nodes(committed_blocks_objs)
	# No prediction is invalidated here: the solver took these blocks out when it solved
	# the wave, so a clone made since then already has them gone.

	if _registry != null and is_instance_valid(_registry):
		_registry.unregister_many(committed_ids)

	var ratio := get_destruction_ratio()
	return {
		"wave_index": int(wave.get("wave_index", 0)),
		"committed_ids": committed_ids,
		"committed_blocks": committed_dicts,
		"detached_islands": live_islands,
		"snapped_joints": wave.get("snapped_joints", []),
		"chain_triggers": chain_triggers,
		"total_destroyed": _destroyed.size(),
		"total_destructible": _destructible_total,
		"destroyed_ratio": ratio,
		"destruction_ratio": ratio,
	}


## Live structural stress map (`block_id -> float [0.0..2.0]`) from the FEA solver.
func get_stress_map() -> Dictionary:
	if _structural_solver == null:
		return {}
	return _structural_solver.get_stress_map()


## Direct access to the underlying BlockStructuralSolver (null if FEA disabled).
func get_structural_solver() -> BlockStructuralSolver:
	return _structural_solver


## Toggle or refresh live Stress Vision heatmap overlay (green -> yellow -> orange -> red)
## across tracked merged meshes using DELTA-ONLY updates (only re-uploading chunks whose
## blocks actually changed stress color, preventing 32-chunk GPU stalls!).
func apply_stress_overlay(enabled: bool, force_full: bool = false) -> void:
	var was_enabled := _stress_overlay_enabled
	_stress_overlay_enabled = enabled
	if _world_root == null or not is_instance_valid(_world_root):
		return
	if not enabled:
		_last_stress_colors.clear()
		BlockMeshMerger.clear_tint_overlay(_world_root)
		return
	if not was_enabled or force_full:
		_last_stress_colors.clear()
	var delta_map := _compute_delta_stress_colors()
	if not delta_map.is_empty():
		BlockMeshMerger.tint_blocks(_world_root, delta_map)


## Return ONLY blocks whose Stress Vision heatmap color changed meaningfully
## since the last upload (updates `_last_stress_colors` in-place).
func _compute_delta_stress_colors() -> Dictionary:
	var stress_map := get_stress_map()
	var delta_map: Dictionary = {}
	for bid_var in stress_map:
		var bid := str(bid_var)
		if _destroyed.has(bid):
			_last_stress_colors.erase(bid)
			continue
		var new_col := _stress_to_heatmap_color(float(stress_map[bid_var]))
		if _last_stress_colors.has(bid):
			var prev_col: Color = _last_stress_colors[bid]
			var diff: float = absf(new_col.r - prev_col.r) + absf(new_col.g - prev_col.g) + absf(new_col.b - prev_col.b)
			if diff < 0.06:
				continue
		_last_stress_colors[bid] = new_col
		delta_map[bid] = new_col
	return delta_map


## Begin asynchronous in-flight blast + Loose-FEA structural pre-computation on
## Godot's WorkerThreadPool the instant a rocket launches.
## When the rocket lands, pass `{"prediction_key": key}` into `apply_blast()` to
## adopt the pre-solved fracture waves in < 0.2 ms with ZERO solver stall!
func begin_predictive_blast(
	key: int,
	predicted_pos: Vector3,
	radius: float,
	damage: float = 100.0,
	opts: Dictionary = {}
) -> bool:
	if not _use_structural_fea or _structural_solver == null or radius <= 0.001 or _entries.is_empty():
		return false
	# Keep at most 4 concurrent speculative predictions in flight
	_prune_stale_predictions()
	if _predictions.size() >= 4:
		return false

	# Identify exact blocks the predicted blast would destroy (fast O(local) spatial query)
	var candidates: Array[String] = _query_sphere(predicted_pos, radius)
	var pred_direct_ids: Array[String] = []
	for bid: String in candidates:
		if _destroyed.has(bid):
			continue
		var entry: Dictionary = _entries[bid]
		if not bool(entry["destructible"]):
			continue
		var dist: float = _distance_to_aabb(predicted_pos, entry["aabb"] as AABB)
		if dist <= radius:
			var dmg: float = _damage_at(damage, dist, radius)
			var new_hp: float = float(_hp.get(bid, entry["max_hp"])) - dmg
			if new_hp <= 0.0:
				pred_direct_ids.append(bid)

	if pred_direct_ids.is_empty():
		return false
	# Only a blast inside tracked buildings can be checked for staleness per building.
	var comp_ids := _structural_solver.component_ids_for_blocks(pred_direct_ids)
	if comp_ids.is_empty():
		return false

	var local_r: float = maxf(_support_radius, BlockStructuralSolver.DEFAULT_LOCAL_RADIUS)
	var spec_clone := _structural_solver.clone_local_subgraph(predicted_pos, local_r)
	var max_w: int = int(opts.get("max_waves", _max_fracture_waves))
	var state := {
		"component_ids": comp_ids,
		"versions": _structural_solver.get_component_versions(comp_ids),
		"predicted_pos": predicted_pos,
		"radius": radius,
		"damage": damage,
		"direct_ids": pred_direct_ids,
		"spec_clone": spec_clone,
		"result": {},
		"done": false,
		"task_id": -1,
	}

	var task_id: int = WorkerThreadPool.add_task(func() -> void:
		var fea_res: Dictionary = spec_clone.solve_after_removal(pred_direct_ids, {
			"max_waves": max_w,
			"local_radius": local_r,
		})
		state["result"] = fea_res
		state["done"] = true
	)
	state["task_id"] = task_id
	_predictions[key] = state
	return true


## Stop and wait for every worker task this system started (predictions and pending
## fracture solves), and forget their results. Call on reset_all / teardown so no worker
## task outlives the scene.
func cancel_all_predictions() -> void:
	for k in _predictions.keys():
		var st: Dictionary = _predictions[k]
		(st["spec_clone"] as BlockStructuralSolver).request_cancel()
		_abandon_task(int(st.get("task_id", -1)))
	_predictions.clear()
	for k in _continuations.keys():
		var st: Dictionary = _continuations[k]
		(st["clone"] as BlockStructuralSolver).request_cancel()
		_abandon_task(int(st.get("task_id", -1)))
	_continuations.clear()
	for tid: int in _abandoned_tasks:
		WorkerThreadPool.wait_for_task_completion(tid)
	_abandoned_tasks.clear()


## Where the main thread's time went in the last blast, in milliseconds: `damage_ms`
## (finding and hurting blocks), `solve_ms` (the structural solve this thread had to do),
## `mesh_ms`, `collision_ms`, `nodes_ms` (blocks that are not in a merged mesh),
## `registry_ms`, `total_ms`; plus `removed` and `scorched` block counts. For a HUD or a
## profiler; empty before the first blast.
func get_last_blast_profile() -> Dictionary:
	return _last_blast_profile


func get_prediction_stats() -> Dictionary:
	return {
		"hits": _predictive_hits,
		"misses": _predictive_misses,
		"pending": _predictions.size(),
		"pending_fractures": _continuations.size(),
	}


## Cold blasts whose progressive waves a worker is still solving (async_fracture).
func get_pending_fracture_count() -> int:
	return _continuations.size()


## Hand back the fracture waves of every cold blast whose worker solve finished since
## the last call. Call it every tick when "async_fracture" is on. Each entry:
##   "pending_fracture_id"  the id apply_blast() returned for that blast
##   "origin"               the blast's origin
##   "fracture_waves"       the waves, as apply_blast() returns them when it solves inline
##   "elapsed_sec"          time since the blast; take it off each wave's delay_sec
## Commit each wave with commit_fracture_wave() when its moment comes. A blast that
## was overtaken by a later one on the same building never shows up here: the later
## blast's waves cover both.
func poll_fracture_results() -> Array[Dictionary]:
	var out: Array[Dictionary] = []
	apply_deferred_scorch()
	_reap_abandoned_tasks()
	if _continuations.is_empty():
		return out
	var ids: Array = _continuations.keys()
	ids.sort()
	for id_var in ids:
		var st: Dictionary = _continuations[id_var]
		var tid: int = int(st["task_id"])
		if not WorkerThreadPool.is_task_completed(tid):
			continue
		WorkerThreadPool.wait_for_task_completion(tid)
		_continuations.erase(id_var)
		var done := _adopt_continuation(st)
		if not done.is_empty():
			out.append(done)
	if not out.is_empty() and _stress_overlay_enabled and _world_root != null and is_instance_valid(_world_root):
		var delta_map := _compute_delta_stress_colors()
		if not delta_map.is_empty():
			BlockMeshMerger.tint_blocks(_world_root, delta_map)
	return out


## Paint the char marks "defer_scorch" held back, and return how many blocks were
## painted. Does nothing in the frame of the blast that queued them unless `force`:
## the point is to keep them out of that frame. A block destroyed since is skipped.
## `budget_usec` caps the time spent ("scorch_budget_usec" when negative, 0 = no cap):
## buffer by buffer, the cheap ones first and at most one GPU read back, the first
## buffer always; whatever is left keeps waiting for the next call.
func apply_deferred_scorch(force: bool = false, budget_usec: int = -1) -> int:
	if _pending_scorch.is_empty():
		return 0
	if not force and Engine.get_process_frames() == _pending_scorch_frame:
		return 0
	var t0: int = Time.get_ticks_usec()
	var todo: Dictionary = _pending_scorch
	_pending_scorch = {}
	for bid in todo.keys():
		if _destroyed.has(bid):
			todo.erase(bid)
	if todo.is_empty() or _world_root == null or not is_instance_valid(_world_root):
		return 0
	var indices: Array[Dictionary] = _world_mesh_indices()
	if indices.is_empty():
		return 0
	var budget: int = _scorch_budget_usec if budget_usec < 0 else budget_usec
	if budget <= 0:
		BlockMeshMerger.apply_batch_updates(_world_root, [], todo, {}, indices)
		return todo.size()
	var groups: Array = BlockMeshMerger.group_blocks_by_buffer(todo.keys(), indices)
	var cheap: Array = []
	var dear: Array = []
	for g: Array in groups:
		(dear if bool(g[0]) else cheap).append(g)
	var ordered: Array = cheap + dear
	var painted: int = 0
	var read_back: int = 0
	var i: int = 0
	while i < ordered.size():
		var grp: Array = ordered[i]
		if i > 0 and (Time.get_ticks_usec() - t0 >= budget or (bool(grp[0]) and read_back > 0)):
			break
		var part: Dictionary = {}
		for bid in (grp[1] as Array):
			part[bid] = todo[bid]
		BlockMeshMerger.apply_batch_updates(_world_root, [], part, {}, indices)
		painted += part.size()
		if bool(grp[0]):
			read_back += 1
		i += 1
	# What is left keeps waiting for the next call.
	for j in range(i, ordered.size()):
		for bid in ((ordered[j] as Array)[1] as Array):
			_pending_scorch[bid] = maxf(float(_pending_scorch.get(bid, 0.0)), float(todo[bid]))
	return painted


## How many blocks are waiting for their char mark ("defer_scorch").
func get_pending_scorch_count() -> int:
	return _pending_scorch.size()


## poll_fracture_results(), but waits for every pending solve first. For callers that
## need the waves now (tests, a synchronous tool); in a game loop, poll instead.
func flush_fracture_results() -> Array[Dictionary]:
	for k in _continuations.keys():
		var tid: int = int((_continuations[k] as Dictionary)["task_id"])
		while not WorkerThreadPool.is_task_completed(tid):
			OS.delay_usec(100)
	return poll_fracture_results()


func _async_active() -> bool:
	return _async_fracture and _defer_fracture_waves and _use_structural_fea and _structural_solver != null


# Stage 1 of a cold blast on this thread, the waves on a worker.
func _begin_async_fracture(direct_ids: Array[String], origin: Vector3, fea_opts: Dictionary) -> Dictionary:
	var stage: Dictionary = _structural_solver.begin_removal(direct_ids, fea_opts)
	var comp_ids: PackedInt32Array = stage["component_ids"]
	if int(stage["removed_count"]) > 0:
		# A solve still running for these buildings started from a graph that no longer
		# exists. The one started below begins from the graph as it stands, so it
		# covers that earlier cascade too.
		_cancel_continuations_touching(comp_ids, comp_ids.is_empty())
	stage["stress_map"] = {}
	if bool(stage["complete"]):
		return stage

	var clone := _structural_solver.clone_local_subgraph(origin)
	var cont_id: int = _next_continuation_id
	_next_continuation_id += 1
	var st := {
		"id": cont_id,
		"component_ids": comp_ids,
		"versions": _structural_solver.get_component_versions(comp_ids),
		"clone": clone,
		"origin": origin,
		"started_usec": Time.get_ticks_usec(),
		"result": {},
		"task_id": -1,
	}
	st["task_id"] = WorkerThreadPool.add_task(func() -> void:
		st["result"] = clone.continue_fracture(comp_ids, fea_opts)
	)
	_continuations[cont_id] = st
	stage["pending_fracture_id"] = cont_id
	return stage


func _adopt_continuation(st: Dictionary) -> Dictionary:
	var comp_ids: PackedInt32Array = st["component_ids"]
	var res: Dictionary = st["result"]
	if _structural_solver == null or res.is_empty() or bool(res.get("cancelled", false)):
		return {}
	# Anything that changes these buildings cancels the solve first, so this only
	# trips if that bookkeeping is ever wrong: better no waves than waves for a graph
	# that is gone.
	if not _structural_solver.components_unchanged(comp_ids, st["versions"] as PackedInt32Array):
		return {}
	_structural_solver.adopt_component_state(st["clone"] as BlockStructuralSolver, comp_ids)
	_structural_solver.rehydrate_result(res)
	return {
		"pending_fracture_id": int(st["id"]),
		"origin": st["origin"],
		"fracture_waves": res["fracture_waves"],
		"elapsed_sec": float(Time.get_ticks_usec() - int(st["started_usec"])) / 1000000.0,
	}


func _cancel_continuations_touching(comp_ids: PackedInt32Array, all: bool = false) -> void:
	if _continuations.is_empty():
		return
	for k in _continuations.keys():
		var st: Dictionary = _continuations[k]
		var hit: bool = all
		if not hit:
			var theirs: PackedInt32Array = st["component_ids"]
			for cid in comp_ids:
				if theirs.has(cid):
					hit = true
					break
		if hit:
			(st["clone"] as BlockStructuralSolver).request_cancel()
			_abandon_task(int(st["task_id"]))
			_continuations.erase(k)


func _abandon_task(task_id: int) -> void:
	if task_id >= 0:
		_abandoned_tasks.append(task_id)


func _reap_abandoned_tasks() -> void:
	for i in range(_abandoned_tasks.size() - 1, -1, -1):
		var tid: int = _abandoned_tasks[i]
		if WorkerThreadPool.is_task_completed(tid):
			WorkerThreadPool.wait_for_task_completion(tid)
			_abandoned_tasks.remove_at(i)


func _prediction_is_current(st: Dictionary) -> bool:
	return _structural_solver != null and _structural_solver.components_unchanged(
		st["component_ids"] as PackedInt32Array, st["versions"] as PackedInt32Array)


# A prediction whose buildings changed can never be adopted: tell its worker to stop,
# and drop it once it has.
func _prune_stale_predictions() -> void:
	_reap_abandoned_tasks()
	for k in _predictions.keys():
		var st: Dictionary = _predictions[k]
		if _prediction_is_current(st):
			continue
		(st["spec_clone"] as BlockStructuralSolver).request_cancel()
		var tid: int = int(st.get("task_id", -1))
		if tid < 0 or WorkerThreadPool.is_task_completed(tid):
			if tid >= 0:
				WorkerThreadPool.wait_for_task_completion(tid)
			_predictions.erase(k)


func _try_consume_prediction(
	pred_key: int,
	actual_origin: Vector3,
	actual_direct_ids: Array[String],
	max_drift: float = 0.85
) -> Dictionary:
	if pred_key < 0 or not _predictions.has(pred_key):
		return {}
	var st: Dictionary = _predictions[pred_key]
	_predictions.erase(pred_key)
	var tid: int = int(st.get("task_id", -1))
	var spec_clone: BlockStructuralSolver = st["spec_clone"] as BlockStructuralSolver
	var comp_ids: PackedInt32Array = st["component_ids"]

	var usable: bool = _prediction_is_current(st)
	if usable and actual_origin.distance_to(st["predicted_pos"] as Vector3) > max_drift:
		usable = false
	if usable:
		var pred_ids: Array = st["direct_ids"]
		if pred_ids.size() != actual_direct_ids.size():
			usable = false
		else:
			var pred_set: Dictionary = {}
			for pid: String in pred_ids:
				pred_set[pid] = true
			for aid: String in actual_direct_ids:
				if not pred_set.has(aid):
					usable = false
					break
	# With the async cold path there is nothing to gain by stalling this frame on a
	# worker that has not finished: the cold path costs the frame less than the wait.
	if usable and _async_active() and tid >= 0 and not WorkerThreadPool.is_task_completed(tid):
		usable = false

	if not usable:
		_predictive_misses += 1
		spec_clone.request_cancel()
		_abandon_task(tid)
		return {}

	if tid >= 0:
		# Inline solving (no async cold path): if the rocket arrived as the worker was
		# finishing, wait it out; a second solve from scratch would cost the same again.
		WorkerThreadPool.wait_for_task_completion(tid)
	_predictive_hits += 1
	# The prediction solved these buildings from before any solve still running for
	# them, and to the end: its waves replace theirs.
	_cancel_continuations_touching(comp_ids)
	return _structural_solver.adopt_speculative_clone(
		spec_clone, st["result"] as Dictionary, comp_ids, not _async_active())


static func _stress_to_heatmap_color(stress: float) -> Color:
	var s := clampf(stress, 0.0, 1.2)
	var c_green := Color(0.16, 0.88, 0.30)
	var c_yellow := Color(0.98, 0.90, 0.14)
	var c_orange := Color(1.00, 0.46, 0.08)
	var c_red := Color(1.00, 0.10, 0.10)
	if s <= 0.40:
		return c_green.lerp(c_yellow, s / 0.40)
	elif s <= 0.78:
		return c_yellow.lerp(c_orange, (s - 0.40) / 0.38)
	return c_orange.lerp(c_red, clampf((s - 0.78) / 0.32, 0.0, 1.0))


## Restore all blocks to full HP, restore all merged mesh vertices/colors,
## restore all merged collision shapes, unhide any unmerged nodes, and
## re-register any unregistered blocks in BlockRegistry.
func reset_all() -> void:
	cancel_all_predictions()
	_last_stress_colors.clear()
	_pending_scorch.clear()
	# 1. Restore HP, clear destroyed set & stress overlay flag, reset FEA solver
	for bid: String in _entries:
		var entry: Dictionary = _entries[bid]
		_hp[bid] = float(entry["max_hp"])
	var prev_destroyed: Array = _destroyed.keys()
	_destroyed.clear()
	_stress_overlay_enabled = false
	if _structural_solver != null:
		_structural_solver.reset_all()

	# 2. Restore merged meshes (vertices, indices, colors, custom0)
	if _world_root != null and is_instance_valid(_world_root):
		BlockMeshMerger.restore_all(_world_root)

	# 3. Restore merged collision StaticBody3D shapes from snapshots
	for body_id in _collision_snapshots:
		var snap: Dictionary = _collision_snapshots[body_id]
		var body_v: Variant = snap.get("body")
		if typeof(body_v) != TYPE_OBJECT or not is_instance_valid(body_v):
			continue
		var body: StaticBody3D = body_v as StaticBody3D
		if body == null:
			continue
		var rid := body.get_rid()
		PhysicsServer3D.body_clear_shapes(rid)
		var shapes: Array = snap["held_shapes"]
		var xforms: Array = snap["transforms"]
		var count := mini(shapes.size(), xforms.size())
		for i in range(count):
			var sh: Shape3D = shapes[i] as Shape3D
			if sh != null:
				PhysicsServer3D.body_add_shape(rid, sh.get_rid(), xforms[i] as Transform3D, false)
		body.set_meta(BlockCollisionMerger.META_SHAPE_IDS, (snap["ids"] as PackedStringArray).duplicate())
		if bool(snap["has_surfaces"]):
			body.set_meta(BlockCollisionMerger.META_SHAPE_SURFACES, (snap["surfaces"] as PackedStringArray).duplicate())
		if bool(snap["has_placements"]):
			body.set_meta(BlockCollisionMerger.META_SHAPE_PLACEMENTS, (snap["placements"] as PackedStringArray).duplicate())
		if bool(snap["has_containers"]):
			body.set_meta(BlockCollisionMerger.META_SHAPE_CONTAINERS, (snap["containers"] as PackedStringArray).duplicate())
		body.set_meta("_held_shapes", shapes.duplicate())

	# 4. Restore unmerged nodes that were hidden/disabled
	for rec: Dictionary in _hidden_unmerged:
		var n: Node3D = rec.get("node") as Node3D
		if n != null and is_instance_valid(n):
			n.visible = true
		var disabled_list: Array = rec.get("disabled_shapes", [])
		for cs in disabled_list:
			if cs != null and is_instance_valid(cs):
				(cs as CollisionShape3D).disabled = false
	_hidden_unmerged.clear()

	# 5. Re-register previously removed blocks in BlockRegistry if present
	if _registry != null and is_instance_valid(_registry):
		for bid_var in prev_destroyed:
			var bid := str(bid_var)
			if _entries.has(bid) and _registry.get_block(bid) == null:
				var blk: Block = _entries[bid]["block"]
				if blk != null:
					_registry.register(blk)


## Return summary destruction statistics.
func get_stats() -> Dictionary:
	return {
		"destroyed_count": _destroyed.size(),
		"total_destructible": _destructible_total,
		"destroyed_ratio": get_destruction_ratio(),
	}


## Fraction of destructible blocks destroyed so far (0.0 .. 1.0).
func get_destruction_ratio() -> float:
	if _destructible_total <= 0:
		return 0.0
	return clampf(float(_destroyed.size()) / float(_destructible_total), 0.0, 1.0)


## True if `block_id` has been destroyed or collapsed.
func is_destroyed(block_id: String) -> bool:
	return _destroyed.has(block_id)


## Current HP for `block_id` (0.0 if destroyed or unknown).
func get_block_hp(block_id: String) -> float:
	if _destroyed.has(block_id):
		return 0.0
	return float(_hp.get(block_id, 0.0))


## Return formatted metadata dict for a tracked block, or {} if unknown.
func get_block_entry(block_id: String) -> Dictionary:
	if not _entries.has(block_id):
		return {}
	return _format_block_result(_entries[block_id], false)


## How thick a block of `size` is to a blast, in metres: its thinnest dimension, drawn a
## third of the way (in ratio) toward the next one up. A square post counts for its own
## width; a plank for a little more than a rail as thin as it; a wide slab for a good deal
## less than a pillar as wide as the slab.
static func structural_thickness(size: Vector3) -> float:
	var a: float = absf(size.x)
	var b: float = absf(size.y)
	var c: float = absf(size.z)
	var thin: float = maxf(minf(a, minf(b, c)), 0.01)
	var mid: float = maxf(a + b + c - maxf(a, maxf(b, c)) - minf(a, minf(b, c)), thin)
	return pow(thin, 2.0 / 3.0) * pow(mid, 1.0 / 3.0)


## The damage a blast of `damage` does at `dist` from its centre: all of it at the
## centre, "edge_damage" of it at the rim, a straight line between.
func _damage_at(damage: float, dist: float, radius: float) -> float:
	return damage * (1.0 - clampf(dist / radius, 0.0, 1.0) * (1.0 - _edge_damage))


# =========================================================================
# Core Blast & Collapse Internals
# =========================================================================

func _execute_blast(
	origin: Vector3,
	radius: float,
	_force: float,
	damage: float,
	collapse_cap: int,
	scorch_mult: float,
	pred_key: int = -1
) -> Dictionary:
	if radius <= 0.001 or _entries.is_empty():
		return {
			"destroyed_blocks": [] as Array[Block],
			"collapsed_blocks": [] as Array[Block],
			"collapsed_set": {},
			"damaged_ids": [] as Array[String],
			"scorch_map": {},
			"chain_blocks": [] as Array[Block],
			"immediate_islands": [] as Array[Dictionary],
			"fracture_waves": [] as Array[Dictionary],
			"stress_map": get_stress_map(),
			"pending_fracture_id": 0,
		}

	# Only snapshot merged collision bodies if setup() did not already capture them
	if _collision_snapshots.is_empty():
		_snapshot_merged_bodies()

	var t_start := Time.get_ticks_usec()
	var outer_radius: float = radius * maxf(scorch_mult, 1.0)
	var candidates: Array[String] = _query_sphere(origin, outer_radius)

	var direct_destroyed: Array[Block] = []
	var direct_ids: Array[String] = []
	var damaged_ids: Array[String] = []
	var scorch_map: Dictionary = {}

	# 1. Damage & scorch pass
	for bid: String in candidates:
		if _destroyed.has(bid):
			continue
		var entry: Dictionary = _entries[bid]
		if not bool(entry["destructible"]):
			continue

		var dist: float = _distance_to_aabb(origin, entry["aabb"] as AABB)
		if dist <= radius:
			var dmg: float = _damage_at(damage, dist, radius)
			var new_hp: float = float(_hp.get(bid, entry["max_hp"])) - dmg
			_hp[bid] = new_hp
			if new_hp <= 0.0:
				_hp[bid] = 0.0
				_destroyed[bid] = true
				direct_destroyed.append(entry["block"] as Block)
				direct_ids.append(bid)
			else:
				damaged_ids.append(bid)
				var max_hp: float = maxf(float(entry["max_hp"]), 1.0)
				var dmg_scorch: float = clampf(1.0 - (new_hp / max_hp), 0.25, 0.80)
				scorch_map[bid] = maxf(float(scorch_map.get(bid, 0.0)), dmg_scorch)
		elif dist <= outer_radius:
			var rim_span: float = maxf(outer_radius - radius, 0.001)
			var rim_amt: float = clampf(1.0 - (dist - radius) / rim_span, 0.15, 0.70)
			scorch_map[bid] = maxf(float(scorch_map.get(bid, 0.0)), rim_amt)

	# 2. Structural collapse (Loose-FEA solver or legacy pure-connectivity BFS)
	var t_damage := Time.get_ticks_usec()
	var collapsed_blocks: Array[Block] = []
	var collapsed_set: Dictionary = {}
	var immediate_islands: Array[Dictionary] = []
	var fracture_waves: Array[Dictionary] = []
	var stress_map: Dictionary = {}
	var pending_fracture_id: int = 0

	if _use_structural_fea and _structural_solver != null:
		if not direct_ids.is_empty():
			var fea := _try_consume_prediction(pred_key, origin, direct_ids)
			if fea.is_empty():
				var fea_opts := {
					"max_waves": _max_fracture_waves,
					"local_radius": maxf(_support_radius, BlockStructuralSolver.DEFAULT_LOCAL_RADIUS),
				}
				if _async_active():
					fea = _begin_async_fracture(direct_ids, origin, fea_opts)
				else:
					fea = _structural_solver.solve_after_removal(direct_ids, fea_opts)
			immediate_islands = fea["immediate_islands"]
			fracture_waves = fea["fracture_waves"]
			stress_map = fea["stress_map"]
			pending_fracture_id = int(fea.get("pending_fracture_id", 0))

			# Always commit Wave 0 immediate disconnected islands right away
			for isl: Dictionary in immediate_islands:
				for cid: String in isl.get("block_ids", []):
					if _destroyed.has(cid) or not _entries.has(cid):
						continue
					_destroyed[cid] = true
					_hp[cid] = 0.0
					collapsed_set[cid] = true
					if _entries[cid]["block"] != null:
						collapsed_blocks.append(_entries[cid]["block"] as Block)

			# When defer_fracture_waves == false (default), commit fracture waves
			# immediately too for backwards compatibility with non-queued callers.
			if not _defer_fracture_waves:
				for w: Dictionary in fracture_waves:
					for isl: Dictionary in w.get("detached_islands", []):
						for cid: String in isl.get("block_ids", []):
							if _destroyed.has(cid) or not _entries.has(cid):
								continue
							_destroyed[cid] = true
							_hp[cid] = 0.0
							collapsed_set[cid] = true
							if _entries[cid]["block"] != null:
								collapsed_blocks.append(_entries[cid]["block"] as Block)
		elif not _async_active():
			stress_map = _structural_solver.get_stress_map()
	elif not direct_ids.is_empty() and collapse_cap > 0:
		collapsed_blocks = _find_unsupported_blocks(direct_ids, origin, collapse_cap)
		for cb: Block in collapsed_blocks:
			_destroyed[cb.block_id] = true
			_hp[cb.block_id] = 0.0
			collapsed_set[cb.block_id] = true

	# 3. Apply world mutations (mesh hide/scorch, collision removal, unmerged nodes, registry)
	var t_solve := Time.get_ticks_usec()
	var t_mesh := t_solve
	var t_collision := t_solve
	var t_nodes := t_solve
	var all_removed_blocks: Array[Block] = []
	all_removed_blocks.append_array(direct_destroyed)
	all_removed_blocks.append_array(collapsed_blocks)

	var all_removed_ids: Array[String] = []
	var removed_set: Dictionary = {}
	var chain_blocks: Array[Block] = []

	for blk: Block in all_removed_blocks:
		var bid: String = blk.block_id
		all_removed_ids.append(bid)
		removed_set[bid] = true
		scorch_map.erase(bid)
		if bool(_entries[bid]["explosive"]):
			chain_blocks.append(blk)

	if _world_root != null and is_instance_valid(_world_root):
		var delta_tints: Dictionary = _compute_delta_stress_colors() if _stress_overlay_enabled else {}
		var scorch_now: Dictionary = scorch_map
		if _defer_scorch and not scorch_map.is_empty():
			for sid in scorch_map:
				_pending_scorch[sid] = maxf(float(_pending_scorch.get(sid, 0.0)), float(scorch_map[sid]))
			_pending_scorch_frame = Engine.get_process_frames()
			scorch_now = {}
		if not all_removed_ids.is_empty() or not scorch_now.is_empty() or not delta_tints.is_empty():
			BlockMeshMerger.apply_batch_updates(_world_root, all_removed_ids, scorch_now, delta_tints, _world_mesh_indices())
		t_mesh = Time.get_ticks_usec()
		t_collision = t_mesh
		t_nodes = t_mesh
		if not all_removed_ids.is_empty():
			_remove_merged_collision_shapes(removed_set)
			t_collision = Time.get_ticks_usec()
			_hide_unmerged_block_nodes(all_removed_blocks)
			t_nodes = Time.get_ticks_usec()

	if _registry != null and is_instance_valid(_registry):
		_registry.unregister_many(all_removed_ids)
	var t_end := Time.get_ticks_usec()
	_last_blast_profile = {
		"damage_ms": float(t_damage - t_start) / 1000.0,
		"solve_ms": float(t_solve - t_damage) / 1000.0,
		"mesh_ms": float(t_mesh - t_solve) / 1000.0,
		"collision_ms": float(t_collision - t_mesh) / 1000.0,
		"nodes_ms": float(t_nodes - t_collision) / 1000.0,
		"registry_ms": float(t_end - t_nodes) / 1000.0,
		"total_ms": float(t_end - t_start) / 1000.0,
		"removed": all_removed_ids.size(),
		"scorched": scorch_map.size(),
	}

	return {
		"destroyed_blocks": direct_destroyed,
		"collapsed_blocks": collapsed_blocks,
		"collapsed_set": collapsed_set,
		"damaged_ids": damaged_ids,
		"scorch_map": scorch_map,
		"chain_blocks": chain_blocks,
		"immediate_islands": immediate_islands,
		"fracture_waves": fracture_waves,
		"stress_map": stress_map,
		"pending_fracture_id": pending_fracture_id,
	}


## Local bounded BFS to find surviving destructible connected components that
## lost their path to ground or any indestructible/anchor block.
func _find_unsupported_blocks(
	destroyed_ids: Array[String],
	origin: Vector3,
	max_collapse: int
) -> Array[Block]:
	# Gather surviving destructible neighbors near any newly destroyed block
	var seed_set: Dictionary = {}
	for did: String in destroyed_ids:
		var d_entry: Dictionary = _entries[did]
		var probe: AABB = (d_entry["aabb"] as AABB).grow(COLLAPSE_SEED_MARGIN)
		for nid: String in _query_aabb(probe):
			if _destroyed.has(nid) or seed_set.has(nid):
				continue
			var n_entry: Dictionary = _entries[nid]
			if bool(n_entry["destructible"]):
				seed_set[nid] = true

	if seed_set.is_empty():
		return []

	var confirmed_anchored: Dictionary = {}  # block_id -> true
	var confirmed_collapsed: Dictionary = {} # block_id -> true
	var collapsed_blocks: Array[Block] = []

	for seed_id: String in seed_set:
		if confirmed_anchored.has(seed_id) or confirmed_collapsed.has(seed_id):
			continue
		if collapsed_blocks.size() >= max_collapse:
			break

		var queue: Array[String] = [seed_id]
		var comp_visited: Dictionary = {seed_id: true}
		var comp_ids: Array[String] = []
		var is_anchored := false

		while not queue.is_empty():
			var cur_id: String = queue.pop_front()
			comp_ids.append(cur_id)

			if confirmed_anchored.has(cur_id) or _is_block_anchored(cur_id):
				is_anchored = true
				break

			var cur_entry: Dictionary = _entries[cur_id]
			var cur_center: Vector3 = cur_entry["center"]
			if cur_center.distance_to(origin) > _support_radius or comp_ids.size() > max_collapse:
				# Reached the local search boundary without losing support —
				# treat as anchored so we never falsely collapse distant terrain.
				is_anchored = true
				break

			var touch_box: AABB = (cur_entry["aabb"] as AABB).grow(ADJACENCY_TOLERANCE)
			for nb_id: String in _query_aabb(touch_box):
				if nb_id == cur_id or _destroyed.has(nb_id):
					continue
				var nb_entry: Dictionary = _entries[nb_id]
				if not touch_box.intersects(nb_entry["aabb"] as AABB):
					continue
				if not bool(nb_entry["destructible"]):
					# Touching a surviving indestructible/anchor/static block!
					if bool(nb_entry["indestructible"]):
						is_anchored = true
						break
					continue
				if confirmed_anchored.has(nb_id):
					is_anchored = true
					break
				if not comp_visited.has(nb_id):
					comp_visited[nb_id] = true
					queue.append(nb_id)

			if is_anchored:
				break

		if is_anchored:
			for cid: String in comp_ids:
				confirmed_anchored[cid] = true
		else:
			for cid: String in comp_ids:
				if confirmed_collapsed.has(cid):
					continue
				confirmed_collapsed[cid] = true
				collapsed_blocks.append(_entries[cid]["block"] as Block)
				if collapsed_blocks.size() >= max_collapse:
					break

	return collapsed_blocks


func _is_block_anchored(block_id: String) -> bool:
	var entry: Dictionary = _entries[block_id]
	if bool(entry["grounded"]):
		return true
	var touch_box: AABB = (entry["aabb"] as AABB).grow(ADJACENCY_TOLERANCE)
	for nb_id: String in _query_aabb(touch_box):
		if nb_id == block_id or _destroyed.has(nb_id):
			continue
		var nb_entry: Dictionary = _entries[nb_id]
		if bool(nb_entry["indestructible"]) and touch_box.intersects(nb_entry["aabb"] as AABB):
			return true
	return false


# =========================================================================
# Indexing, Spatial Grid, and Snapshots
# =========================================================================

func _clear_state() -> void:
	cancel_all_predictions()
	_last_stress_colors.clear()
	_async_fracture = false
	_next_continuation_id = 1
	_predictive_hits = 0
	_predictive_misses = 0
	_last_blast_profile = {}
	_defer_scorch = false
	_pending_scorch = {}
	_pending_scorch_frame = -1
	_scorch_budget_usec = 0
	_world_root = null
	_registry = null
	_ground_y = 0.0
	_support_radius = DEFAULT_SUPPORT_RADIUS
	_max_collapse_depth = DEFAULT_MAX_COLLAPSE_DEPTH
	_default_hp = DEFAULT_HP
	_edge_damage = DEFAULT_EDGE_DAMAGE
	_hp_by_thickness = false
	_thickness_ref = DEFAULT_THICKNESS_REF
	_material_hp = {}
	_anchor_checker = Callable()
	_use_structural_fea = true
	_defer_fracture_waves = false
	_max_fracture_waves = BlockStructuralSolver.DEFAULT_MAX_WAVES
	_fea_config.clear()
	_structural_solver = null
	_stress_overlay_enabled = false
	_entries.clear()
	_hp.clear()
	_destroyed.clear()
	_destructible_total = 0
	_spatial_grid.clear()
	_collision_snapshots.clear()
	_hidden_unmerged.clear()
	_drop_world_cache()


func _apply_config(cfg: Dictionary) -> void:
	_fea_config = cfg.duplicate()
	if cfg.has("ground_y"):
		_ground_y = float(cfg["ground_y"])
	if cfg.has("registry") and cfg["registry"] is BlockRegistry:
		_registry = cfg["registry"] as BlockRegistry
	if cfg.has("support_radius"):
		_support_radius = maxf(float(cfg["support_radius"]), 2.0)
	if cfg.has("max_collapse_depth"):
		_max_collapse_depth = maxi(int(cfg["max_collapse_depth"]), 0)
	elif cfg.has("max_collapse_blocks"):
		_max_collapse_depth = maxi(int(cfg["max_collapse_blocks"]), 0)
	if cfg.has("default_hp"):
		_default_hp = maxf(float(cfg["default_hp"]), 1.0)
	if cfg.has("material_hp") and cfg["material_hp"] is Dictionary:
		_material_hp = (cfg["material_hp"] as Dictionary).duplicate()
	if cfg.has("hp_by_thickness"):
		_hp_by_thickness = bool(cfg["hp_by_thickness"])
	if cfg.has("thickness_ref"):
		_thickness_ref = maxf(float(cfg["thickness_ref"]), 0.01)
	if cfg.has("edge_damage"):
		_edge_damage = clampf(float(cfg["edge_damage"]), 0.0, 1.0)
	if cfg.has("anchor_checker") and cfg["anchor_checker"] is Callable:
		_anchor_checker = cfg["anchor_checker"] as Callable
	if cfg.has("use_structural_fea"):
		_use_structural_fea = bool(cfg["use_structural_fea"])
	if cfg.has("defer_fracture_waves"):
		_defer_fracture_waves = bool(cfg["defer_fracture_waves"])
	if cfg.has("max_fracture_waves"):
		_max_fracture_waves = maxi(int(cfg["max_fracture_waves"]), 1)
	if cfg.has("async_fracture"):
		_async_fracture = bool(cfg["async_fracture"])
	if cfg.has("defer_scorch"):
		_defer_scorch = bool(cfg["defer_scorch"])
	if cfg.has("scorch_budget_usec"):
		_scorch_budget_usec = maxi(int(cfg["scorch_budget_usec"]), 0)


func _index_block(block: Block) -> void:
	var bounds := _compute_world_bounds(block)
	var aabb: AABB = bounds["aabb"]
	var is_indestr_tag: bool = block.has_tag("indestructible") or block.has_tag("anchor")
	var is_destructible: bool = (
		not is_indestr_tag
		and (
			block.has_tag("destructible")
			or block.has_tag("explosive")
			or block.interaction == BlockCategories.INTERACT_DESTRUCTIBLE
		)
	)
	var is_solid_anchor: bool = (
		is_indestr_tag
		or block.category == BlockCategories.TERRAIN
		or (not is_destructible and block.interaction != BlockCategories.INTERACT_NONE and block.interaction != BlockCategories.INTERACT_TRIGGER)
	)
	var is_explosive: bool = block.has_tag("explosive")
	var is_grounded: bool = (
		block.has_tag("anchor")
		or block.category == BlockCategories.TERRAIN
		or aabb.position.y <= _ground_y + GROUND_ANCHOR_TOLERANCE
	)
	if not is_grounded and _anchor_checker.is_valid():
		is_grounded = bool(_anchor_checker.call(block))

	var thickness: float = structural_thickness(bounds["size"] as Vector3)
	var max_hp: float = _resolve_block_hp(block, thickness)
	var base_color: Color = BlockMaterials.get_color(block.material_id)
	var final_color := Color(
		base_color.r * block.color_tint.r,
		base_color.g * block.color_tint.g,
		base_color.b * block.color_tint.b,
		base_color.a * block.color_tint.a
	)

	var exp_radius: float = float(block.params.get("explosion_radius", block.params.get("blast_radius", DEFAULT_EXPLOSION_RADIUS)))
	var exp_damage: float = float(block.params.get("explosion_damage", block.params.get("blast_damage", DEFAULT_EXPLOSION_DAMAGE)))

	var entry := {
		"id": block.block_id,
		"block": block,
		"center": bounds["center"],
		"size": bounds["size"],
		"aabb": aabb,
		"material": block.material_id,
		"color": final_color,
		"tags": block.tags.duplicate(),
		"destructible": is_destructible,
		"indestructible": is_solid_anchor,
		"explosive": is_explosive,
		"grounded": is_grounded,
		"max_hp": max_hp,
		"thickness": thickness,
		"explosion_radius": exp_radius,
		"explosion_damage": exp_damage,
	}

	_entries[block.block_id] = entry
	_hp[block.block_id] = max_hp
	if is_destructible:
		_destructible_total += 1

	_grid_insert(block.block_id, aabb)


## A block's HP: its own params.hp as written, or its material's HP, scaled by how thick
## it is when "hp_by_thickness" is on. An explosive stays as touchy as it was.
func _resolve_block_hp(block: Block, thickness: float) -> float:
	if block.params.has("hp"):
		return maxf(float(block.params["hp"]), 1.0)
	if block.has_tag("explosive"):
		return 15.0
	var base: float = _material_base_hp(block)
	if not _hp_by_thickness:
		return base
	return maxf(base * clampf(thickness / _thickness_ref, THICKNESS_HP_MIN_SCALE, THICKNESS_HP_MAX_SCALE), 1.0)


func _material_base_hp(block: Block) -> float:
	if _material_hp.has(block.material_id):
		return maxf(float(_material_hp[block.material_id]), 1.0)
	if block.has_tag("glass") or block.material_id == "glass":
		return 15.0
	if block.material_id in ["wood", "wood_light", "wood_dark", "wood_plank"]:
		return 35.0
	if block.material_id in ["stone", "concrete", "brick", "keep_stone"]:
		return 65.0
	return _default_hp


## The box a block fills in its own frame, in metres (a round shape's is the box round
## it). What the engine measures a block by: its bounds, its thickness, its HP.
static func block_dims(block: Block) -> Vector3:
	var s: Vector3 = block.collision_size
	match block.collision_shape:
		BlockCategories.SHAPE_CYLINDER, BlockCategories.SHAPE_CAPSULE, BlockCategories.SHAPE_SPHERE, BlockCategories.SHAPE_CONE, BlockCategories.SHAPE_DOME, BlockCategories.SHAPE_ROCK:
			var h: float = s.y if s.y > 0.001 else s.x * 2.0
			return Vector3(s.x * 2.0, h, s.x * 2.0) * block.scale_factor
		BlockCategories.SHAPE_TORUS, BlockCategories.SHAPE_ARCH:
			var ring_h: float = maxf((s.y - s.x) * 2.0, 0.5)
			return Vector3(s.y * 2.0, ring_h, s.y * 2.0) * block.scale_factor
	return s * block.scale_factor


func _compute_world_bounds(block: Block) -> Dictionary:
	var dims: Vector3 = block_dims(block)

	var center: Vector3
	var rot_basis: Basis
	if block.node != null and is_instance_valid(block.node) and block.node.is_inside_tree():
		var gt: Transform3D = block.node.global_transform
		center = gt * block.collision_offset
		rot_basis = gt.basis.orthonormalized()
	else:
		rot_basis = Basis.from_euler(Vector3(block.rotation_x, block.rotation_y, block.rotation_z))
		var local_center: Vector3 = block.position + rot_basis * (block.collision_offset * block.scale_factor)
		if _world_root != null and is_instance_valid(_world_root) and _world_root.is_inside_tree():
			center = _world_root.global_transform * local_center
			rot_basis = (_world_root.global_transform.basis * rot_basis).orthonormalized()
		else:
			center = local_center

	var half: Vector3 = dims * 0.5
	var wx: float = absf(rot_basis.x.x) * half.x + absf(rot_basis.y.x) * half.y + absf(rot_basis.z.x) * half.z
	var wy: float = absf(rot_basis.x.y) * half.x + absf(rot_basis.y.y) * half.y + absf(rot_basis.z.y) * half.z
	var wz: float = absf(rot_basis.x.z) * half.x + absf(rot_basis.y.z) * half.y + absf(rot_basis.z.z) * half.z
	var half_ext := Vector3(wx, wy, wz)
	return {
		"center": center,
		"size": dims,
		"aabb": AABB(center - half_ext, half_ext * 2.0),
	}


func _grid_insert(block_id: String, box: AABB) -> void:
	var min_c := _cell_of(box.position)
	var max_c := _cell_of(box.end)
	for cx in range(min_c.x, max_c.x + 1):
		for cy in range(min_c.y, max_c.y + 1):
			for cz in range(min_c.z, max_c.z + 1):
				var key := Vector3i(cx, cy, cz)
				if not _spatial_grid.has(key):
					_spatial_grid[key] = []
				(_spatial_grid[key] as Array).append(block_id)


func _query_sphere(origin: Vector3, radius: float) -> Array[String]:
	var r_vec := Vector3(radius, radius, radius)
	return _query_aabb(AABB(origin - r_vec, r_vec * 2.0))


func _query_aabb(box: AABB) -> Array[String]:
	var seen: Dictionary = {}
	var out: Array[String] = []
	var min_c := _cell_of(box.position)
	var max_c := _cell_of(box.end)
	for cx in range(min_c.x, max_c.x + 1):
		for cy in range(min_c.y, max_c.y + 1):
			for cz in range(min_c.z, max_c.z + 1):
				var key := Vector3i(cx, cy, cz)
				if not _spatial_grid.has(key):
					continue
				var bucket: Array = _spatial_grid[key]
				for bid: String in bucket:
					if not seen.has(bid):
						seen[bid] = true
						out.append(bid)
	return out


func _cell_of(p: Vector3) -> Vector3i:
	return Vector3i(
		int(floorf(p.x / SPATIAL_CELL_SIZE)),
		int(floorf(p.y / SPATIAL_CELL_SIZE)),
		int(floorf(p.z / SPATIAL_CELL_SIZE))
	)


static func _distance_to_aabb(point: Vector3, box: AABB) -> float:
	var pmin: Vector3 = box.position
	var pmax: Vector3 = box.end
	var clamped := Vector3(
		clampf(point.x, pmin.x, pmax.x),
		clampf(point.y, pmin.y, pmax.y),
		clampf(point.z, pmin.z, pmax.z)
	)
	return point.distance_to(clamped)


func _format_block_result(entry: Dictionary, is_collapsed: bool) -> Dictionary:
	return {
		"id": entry["id"],
		"center": entry["center"],
		"size": entry["size"],
		"color": entry["color"],
		"material": entry["material"],
		"tags": entry["tags"],
		"is_collapsed": is_collapsed,
		"block": entry["block"],
		"thickness": entry["thickness"],
		"max_hp": entry["max_hp"],
		"explosion_radius": entry["explosion_radius"],
		"explosion_damage": entry["explosion_damage"],
	}


func _snapshot_merged_bodies() -> void:
	if _world_root == null or not is_instance_valid(_world_root):
		return
	var stack: Array[Node] = [_world_root]
	while not stack.is_empty():
		var n: Node = stack.pop_back()
		if n is StaticBody3D and n.has_meta(BlockCollisionMerger.META_MERGED):
			var iid: int = n.get_instance_id()
			if not _collision_snapshots.has(iid):
				var body := n as StaticBody3D
				var rid := body.get_rid()
				var ids: PackedStringArray = body.get_meta(BlockCollisionMerger.META_SHAPE_IDS, PackedStringArray()).duplicate()
				_map_shape_bodies(body, ids)
				var held: Array = body.get_meta("_held_shapes", []).duplicate()
				var xforms: Array[Transform3D] = []
				var shape_count := PhysicsServer3D.body_get_shape_count(rid)
				for i in range(mini(ids.size(), shape_count)):
					xforms.append(PhysicsServer3D.body_get_shape_transform(rid, i))
				var has_surfaces := body.has_meta(BlockCollisionMerger.META_SHAPE_SURFACES)
				var has_placements := body.has_meta(BlockCollisionMerger.META_SHAPE_PLACEMENTS)
				var has_containers := body.has_meta(BlockCollisionMerger.META_SHAPE_CONTAINERS)
				_collision_snapshots[iid] = {
					"body": body,
					"ids": ids,
					"has_surfaces": has_surfaces,
					"surfaces": (body.get_meta(BlockCollisionMerger.META_SHAPE_SURFACES) as PackedStringArray).duplicate() if has_surfaces else PackedStringArray(),
					"has_placements": has_placements,
					"placements": (body.get_meta(BlockCollisionMerger.META_SHAPE_PLACEMENTS) as PackedStringArray).duplicate() if has_placements else PackedStringArray(),
					"has_containers": has_containers,
					"containers": (body.get_meta(BlockCollisionMerger.META_SHAPE_CONTAINERS) as PackedStringArray).duplicate() if has_containers else PackedStringArray(),
					"held_shapes": held,
					"transforms": xforms,
				}
		for child in n.get_children():
			stack.append(child)


func _remove_merged_collision_shapes(removed_set: Dictionary) -> void:
	if removed_set.is_empty() or _world_root == null or not is_instance_valid(_world_root):
		return
	if _collision_snapshots.is_empty():
		# Nothing was merged when setup() looked. Look again, as the blast path does.
		_snapshot_merged_bodies()
		if _collision_snapshots.is_empty():
			return
	# Hand each merged body only the ids that live in it. A body that has gone away
	# means the world was rebuilt under us: look again, once.
	var per_body: Dictionary = {}  # instance id -> [body, ids set]
	var stale := false
	for bid in removed_set:
		var where: Variant = _shape_bodies.get(bid)
		# typeof, not `== null` or `is`: a freed body must read as stale, not as absent.
		var kind: int = typeof(where)
		if kind == TYPE_NIL:
			continue
		if kind == TYPE_ARRAY:
			for b in (where as Array):
				if not _file_shape_removal(b, bid, per_body):
					stale = true
		elif not _file_shape_removal(where, bid, per_body):
			stale = true
	if stale:
		_collision_fallback_walk(removed_set)
		return
	for iid in per_body:
		var item: Array = per_body[iid]
		BlockCollisionMerger.remove_shapes_of(item[0] as StaticBody3D, item[1] as Dictionary)


## File `bid` under its body in `per_body`. False when the body is gone.
func _file_shape_removal(body_v: Variant, bid: Variant, per_body: Dictionary) -> bool:
	if typeof(body_v) != TYPE_OBJECT or not is_instance_valid(body_v):
		return false
	var iid: int = (body_v as Object).get_instance_id()
	var item = per_body.get(iid)
	if item == null:
		item = [body_v, {}]
		per_body[iid] = item
	((item as Array)[1] as Dictionary)[bid] = true
	return true


## The original, slow way: walk every node for merged bodies. Used when a cached body
## turned out to be freed, and it rebuilds the id -> body map from what it finds.
func _collision_fallback_walk(removed_set: Dictionary) -> void:
	_shape_bodies.clear()
	var stack: Array[Node] = [_world_root]
	while not stack.is_empty():
		var n: Node = stack.pop_back()
		if n is StaticBody3D and n.has_meta(BlockCollisionMerger.META_MERGED):
			var body := n as StaticBody3D
			BlockCollisionMerger.remove_shapes_of(body, removed_set)
			_map_shape_bodies(body, body.get_meta(BlockCollisionMerger.META_SHAPE_IDS, PackedStringArray()))
		for child in n.get_children():
			stack.append(child)


func _map_shape_bodies(body: StaticBody3D, ids: PackedStringArray) -> void:
	for sid: String in ids:
		var cur: Variant = _shape_bodies.get(sid)
		var kind: int = typeof(cur)
		if kind == TYPE_ARRAY:
			if not (cur as Array).has(body):
				(cur as Array).append(body)
		elif kind != TYPE_OBJECT or not is_instance_valid(cur):
			_shape_bodies[sid] = body
		elif not is_same(cur, body):
			_shape_bodies[sid] = [cur, body]


## The destruct indices of every merged mesh under the world root, collected once.
## Re-collected when an owner has been freed or handed a different index.
func _world_mesh_indices() -> Array[Dictionary]:
	if _world_root == null or not is_instance_valid(_world_root):
		return []
	var good: bool = not _mesh_indices.is_empty()
	if good:
		for i in range(_mesh_index_owners.size()):
			var owner_v: Variant = _mesh_index_owners[i]
			if typeof(owner_v) != TYPE_OBJECT or not is_instance_valid(owner_v) \
					or not is_same((owner_v as Node).get_meta(BlockMeshMerger.META_DESTRUCT_INDEX, null), _mesh_indices[i]):
				good = false
				break
	if not good:
		_mesh_indices.clear()
		_mesh_index_owners.clear()
		var stack: Array[Node] = [_world_root]
		while not stack.is_empty():
			var n: Node = stack.pop_back()
			if n.has_meta(BlockMeshMerger.META_DESTRUCT_INDEX):
				var idx = n.get_meta(BlockMeshMerger.META_DESTRUCT_INDEX)
				if idx is Dictionary:
					_mesh_indices.append(idx as Dictionary)
					_mesh_index_owners.append(n)
			for child in n.get_children():
				stack.append(child)
	return _mesh_indices


func _drop_world_cache() -> void:
	_mesh_indices.clear()
	_mesh_index_owners.clear()
	_shape_bodies.clear()


## Look at the world under the root again. Call it after merging NEW geometry there
## once setup() has run: a merged mesh root or collision body added later is otherwise
## not found, so its blocks would not hide or lose their collision. setup() does this
## itself, and a merged mesh or body that is FREED is noticed without it.
## A body it has not seen is snapshotted as it is now, which is what reset_all() puts back.
func refresh_world_cache() -> void:
	_mesh_indices.clear()
	_mesh_index_owners.clear()
	_snapshot_merged_bodies()


func _hide_unmerged_block_nodes(blocks: Array[Block]) -> void:
	for blk: Block in blocks:
		if blk.node == null or not is_instance_valid(blk.node):
			continue
		var node: Node3D = blk.node
		var disabled_shapes: Array[CollisionShape3D] = []
		var stack: Array[Node] = [node]
		while not stack.is_empty():
			var cur: Node = stack.pop_back()
			if cur is CollisionShape3D:
				var cs := cur as CollisionShape3D
				if not cs.disabled:
					cs.disabled = true
					disabled_shapes.append(cs)
			for ch in cur.get_children():
				stack.append(ch)
		if node.visible or not disabled_shapes.is_empty():
			node.visible = false
			_hidden_unmerged.append({
				"node": node,
				"disabled_shapes": disabled_shapes,
			})
