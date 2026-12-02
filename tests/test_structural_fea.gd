extends Node3D
## Test suite 6/6: Loose-FEA Structural Stress Graph, Progressive Fracture
## Waves, BlockDynamicChunk Compound Rigid Bodies, and Stress Vision Overlay.

var _pass_count := 0
var _fail_count := 0
var _test_count := 0


func _ready() -> void:
	print("")
	print("=".repeat(60))
	print("  STRUCTURAL FEA & DYNAMIC CHUNKS TEST SUITE")
	print("=".repeat(60))

	if BlockMaterials.shader_path.is_empty():
		BlockMaterials.shader_path = "res://assets/shaders/block_world.gdshader"

	_test_profiles_and_glass_zero_load()
	await _test_tower_equilibrium_single_pillar_and_two_pillar_collapse()
	_test_bridge_multi_wave_cascade()
	_test_dynamic_chunk_creation_and_shape_cap()
	await _test_tint_blocks_and_stress_vision_overlay()
	_test_hanging_tension_overturning_and_predictive_async()
	_test_split_solve_and_component_versions()
	_test_async_fracture_waves()
	_test_regional_solve_matches_whole_solve()

	print("")
	print("=".repeat(60))
	var total := _pass_count + _fail_count
	if _fail_count == 0:
		print("  ALL %d TESTS PASSED" % total)
	else:
		print("  %d PASSED, %d FAILED (of %d)" % [_pass_count, _fail_count, total])
	print("=".repeat(60))
	print("")

	get_tree().quit(0 if _fail_count == 0 else 1)


func _assert(condition: bool, test_name: String) -> void:
	_test_count += 1
	if condition:
		_pass_count += 1
		print("  PASS  %s" % test_name)
	else:
		_fail_count += 1
		print("  FAIL  %s" % test_name)


func _section(title: String) -> void:
	print("")
	print("--- %s ---" % title)


func _make_box(
	bname: String,
	size: Vector3,
	pos: Vector3,
	tags: PackedStringArray = PackedStringArray(["destructible"]),
	material: String = "concrete",
	params: Dictionary = {}
) -> Block:
	var b := Block.new()
	b.block_name = bname
	b.category = BlockCategories.STRUCTURE
	b.collision_shape = BlockCategories.SHAPE_BOX
	b.collision_size = size
	b.position = pos
	b.interaction = BlockCategories.INTERACT_SOLID
	b.material_id = material
	b.tags = tags
	b.params = params.duplicate(true)
	b.ensure_id()
	return b


# =========================================================================
# 1. Material Profiles & Glass Zero-Load Rule
# =========================================================================

func _test_profiles_and_glass_zero_load() -> void:
	_section("BlockStructuralSolver — Material Profiles & Glass Zero-Load Rule")

	var p_pillar := BlockStructuralSolver.resolve_profile(PackedStringArray(["destructible", "support"]), "stone", "blast_pillar")
	var p_slab := BlockStructuralSolver.resolve_profile(PackedStringArray(["destructible"]), "wood_plank", "blast_floor_slab")
	var p_conc := BlockStructuralSolver.resolve_profile(PackedStringArray(["destructible"]), "concrete", "wall")
	var p_wood := BlockStructuralSolver.resolve_profile(PackedStringArray(["destructible", "crate"]), "wood_light", "crate")
	var p_neon := BlockStructuralSolver.resolve_profile(PackedStringArray(["destructible", "neon"]), "glow_yellow", "trim")
	var p_glass := BlockStructuralSolver.resolve_profile(PackedStringArray(["destructible", "glass"]), "glass", "window")
	var p_custom := BlockStructuralSolver.resolve_profile(PackedStringArray(["destructible"]), "concrete", "wall", {"shear_cap": 99.0, "max_cantilever_m": 4.5})

	_assert(p_pillar["name"] == "pillar" and is_equal_approx(float(p_pillar["compression_cap"]), 260.0),
		"pillar profile resolved with compression_cap=260")
	_assert(p_slab["name"] == "slab" and is_equal_approx(float(p_slab["max_cantilever_m"]), 3.4),
		"slab profile resolved with max_cantilever_m=3.4")
	_assert(p_conc["name"] == "concrete" and is_equal_approx(float(p_conc["shear_cap"]), 38.0),
		"concrete profile resolved with shear_cap=38")
	_assert(p_wood["name"] == "wood" and is_equal_approx(float(p_wood["density"]), 0.85),
		"wood profile resolved with density=0.85")
	_assert(p_neon["name"] == "neon" and is_equal_approx(float(p_neon["density"]), 0.35),
		"neon profile resolved with density=0.35")
	_assert(p_glass["name"] == "glass" and bool(p_glass["is_glass"]) and float(p_glass["compression_cap"]) <= 6.0,
		"glass profile flagged is_glass with near-zero load capacity")
	_assert(is_equal_approx(float(p_custom["shear_cap"]), 99.0) and is_equal_approx(float(p_custom["max_cantilever_m"]), 4.5),
		"params overrides apply cleanly to structural profile")

	# Glass-only support test: concrete slab rests on 1 pillar + 1 glass pane on the ground.
	# Removing the single concrete pillar MUST detach the concrete slab immediately
	# even though the glass pane still touches the slab!
	var entries := {
		"ground": {
			"id": "ground",
			"center": Vector3(0, -0.5, 0),
			"size": Vector3(12, 1, 12),
			"material": "concrete",
			"tags": PackedStringArray(["indestructible", "anchor"]),
			"is_anchor": true,
		},
		"pillar": {
			"id": "pillar",
			"center": Vector3(-1.5, 1.0, 0),
			"size": Vector3(1.0, 2.0, 1.0),
			"material": "stone",
			"tags": PackedStringArray(["destructible", "support"]),
		},
		"glass_pane": {
			"id": "glass_pane",
			"center": Vector3(1.5, 1.0, 0),
			"size": Vector3(1.0, 2.0, 1.0),
			"material": "glass",
			"tags": PackedStringArray(["destructible", "glass"]),
		},
		"roof_concrete": {
			"id": "roof_concrete",
			"center": Vector3(0.0, 2.5, 0),
			"size": Vector3(4.0, 1.0, 1.0),
			"material": "concrete",
			"tags": PackedStringArray(["destructible"]),
		},
	}

	var solver := BlockStructuralSolver.new()
	solver.setup(entries, 0.0)
	var eq := solver.validate_equilibrium()
	_assert(bool(eq["stable"]), "Intact pillar+glass+roof starts in equilibrium")

	var res := solver.solve_after_removal(["pillar"])
	var detached: Array = res["all_detached_ids"]
	_assert("roof_concrete" in detached,
		"Glass pane cannot hold up concrete roof — roof_concrete detaches when pillar removed")
	_assert(res["immediate_islands"].size() >= 1,
		"Glass-only supported slab detaches in Wave 0 immediate_islands")


# =========================================================================
# 2. Tower Equilibrium, 1-Pillar Cantilever Partial Collapse, 2-Pillar Multi-Wave
#    Collapse, Deferred Wave Commit & Repeatable Reset
# =========================================================================

func _build_fea_tower(root: Node3D) -> Dictionary:
	var blocks: Array = []
	# Indestructible plaza floor (top at Y=0)
	var plaza := _make_box("plaza_anchor", Vector3(30, 1, 30), Vector3(0, -0.5, 0),
		PackedStringArray(["indestructible", "anchor"]), "concrete")
	blocks.append(plaza)

	# 4 corner pillars at (+-3.5, +-3.5), height 3.0m (Y=0..3) and upper pillars (Y=4..7)
	var corners := [Vector2(-3.5, -3.5), Vector2(3.5, -3.5), Vector2(-3.5, 3.5), Vector2(3.5, 3.5)]
	var lower_pillars: Array[Block] = []
	for ci in range(corners.size()):
		var c: Vector2 = corners[ci]
		var p_low := _make_box("pillar_f1_%d" % ci, Vector3(1.2, 3.0, 1.2), Vector3(c.x, 1.5, c.y),
			PackedStringArray(["destructible", "support"]), "stone", {"hp": 60.0, "voxel_size": 1.6})
		var p_low_sliced := BlockVoxelSlicer.slice_blocks([p_low], 1.6, 27)
		blocks.append_array(p_low_sliced)
		lower_pillars.append(p_low_sliced[0])

		# Second-story corner columns directly above F1 deck (Y=4..7)
		var p_hi := _make_box("pillar_f2_%d" % ci, Vector3(1.2, 3.0, 1.2), Vector3(c.x, 5.5, c.y),
			PackedStringArray(["destructible", "support"]), "stone", {"hp": 60.0, "voxel_size": 1.6})
		blocks.append_array(BlockVoxelSlicer.slice_blocks([p_hi], 1.6, 27))

	# Floor 2 deck spanning all 4 corners (8.2 x 1.0 x 8.2 at Y=3.5) sliced into ~1.6m voxels
	var deck1 := _make_box("tower_floor_slab_1", Vector3(8.2, 1.0, 8.2), Vector3(0, 3.5, 0),
		PackedStringArray(["destructible"]), "concrete", {"hp": 55.0, "voxel_size": 1.65})
	var deck1_cells := BlockVoxelSlicer.slice_blocks([deck1], 1.65, 64)
	blocks.append_array(deck1_cells)

	# Roof deck spanning all 4 corners (8.2 x 1.0 x 8.2 at Y=7.5)
	var deck2 := _make_box("tower_floor_slab_2", Vector3(8.2, 1.0, 8.2), Vector3(0, 7.5, 0),
		PackedStringArray(["destructible"]), "concrete", {"hp": 55.0, "voxel_size": 1.65})
	var deck2_cells := BlockVoxelSlicer.slice_blocks([deck2], 1.65, 64)
	blocks.append_array(deck2_cells)

	# Glass windows between F2 pillars
	var glass_n := _make_box("window_north", Vector3(5.0, 2.0, 0.3), Vector3(0, 5.0, -3.5),
		PackedStringArray(["destructible", "glass"]), "glass", {"hp": 10.0, "voxel_size": 1.7})
	blocks.append_array(BlockVoxelSlicer.slice_blocks([glass_n], 1.7, 16))

	# Rooftop neon sign accent
	var neon := _make_box("roof_neon_trim", Vector3(4.0, 0.6, 0.4), Vector3(0, 8.3, 0),
		PackedStringArray(["destructible", "neon"]), "glow_yellow", {"hp": 20.0, "voxel_size": 1.5})
	blocks.append_array(BlockVoxelSlicer.slice_blocks([neon], 1.5, 16))

	for b in blocks:
		BlockBuilder.build(b, root)

	return {
		"blocks": blocks,
		"corners": corners,
		"lower_pillars": lower_pillars,
	}


func _test_tower_equilibrium_single_pillar_and_two_pillar_collapse() -> void:
	_section("BlockDestructionSystem + FEA — Equilibrium, 1-Pillar Cantilever & 2-Pillar Collapse")

	var root := Node3D.new()
	root.name = "FeaTowerRoot"
	add_child(root)

	var built := _build_fea_tower(root)
	var blocks: Array = built["blocks"]
	var corners: Array = built["corners"]

	await get_tree().process_frame

	BlockMeshMerger.merge(root, blocks, true)
	BlockCollisionMerger.merge(root, blocks)

	var merged_body: StaticBody3D = null
	for c in root.get_children():
		if c is StaticBody3D and c.has_meta(BlockCollisionMerger.META_MERGED):
			merged_body = c
			break
	var orig_shapes := PhysicsServer3D.body_get_shape_count(merged_body.get_rid()) if merged_body else 0

	var sys := BlockDestructionSystem.new()
	sys.setup(root, blocks, {
		"ground_y": 0.0,
		"use_structural_fea": true,
		"defer_fracture_waves": true,
	})

	var solver := sys.get_structural_solver()
	_assert(solver != null, "get_structural_solver() returns BlockStructuralSolver")
	_assert(solver.get_joint_count() > 50, "Joint graph built (%d joints)" % solver.get_joint_count())

	var eq := solver.validate_equilibrium()
	_assert(bool(eq["stable"]) and int(eq["overloaded_joints"]) == 0,
		"Intact 2-story 4-pillar tower starts in 100%% equilibrium (max_stress=%.2f)" % float(eq["max_stress"]))

	var initial_stress := sys.get_stress_map()
	var opposite_corner_pos := Vector3(3.5, 1.5, 3.5)

	# --- Blast 1: Knock out ONE corner pillar (-3.5, 1.5, -3.5) ---
	var blast1 := sys.apply_blast(Vector3(-3.5, 1.5, -3.5), 2.1, 140.0)
	_assert(blast1["destroyed"].size() >= 1, "Blast 1 directly destroyed corner pillar 0 (got %d)" % blast1["destroyed"].size())
	_assert(blast1["chain_triggers"].is_empty(), "Zero fake explosive chain triggers in tower")

	var waves1: Array = blast1["fracture_waves"]
	var imm1: Array = blast1["immediate_islands"]
	var total_detached_1 := 0
	for isl: Dictionary in imm1:
		total_detached_1 += (isl["block_ids"] as Array).size()
	for w: Dictionary in waves1:
		for isl: Dictionary in w["detached_islands"]:
			total_detached_1 += (isl["block_ids"] as Array).size()

	_assert(waves1.size() >= 2, "Single-pillar removal generated multi-wave progressive fracture cascade (got %d waves)" % waves1.size())
	_assert(float(waves1[1]["delay_sec"]) > float(waves1[0]["delay_sec"]),
		"Progressive fracture waves have strictly increasing delay_sec (%.2fs -> %.2fs)" % [float(waves1[0]["delay_sec"]), float(waves1[1]["delay_sec"])])
	_assert(total_detached_1 > 0, "Single-pillar removal detached cantilevered corner blocks (count=%d)" % total_detached_1)

	# Verify deferred waves are NOT committed until commit_fracture_wave() is called
	var first_wave_bid := ""
	for w: Dictionary in waves1:
		for isl: Dictionary in w["detached_islands"]:
			var bids: Array = isl["block_ids"]
			if not bids.is_empty():
				first_wave_bid = bids[0]
				break
		if not first_wave_bid.is_empty():
			break

	if not first_wave_bid.is_empty():
		_assert(not sys.is_destroyed(first_wave_bid),
			"defer_fracture_waves=true keeps wave blocks intact until commit_fracture_wave()")

	# Commit each progressive wave and validate wave structure
	var committed_wave_blocks := 0
	var max_island_size := 0
	var valid_axes := true
	for w: Dictionary in waves1:
		_assert(float(w["delay_sec"]) > 0.0, "Wave %d has positive delay_sec (%.2fs)" % [int(w["wave_index"]), float(w["delay_sec"])])
		_assert((w["snapped_joints"] as Array).size() > 0, "Wave %d reports snapped_joints midpoints" % int(w["wave_index"]))
		var cres := sys.commit_fracture_wave(w)
		committed_wave_blocks += (cres["committed_ids"] as Array).size()
		for isl: Dictionary in cres["detached_islands"]:
			var sz := (isl["block_ids"] as Array).size()
			if sz > max_island_size:
				max_island_size = sz
			var ax: Vector3 = isl["tip_axis"]
			if absf(ax.length() - 1.0) > 0.05:
				valid_axes = false

	_assert(committed_wave_blocks > 0, "commit_fracture_wave committed %d detached blocks" % committed_wave_blocks)
	_assert(max_island_size <= BlockStructuralSolver.MAX_CHUNK_BLOCKS,
		"Every detached island stays within chunk cap <= 22 (max=%d)" % max_island_size)
	_assert(valid_axes, "Every detached island carries a normalized tip_axis")

	if not first_wave_bid.is_empty():
		_assert(sys.is_destroyed(first_wave_bid), "Wave block marked destroyed after commit_fracture_wave()")

	# Key Red Faction check: partial collapse ONLY — opposite side of tower STILL STANDS!
	var ratio_after_1 := sys.get_destruction_ratio()
	_assert(ratio_after_1 > 0.05 and ratio_after_1 < 0.72,
		"1-pillar removal causes partial corner collapse while rest of tower stands (ratio=%.2f)" % ratio_after_1)

	# Verify remaining surviving blocks show non-zero / redistributed stress
	var post_stress := sys.get_stress_map()
	var max_post_stress := 0.0
	for k in post_stress:
		max_post_stress = maxf(max_post_stress, float(post_stress[k]))
	_assert(post_stress.size() > 10 and max_post_stress > 0.05,
		"Surviving blocks carry live post-damage stress (alive=%d, max=%.2f)" % [post_stress.size(), max_post_stress])

	# --- Blast 2: Knock out 2nd pillar on same North side (3.5, 1.5, -3.5) ---
	var blast2 := sys.apply_blast(Vector3(3.5, 1.5, -3.5), 2.1, 140.0)
	var wave2_committed := 0
	for w: Dictionary in blast2["fracture_waves"]:
		var cres := sys.commit_fracture_wave(w)
		wave2_committed += (cres["committed_ids"] as Array).size()
	var ratio_after_2 := sys.get_destruction_ratio()
	_assert(ratio_after_2 > ratio_after_1,
		"2nd pillar removal expands collapse further (ratio %.2f -> %.2f, wave2=%d)" % [ratio_after_1, ratio_after_2, wave2_committed])

	# --- Full reset_all() and repeatability ---
	sys.reset_all()
	_assert(is_equal_approx(sys.get_destruction_ratio(), 0.0), "reset_all restores destruction_ratio to 0.0")
	_assert(solver.get_intact_joint_count() == solver.get_joint_count(),
		"reset_all restores all %d structural joints intact" % solver.get_joint_count())
	_assert(bool(solver.validate_equilibrium()["stable"]), "reset_all restores stable equilibrium")
	if merged_body != null:
		var rest_shapes := PhysicsServer3D.body_get_shape_count(merged_body.get_rid())
		_assert(rest_shapes == orig_shapes, "reset_all restores all %d merged collision shapes (got %d)" % [orig_shapes, rest_shapes])

	# Repeat blast 1 after reset -> must fracture identically again!
	var repeat1 := sys.apply_blast(Vector3(-3.5, 1.5, -3.5), 2.1, 140.0)
	_assert((repeat1["fracture_waves"] as Array).size() == waves1.size(),
		"Post-reset repeat blast produces identical progressive fracture waves (%d)" % (repeat1["fracture_waves"] as Array).size())

	root.free()


func _test_bridge_multi_wave_cascade() -> void:
	_section("BlockStructuralSolver — 2-Pier Bridge Progressive Multi-Wave Collapse")

	# 16m bridge deck (10 segments x 1.6m, Y=3.5) resting on 2 piers at X=-7.2 and X=+7.2
	var entries: Dictionary = {
		"ground": {
			"id": "ground",
			"center": Vector3(0, -0.5, 0),
			"size": Vector3(30, 1, 10),
			"material": "concrete",
			"tags": PackedStringArray(["indestructible", "anchor"]),
			"is_anchor": true,
		},
		"pier_left": {
			"id": "pier_left",
			"center": Vector3(-7.2, 1.5, 0),
			"size": Vector3(1.6, 3.0, 2.0),
			"material": "stone",
			"tags": PackedStringArray(["destructible", "support"]),
		},
		"pier_right": {
			"id": "pier_right",
			"center": Vector3(7.2, 1.5, 0),
			"size": Vector3(1.6, 3.0, 2.0),
			"material": "stone",
			"tags": PackedStringArray(["destructible", "support"]),
		},
	}
	for i in range(10):
		var x := -7.2 + float(i) * 1.6
		var bid := "bridge_deck_%d" % i
		entries[bid] = {
			"id": bid,
			"center": Vector3(x, 3.5, 0),
			"size": Vector3(1.6, 1.0, 2.0),
			"material": "concrete",
			"tags": PackedStringArray(["destructible"]),
		}

	var solver := BlockStructuralSolver.new()
	solver.setup(entries, 0.0)
	var eq := solver.validate_equilibrium()
	_assert(bool(eq["stable"]), "Intact 16m 2-pier bridge starts in equilibrium (max_stress=%.2f)" % float(eq["max_stress"]))

	var res := solver.solve_after_removal(["pier_left"])
	var waves: Array = res["fracture_waves"]
	var detached: Array = res["all_detached_ids"]
	_assert(waves.size() >= 1, "Removing left pier triggers structural hinge fracture (waves=%d)" % waves.size())
	_assert(detached.size() >= 4 and "bridge_deck_0" in detached,
		"Unsupported left/mid bridge span detaches cleanly (detached=%d)" % detached.size())
	_assert(not ("bridge_deck_9" in detached), "Right pier end of bridge stays standing")


# =========================================================================
# 3. BlockDynamicChunk Creation & Shape Cap
# =========================================================================

func _test_dynamic_chunk_creation_and_shape_cap() -> void:
	_section("BlockDynamicChunk — Compound Creation, Physics & <=16 Shape Cap")

	# Build a 20-block island (exceeds 16-shape cap to test automatic box merging)
	var island_blocks: Array[Dictionary] = []
	var block_ids: Array[String] = []
	var com := Vector3(0.0, 5.0, 0.0)
	for ix in range(5):
		for iz in range(4):
			var bid := "isl_b_%d_%d" % [ix, iz]
			block_ids.append(bid)
			island_blocks.append({
				"id": bid,
				"center": Vector3((ix - 2.0) * 1.2, 5.0, (iz - 1.5) * 1.2),
				"size": Vector3(1.15, 0.8, 1.15),
				"color": Color(0.6, 0.6, 0.65),
				"material": "concrete" if (ix + iz) % 2 == 0 else "glass",
				"tags": PackedStringArray(["destructible", "glass"]) if (ix + iz) % 2 == 1 else PackedStringArray(["destructible"]),
			})

	var island := {
		"block_ids": block_ids,
		"blocks": island_blocks,
		"center_of_mass": com,
		"total_mass": 32.0,
		"pivot_point": Vector3(-3.0, 4.5, 0.0),
		"tip_axis": Vector3(0.0, 0.0, 1.0),
	}

	var chunk := BlockDynamicChunk.create_from_island(island)
	_assert(chunk != null, "create_from_island returned BlockDynamicChunk")
	_assert(chunk.position.is_equal_approx(com), "Chunk positioned at island center_of_mass")
	_assert(is_equal_approx(chunk.mass, 32.0), "Chunk mass set from total_mass (got %.1f)" % chunk.mass)
	_assert(chunk.contact_monitor and chunk.max_contacts_reported >= 2, "Chunk enables contact_monitor for impact shatter")
	_assert(chunk.angular_velocity.length() >= 0.8 and chunk.angular_velocity.length() <= 2.65,
		"Chunk receives gentle gravity-tipping angular velocity (%.2f rad/s)" % chunk.angular_velocity.length())
	_assert(chunk.get_block_count() == 20, "Chunk tracks all 20 source blocks")
	_assert(chunk.get_shape_count() <= 16 and chunk.get_shape_count() > 0,
		"20-block chunk capped to <=16 CollisionShape3Ds (got %d)" % chunk.get_shape_count())

	var vis_root := chunk.get_node_or_null("VisualRoot")
	_assert(vis_root != null and vis_root.get_child_count() == 20,
		"VisualRoot holds all 20 child MeshInstance3Ds")

	chunk.free()
	BlockDynamicChunk.clear_material_cache()


# =========================================================================
# 4. BlockMeshMerger.tint_blocks / clear_tint_overlay & Stress Vision
# =========================================================================

func _test_tint_blocks_and_stress_vision_overlay() -> void:
	_section("BlockMeshMerger & Stress Vision — tint_blocks / clear_tint_overlay")

	var root := Node3D.new()
	root.name = "StressVisionRoot"
	add_child(root)

	var floor_b := _make_box("sv_floor", Vector3(12, 1, 12), Vector3(0, -0.5, 0),
		PackedStringArray(["indestructible", "anchor"]), "concrete")
	var b1 := _make_box("sv_block_a", Vector3(1, 1, 1), Vector3(-1, 0.5, 0),
		PackedStringArray(["destructible"]), "stone")
	var b2 := _make_box("sv_block_b", Vector3(1, 1, 1), Vector3(1, 0.5, 0),
		PackedStringArray(["destructible"]), "stone")
	var blocks: Array = [floor_b, b1, b2]
	for b in blocks:
		BlockBuilder.build(b, root)

	await get_tree().process_frame

	BlockMeshMerger.merge(root, blocks, true)
	var idx: Dictionary = root.get_meta(BlockMeshMerger.META_DESTRUCT_INDEX)
	var rec_a: Dictionary = (idx[b1.block_id] as Array)[0]
	var rec_b: Dictionary = (idx[b2.block_id] as Array)[0]
	var mi: MeshInstance3D = rec_a["mesh"] as MeshInstance3D

	var orig_arr := (mi.mesh as ArrayMesh).surface_get_arrays(0)
	var orig_c_a: Color = (orig_arr[Mesh.ARRAY_COLOR] as PackedColorArray)[int(rec_a["v_start"])]
	var orig_t_a: float = (orig_arr[Mesh.ARRAY_CUSTOM0] as PackedFloat32Array)[int(rec_a["v_start"])]

	# Scorch b2 first so we verify clear_tint_overlay preserves active scorch!
	BlockMeshMerger.scorch_blocks(root, {b2.block_id: 0.65})
	var scorched_arr := (mi.mesh as ArrayMesh).surface_get_arrays(0)
	var scorched_c_b: Color = (scorched_arr[Mesh.ARRAY_COLOR] as PackedColorArray)[int(rec_b["v_start"])]
	var scorched_t_b: float = (scorched_arr[Mesh.ARRAY_CUSTOM0] as PackedFloat32Array)[int(rec_b["v_start"])]

	# Apply direct tint_blocks overlay (simulating red stress on b1, green on b2)
	var tinted := BlockMeshMerger.tint_blocks(root, {
		b1.block_id: Color(1.0, 0.1, 0.1),
		b2.block_id: Color(0.15, 0.9, 0.25),
	})
	_assert(tinted == 2, "tint_blocks tinted 2 blocks")

	var ov_arr := (mi.mesh as ArrayMesh).surface_get_arrays(0)
	var ov_t_a := BlockMeshMerger.unpack_tint((ov_arr[Mesh.ARRAY_CUSTOM0] as PackedFloat32Array)[int(rec_a["v_start"])])
	_assert(ov_t_a.r > 0.9 and ov_t_a.g < 0.2, "tint_blocks wrote vivid red stress tint into CUSTOM0")

	# Clear tint overlay -> b1 restores exact original, b2 restores its scorch!
	var cleared := BlockMeshMerger.clear_tint_overlay(root)
	_assert(cleared == 2, "clear_tint_overlay cleared 2 overlaid blocks")

	var after_arr := (mi.mesh as ArrayMesh).surface_get_arrays(0)
	var after_c_a: Color = (after_arr[Mesh.ARRAY_COLOR] as PackedColorArray)[int(rec_a["v_start"])]
	var after_t_a: float = (after_arr[Mesh.ARRAY_CUSTOM0] as PackedFloat32Array)[int(rec_a["v_start"])]
	var after_c_b: Color = (after_arr[Mesh.ARRAY_COLOR] as PackedColorArray)[int(rec_b["v_start"])]
	var after_t_b: float = (after_arr[Mesh.ARRAY_CUSTOM0] as PackedFloat32Array)[int(rec_b["v_start"])]

	_assert(after_c_a.is_equal_approx(orig_c_a) and is_equal_approx(after_t_a, orig_t_a),
		"clear_tint_overlay restored un-scorched block exact orig COLOR + CUSTOM0")
	_assert(after_c_b.is_equal_approx(scorched_c_b) and is_equal_approx(after_t_b, scorched_t_b),
		"clear_tint_overlay preserved active scorch mark on scorched block")

	# Also test BlockDestructionSystem.apply_stress_overlay(true/false) end-to-end
	var sys := BlockDestructionSystem.new()
	sys.setup(root, blocks, {"ground_y": 0.0, "use_structural_fea": true})
	sys.apply_stress_overlay(true)
	var sv_arr := (mi.mesh as ArrayMesh).surface_get_arrays(0)
	var sv_t_a: float = (sv_arr[Mesh.ARRAY_CUSTOM0] as PackedFloat32Array)[int(rec_a["v_start"])]
	_assert(sv_t_a >= 1.0, "apply_stress_overlay(true) painted live Stress Vision tints")

	sys.apply_stress_overlay(false)
	var sv_off_arr := (mi.mesh as ArrayMesh).surface_get_arrays(0)
	var sv_off_t_a: float = (sv_off_arr[Mesh.ARRAY_CUSTOM0] as PackedFloat32Array)[int(rec_a["v_start"])]
	_assert(is_equal_approx(sv_off_t_a, orig_t_a), "apply_stress_overlay(false) restored clean original tints")

	root.free()


# =========================================================================
# 5. Hanging Tension Snap, CoM Overturning, & Predictive Async WorkerThreadPool
# =========================================================================

func _test_hanging_tension_overturning_and_predictive_async() -> void:
	_section("Hanging Tension, CoM Overturning & Async Predictive Blast")

	# A. Hanging pillar under ceiling slab snaps in tension (never hovers green!)
	var hang_entries := {
		"p_left_bot": {"id": "p_left_bot", "center": Vector3(-2.5, 1.0, 0), "size": Vector3(1.2, 2.0, 1.2), "material": "stone", "tags": PackedStringArray(["destructible", "support"])},
		"p_left_top": {"id": "p_left_top", "center": Vector3(-2.5, 3.0, 0), "size": Vector3(1.2, 2.0, 1.2), "material": "stone", "tags": PackedStringArray(["destructible", "support"])},
		"p_right_bot": {"id": "p_right_bot", "center": Vector3(2.5, 1.0, 0), "size": Vector3(1.2, 2.0, 1.2), "material": "stone", "tags": PackedStringArray(["destructible", "support"])},
		"p_right_mid": {"id": "p_right_mid", "center": Vector3(2.5, 2.5, 0), "size": Vector3(1.2, 1.0, 1.2), "material": "stone", "tags": PackedStringArray(["destructible", "support"])},
		"p_right_top": {"id": "p_right_top", "center": Vector3(2.5, 3.5, 0), "size": Vector3(1.2, 1.0, 1.2), "material": "stone", "tags": PackedStringArray(["destructible", "support"])},
		"beam_l": {"id": "beam_l", "center": Vector3(-1.5, 4.5, 0), "size": Vector3(3.2, 1.0, 1.2), "material": "concrete", "tags": PackedStringArray(["destructible"])},
		"beam_r": {"id": "beam_r", "center": Vector3(1.5, 4.5, 0), "size": Vector3(3.2, 1.0, 1.2), "material": "concrete", "tags": PackedStringArray(["destructible"])},
	}
	var hsolver := BlockStructuralSolver.new()
	hsolver.setup(hang_entries, 0.0)
	_assert(bool(hsolver.validate_equilibrium()["stable"]), "Hanging test arch starts in equilibrium")
	var hres := hsolver.solve_after_removal(["p_right_bot"])
	var hdet: Array = hres["all_detached_ids"]
	_assert("p_right_mid" in hdet and "p_right_top" in hdet,
		"Hanging pillar segments snap in tension instead of floating from ceiling (detached=%s)" % str(hdet))

	# B. Removing 3 of 4 pillars triggers CoM/support-loss overturning collapse!
	var ot_entries: Dictionary = {}
	var corners := [Vector2(-3.0, -3.0), Vector2(3.0, -3.0), Vector2(-3.0, 3.0), Vector2(3.0, 3.0)]
	for ci in range(corners.size()):
		var cp: Vector2 = corners[ci]
		for sy in range(3):
			var bid := "ot_p%d_%d" % [ci, sy]
			ot_entries[bid] = {
				"id": bid,
				"center": Vector3(cp.x, 0.6 + float(sy) * 1.2, cp.y),
				"size": Vector3(1.2, 1.2, 1.2),
				"material": "stone",
				"tags": PackedStringArray(["destructible", "support"]),
			}
	for ix in range(-2, 3):
		for iz in range(-2, 3):
			var bid := "ot_roof_%d_%d" % [ix + 2, iz + 2]
			ot_entries[bid] = {
				"id": bid,
				"center": Vector3(float(ix) * 1.4, 4.1, float(iz) * 1.4),
				"size": Vector3(1.4, 1.0, 1.4),
				"material": "concrete",
				"tags": PackedStringArray(["destructible"]),
			}
	var otsolver := BlockStructuralSolver.new()
	otsolver.setup(ot_entries, 0.0)
	_assert(bool(otsolver.validate_equilibrium()["stable"]), "4-pillar overturning tower starts stable")
	var ot_res := otsolver.solve_after_removal(["ot_p1_0", "ot_p2_0", "ot_p3_0"])
	var ot_det: Array = ot_res["all_detached_ids"]
	_assert(ot_det.size() >= 20, "Removing 3 of 4 supports triggers full CoM overturning collapse (detached=%d)" % ot_det.size())

	# C. Predictive async WorkerThreadPool blast matches synchronous result & records hit
	var pblocks: Array[Block] = []
	for k in ot_entries:
		var e: Dictionary = ot_entries[k]
		pblocks.append(_make_box(k, e["size"], e["center"], e["tags"], e["material"], {"hp": 40.0}))
	var psys := BlockDestructionSystem.new()
	psys.setup(null, pblocks, {"ground_y": 0.0, "use_structural_fea": true, "defer_fracture_waves": true})
	var queued := psys.begin_predictive_blast(42, Vector3(-3.0, 0.6, -3.0), 2.0, 120.0)
	_assert(queued, "begin_predictive_blast queued WorkerThreadPool task")
	var pres := psys.apply_blast(Vector3(-3.0, 0.6, -3.0), 2.0, 120.0, {"prediction_key": 42})
	var pstats := psys.get_prediction_stats()
	_assert(int(pstats["hits"]) == 1, "apply_blast adopted pre-computed WorkerThreadPool result (hits=%d)" % int(pstats["hits"]))
	_assert((pres["destroyed"] as Array).size() >= 1, "Predictive blast destroyed targeted pillar blocks")
	psys.cancel_all_predictions()


# =========================================================================
# 7. Split Solve (begin_removal / continue_fracture) & Per-Building Versions
# =========================================================================

# A 4-pillar, 3-segment tower under a 5x5 roof, as solver entries, at `offset_x`.
func _tower_entries(prefix: String, offset_x: float) -> Dictionary:
	var entries: Dictionary = {}
	var corners := [Vector2(-3.0, -3.0), Vector2(3.0, -3.0), Vector2(-3.0, 3.0), Vector2(3.0, 3.0)]
	for ci in range(corners.size()):
		var cp: Vector2 = corners[ci]
		for sy in range(3):
			var bid := "%s_p%d_%d" % [prefix, ci, sy]
			entries[bid] = {
				"id": bid,
				"center": Vector3(offset_x + cp.x, 0.6 + float(sy) * 1.2, cp.y),
				"size": Vector3(1.2, 1.2, 1.2),
				"material": "stone",
				"tags": PackedStringArray(["destructible", "support"]),
			}
	for ix in range(-2, 3):
		for iz in range(-2, 3):
			var bid := "%s_roof_%d_%d" % [prefix, ix + 2, iz + 2]
			entries[bid] = {
				"id": bid,
				"center": Vector3(offset_x + float(ix) * 1.4, 4.1, float(iz) * 1.4),
				"size": Vector3(1.4, 1.0, 1.4),
				"material": "concrete",
				"tags": PackedStringArray(["destructible"]),
			}
	return entries


func _two_tower_entries() -> Dictionary:
	var entries := _tower_entries("a", -20.0)
	entries.merge(_tower_entries("b", 20.0))
	return entries


# The same two towers as Blocks with authored ids, so two systems can be compared.
func _two_tower_blocks() -> Array[Block]:
	var blocks: Array[Block] = []
	var entries := _two_tower_entries()
	for k in entries:
		var e: Dictionary = entries[k]
		var b := Block.new()
		b.block_id = str(k)
		b.block_name = str(k)
		b.category = BlockCategories.STRUCTURE
		b.collision_shape = BlockCategories.SHAPE_BOX
		b.collision_size = e["size"]
		b.position = e["center"]
		b.interaction = BlockCategories.INTERACT_SOLID
		b.material_id = e["material"]
		b.tags = e["tags"]
		b.params = {"hp": 40.0}
		blocks.append(b)
	return blocks


func _sorted_ids(ids: Array) -> Array:
	var out: Array = ids.duplicate()
	out.sort()
	return out


func _wave_ids(waves: Array) -> Array:
	var out: Array = []
	for w in waves:
		var ids: Array = []
		for isl in (w as Dictionary).get("detached_islands", []):
			ids.append_array((isl as Dictionary).get("block_ids", []))
		ids.sort()
		out.append(ids)
	return out


func _stress_maps_match(a: Dictionary, b: Dictionary) -> bool:
	if a.size() != b.size():
		return false
	for k in a:
		if not b.has(k) or absf(float(a[k]) - float(b[k])) > 0.0001:
			return false
	return true


func _test_split_solve_and_component_versions() -> void:
	_section("Split Solve, Per-Building Versions & Scoped Adoption")

	var entries := _two_tower_entries()
	var removed: Array = ["a_p1_0", "a_p2_0", "a_p3_0"]

	# A. begin_removal + continue_fracture on a clone + adopt == solve_after_removal
	var whole := BlockStructuralSolver.new()
	whole.setup(entries, 0.0)
	_assert(whole.get_component_count() == 2, "Two separate towers index as 2 building components (got %d)" % whole.get_component_count())
	var whole_res := whole.solve_after_removal(removed)

	var split := BlockStructuralSolver.new()
	split.setup(entries, 0.0)
	var stage := split.begin_removal(removed)
	_assert(not bool(stage["complete"]), "begin_removal leaves the progressive waves for a worker (complete=false)")
	_assert((stage["fracture_waves"] as Array).is_empty(), "begin_removal returns no fracture waves of its own")
	var comp_ids: PackedInt32Array = stage["component_ids"]
	_assert(comp_ids.size() == 1, "The removal touched exactly one building component (got %d)" % comp_ids.size())
	var worker := split.clone_local_subgraph(Vector3.ZERO)
	var rest := worker.continue_fracture(comp_ids)
	split.adopt_component_state(worker, comp_ids)

	var split_detached: Array = (stage["all_detached_ids"] as Array).duplicate()
	split_detached.append_array(rest["all_detached_ids"])
	_assert(_sorted_ids(split_detached) == _sorted_ids(whole_res["all_detached_ids"]),
		"Split solve detaches exactly the blocks the one-call solve does (%d)" % split_detached.size())
	_assert(_wave_ids(rest["fracture_waves"]) == _wave_ids(whole_res["fracture_waves"]),
		"Split solve produces the same fracture waves, block for block (%d waves)" % (rest["fracture_waves"] as Array).size())
	_assert(_stress_maps_match(split.get_stress_map(), whole.get_stress_map()),
		"Split solve leaves the same resting stress as the one-call solve")
	_assert((whole_res["all_detached_ids"] as Array).size() >= 20,
		"...and that collapse is the real one (3 of 4 supports gone, detached=%d)" % (whole_res["all_detached_ids"] as Array).size())

	# B. A change to one building leaves the other building's version alone
	var ver := BlockStructuralSolver.new()
	ver.setup(entries, 0.0)
	var comps_a := ver.component_ids_for_blocks(["a_p0_0"])
	var comps_b := ver.component_ids_for_blocks(["b_p0_0"])
	_assert(comps_a.size() == 1 and comps_b.size() == 1 and comps_a[0] != comps_b[0],
		"component_ids_for_blocks tells the two towers apart")
	_assert(ver.component_ids_for_blocks(["no_such_block"]).is_empty(), "An unknown block belongs to no component")
	var va := ver.get_component_versions(comps_a)
	var vb := ver.get_component_versions(comps_b)
	# Clone BEFORE anything changes: this is a rocket in flight toward tower A.
	var in_flight := ver.clone_local_subgraph(Vector3.ZERO)
	var flight_res := in_flight.solve_after_removal(["a_p1_0", "a_p2_0", "a_p3_0"])
	ver.solve_after_removal(["b_p1_0"])
	_assert(ver.components_unchanged(comps_a, va), "Blasting tower B leaves tower A's version unchanged")
	_assert(not ver.components_unchanged(comps_b, vb), "Blasting tower B changes tower B's version")

	# C. Adopting the in-flight solve for tower A keeps what happened to tower B meanwhile
	var b_before := ver.get_block_stress("b_p0_0")
	ver.adopt_speculative_clone(in_flight, flight_res, comps_a)
	var after := ver.get_stress_map()
	_assert(not after.has("a_p1_0") and not after.has("a_roof_2_2"),
		"Scoped adoption brings in tower A's collapse")
	_assert(not after.has("b_p1_0"), "Scoped adoption keeps tower B's own removal (not overwritten by the older clone)")
	_assert(is_equal_approx(ver.get_block_stress("b_p0_0"), b_before),
		"Scoped adoption leaves tower B's stress as tower B's own solve left it")
	_assert(not ver.components_unchanged(comps_a, va), "Adopting a solve for tower A changes tower A's version")

	# D. A cancelled continuation stops early and says so
	var cancel_src := BlockStructuralSolver.new()
	cancel_src.setup(entries, 0.0)
	var cancel_stage := cancel_src.begin_removal(removed)
	var cancel_worker := cancel_src.clone_local_subgraph(Vector3.ZERO)
	cancel_worker.request_cancel()
	var cancel_res := cancel_worker.continue_fracture(cancel_stage["component_ids"])
	_assert(bool(cancel_res["cancelled"]) and (cancel_res["fracture_waves"] as Array).is_empty(),
		"request_cancel() stops continue_fracture before its first wave")


# =========================================================================
# 8. BlockDestructionSystem "async_fracture": Waves Solved On A Worker
# =========================================================================

func _test_async_fracture_waves() -> void:
	_section("Async Fracture — Cold Blast Waves On A Worker")

	var cfg := {"ground_y": 0.0, "use_structural_fea": true, "defer_fracture_waves": true}
	var inline_sys := BlockDestructionSystem.new()
	inline_sys.setup(null, _two_tower_blocks(), cfg)
	var async_cfg := cfg.duplicate()
	async_cfg["async_fracture"] = true
	var sys := BlockDestructionSystem.new()
	sys.setup(null, _two_tower_blocks(), async_cfg)

	# Tower A stands at x=-20; its pillar bases are at (-23|-17, 0.6, -3|3).
	var a_p1 := Vector3(-17.0, 0.6, -3.0)
	var a_p2 := Vector3(-23.0, 0.6, 3.0)
	var a_p3 := Vector3(-17.0, 0.6, 3.0)
	var b_p1 := Vector3(23.0, 0.6, -3.0)
	var b_p2 := Vector3(17.0, 0.6, 3.0)

	# A. One cold blast: nothing solved inline, the waves arrive from the worker
	var inline_res := inline_sys.apply_blast(a_p1, 2.0, 120.0)
	var res := sys.apply_blast(a_p1, 2.0, 120.0)
	_assert((res["destroyed"] as Array).size() == (inline_res["destroyed"] as Array).size() and (res["destroyed"] as Array).size() >= 1,
		"Async cold blast destroys the same blocks at once as the inline one (%d)" % (res["destroyed"] as Array).size())
	_assert(int(res["pending_fracture_id"]) > 0 and (res["fracture_waves"] as Array).is_empty(),
		"Async cold blast returns a pending_fracture_id and no inline waves")
	_assert(sys.get_pending_fracture_count() == 1, "One fracture solve is pending on the worker")
	var done := sys.flush_fracture_results()
	_assert(done.size() == 1 and int(done[0]["pending_fracture_id"]) == int(res["pending_fracture_id"]),
		"flush_fracture_results hands back that blast's solve")
	_assert(sys.get_pending_fracture_count() == 0, "Nothing is left pending after the flush")
	_assert(_wave_ids(done[0]["fracture_waves"]) == _wave_ids(inline_res["fracture_waves"]),
		"The worker's waves are the inline solver's waves, block for block (%d waves)" % (done[0]["fracture_waves"] as Array).size())
	_assert(float(done[0]["elapsed_sec"]) >= 0.0 and (done[0]["origin"] as Vector3).is_equal_approx(a_p1),
		"The result carries the blast origin and the time since the blast")
	_assert(_stress_maps_match(sys.get_stress_map(), inline_sys.get_stress_map()),
		"After adoption the async system's stress matches the inline system's")

	# B. Two more blasts on the SAME tower before the first is solved: the later one
	#    takes over. Its waves are ONE cascade from the tower as both blasts left it,
	#    not the first blast's cascade followed by the second's (which is what solving
	#    inline gives, and can bring down different blocks).
	var first := sys.apply_blast(a_p2, 2.0, 120.0)
	var second := sys.apply_blast(a_p3, 2.0, 120.0)
	_assert(int(first["pending_fracture_id"]) > 0 and int(second["pending_fracture_id"]) > int(first["pending_fracture_id"]),
		"Each cold blast gets its own pending id")
	_assert(sys.get_pending_fracture_count() == 1, "A second blast on the same building supersedes the first's pending solve")
	done = sys.flush_fracture_results()
	_assert(done.size() == 1 and int(done[0]["pending_fracture_id"]) == int(second["pending_fracture_id"]),
		"Only the later blast's solve is handed back")

	# The reference: a bare solver given the same three removals, cascading once at the end.
	var ref := BlockStructuralSolver.new()
	ref.setup(_two_tower_entries(), 0.0)
	var blast_ids := func(result: Dictionary) -> Array:
		var ids: Array = []
		for d in result["destroyed"]:
			ids.append(str((d as Dictionary)["id"]))
		return ids
	ref.solve_after_removal(blast_ids.call(res))
	ref.begin_removal(blast_ids.call(first))
	var ref_stage := ref.begin_removal(blast_ids.call(second))
	var ref_rest := ref.continue_fracture(ref_stage["component_ids"])
	_assert(_wave_ids(done[0]["fracture_waves"]) == _wave_ids(ref_rest["fracture_waves"]),
		"The superseding solve is one cascade from the tower as both blasts left it (%d waves)" % (done[0]["fracture_waves"] as Array).size())

	var async_fallen: Array = []
	var rehydrated := true
	for w in done[0]["fracture_waves"]:
		var wave_res := sys.commit_fracture_wave(w as Dictionary)
		async_fallen.append_array(wave_res["committed_ids"])
		for isl in (w as Dictionary).get("detached_islands", []):
			for bd in (isl as Dictionary).get("blocks", []):
				if (bd as Dictionary).get("block") == null:
					rehydrated = false
	_assert(async_fallen.size() >= 10, "3 of 4 supports gone: committing the worker's waves brings the roof down (%d blocks)" % async_fallen.size())
	_assert(rehydrated, "Worker-solved islands carry their main-thread Block references")
	_assert(_stress_maps_match(sys.get_stress_map(), ref.get_stress_map()),
		"...and the system's resting stress is that reference solver's")

	# C. A prediction for tower B survives all of that (tower A's changes are not its business)
	sys.reset_all()
	var queued := sys.begin_predictive_blast(7, b_p1, 2.0, 120.0)
	_assert(queued, "begin_predictive_blast queues a prediction for tower B")
	var tid: int = int((sys._predictions[7] as Dictionary)["task_id"])
	while not WorkerThreadPool.is_task_completed(tid):
		OS.delay_usec(100)
	sys.apply_blast(a_p1, 2.0, 120.0)
	sys.flush_fracture_results()
	var hit_res := sys.apply_blast(b_p1, 2.0, 120.0, {"prediction_key": 7})
	var stats := sys.get_prediction_stats()
	_assert(int(stats["hits"]) == 1 and int(stats["misses"]) == 0,
		"A blast on tower A does not invalidate tower B's in-flight prediction (hits=%d misses=%d)" % [int(stats["hits"]), int(stats["misses"])])
	_assert(int(hit_res["pending_fracture_id"]) == 0, "An adopted prediction leaves nothing pending")

	# D. ...but a blast on tower B itself does
	sys.begin_predictive_blast(8, b_p2, 2.0, 120.0)
	sys.apply_blast(Vector3(23.0, 0.6, 3.0), 2.0, 120.0)
	var miss_res := sys.apply_blast(b_p2, 2.0, 120.0, {"prediction_key": 8})
	stats = sys.get_prediction_stats()
	_assert(int(stats["misses"]) == 1, "A blast on tower B invalidates tower B's in-flight prediction (misses=%d)" % int(stats["misses"]))
	_assert(int(miss_res["pending_fracture_id"]) > 0, "The missed prediction falls back to the async cold path")

	# E. Teardown leaves no worker task behind; reset restores everything
	sys.cancel_all_predictions()
	_assert(sys.get_pending_fracture_count() == 0 and sys._abandoned_tasks.is_empty(),
		"cancel_all_predictions waits out every worker task (predictions, fracture solves, abandoned)")
	sys.reset_all()
	_assert(int(sys.get_stats()["destroyed_count"]) == 0, "reset_all restores every block after async blasts")
	_assert(bool(sys.get_structural_solver().validate_equilibrium()["stable"]), "...and the solver is back in equilibrium")
	inline_sys.cancel_all_predictions()


# =========================================================================
# 9. Regional Solve: a big building is solved from what a blast changed
# =========================================================================

# One solver that re-solves the building whole and one that solves it regionally, fed the
# same removals one after another. What comes loose must be the same blocks each time.
func _test_regional_solve_matches_whole_solve() -> void:
	_section("Regional Solve — Same Blocks Come Loose As A Whole-Building Solve")

	var entries := _two_tower_entries()
	var whole := BlockStructuralSolver.new()
	whole.setup(entries, 0.0, {"regional_min_nodes": 0})
	var regional := BlockStructuralSolver.new()
	regional.setup(entries, 0.0, {"regional_min_nodes": 1})

	# 1. A roof tile out of the middle: nothing else moves.
	var w1 := whole.solve_after_removal(["a_roof_2_2"])
	var r1 := regional.solve_after_removal(["a_roof_2_2"])
	_assert(not bool(whole.get_last_solve_stats()["regional"]), "regional_min_nodes 0 keeps the whole-building solve")
	_assert(bool(regional.get_last_solve_stats()["regional"]), "regional_min_nodes 1 solves the tower regionally")
	_assert(_sorted_ids(r1["all_detached_ids"]) == _sorted_ids(w1["all_detached_ids"]),
		"A hole in the roof detaches the same blocks either way (%d)" % (r1["all_detached_ids"] as Array).size())

	# 2. One pillar cut at the foot, on the state the first solve left.
	var w2 := whole.solve_after_removal(["a_p0_0"])
	var r2 := regional.solve_after_removal(["a_p0_0"])
	_assert(_sorted_ids(r2["all_detached_ids"]) == _sorted_ids(w2["all_detached_ids"]),
		"One pillar cut at the foot detaches the same blocks either way (%d)" % (r2["all_detached_ids"] as Array).size())
	_assert(int(regional.get_last_solve_stats()["cd_recomputed"]) > 0,
		"The regional solve looked up support again for the blocks the cut touched (%d)" % int(regional.get_last_solve_stats()["cd_recomputed"]))

	# 3. Two more pillars: the tower comes down, in both.
	var w3 := whole.solve_after_removal(["a_p1_0", "a_p2_0"])
	var r3 := regional.solve_after_removal(["a_p1_0", "a_p2_0"])
	_assert(_sorted_ids(r3["all_detached_ids"]) == _sorted_ids(w3["all_detached_ids"]),
		"Three of four supports gone detaches the same blocks either way (%d)" % (r3["all_detached_ids"] as Array).size())
	_assert((w3["all_detached_ids"] as Array).size() >= 10,
		"...and that is a real collapse (detached=%d)" % (w3["all_detached_ids"] as Array).size())

	# 4. The other tower was never touched and still stands in both.
	var gone_b := 0
	for res: Dictionary in [r1, r2, r3]:
		for id_v in (res["all_detached_ids"] as Array):
			if str(id_v).begins_with("b_"):
				gone_b += 1
	_assert(gone_b == 0, "A regional solve of one tower detaches nothing of the other (got %d)" % gone_b)

	# 5. reset_all puts a regionally solved building back to a state a fresh solve agrees with.
	regional.reset_all()
	whole.reset_all()
	var w5 := whole.solve_after_removal(["a_p1_0", "a_p2_0", "a_p3_0"])
	var r5 := regional.solve_after_removal(["a_p1_0", "a_p2_0", "a_p3_0"])
	_assert(_sorted_ids(r5["all_detached_ids"]) == _sorted_ids(w5["all_detached_ids"]),
		"After reset_all the two solves agree again on a fresh collapse (%d)" % (r5["all_detached_ids"] as Array).size())

