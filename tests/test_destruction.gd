extends Node3D
## Test suite for the Destructible Blocks Engine:
##   - BlockVoxelSlicer (grid slicing, caps, rotation, skip rules)
##   - BlockMeshMerger tracking (no internal face culling, hide_blocks,
##     scorch_blocks, restore_all, chunked tracking)
##   - BlockDestructionSystem (HP falloff, indestructible immunity, collision
##     removal, 4-pillar tower collapse BFS, explosive chain triggers,
##     spec §3.3 explode() + BlockRegistry sync, repeatable reset_all())

var _pass_count := 0
var _fail_count := 0
var _test_count := 0


func _ready() -> void:
	print("")
	print("=".repeat(60))
	print("  DESTRUCTION ENGINE TEST SUITE")
	print("=".repeat(60))

	if BlockMaterials.shader_path.is_empty():
		BlockMaterials.shader_path = "res://assets/shaders/block_world.gdshader"

	_test_voxel_slicer_basic()
	_test_voxel_slicer_cap_and_rotation()
	_test_voxel_slicer_skips()
	await _test_mesh_merger_tracking_hide_scorch_restore()
	await _test_mesh_merger_chunked_tracking()
	await _test_mesh_merger_tracking_is_opt_in()
	await _test_mesh_merger_batch_edit()
	_test_mesh_merger_two_span_block()
	_test_mesh_merger_lazy_buffers()
	_test_mesh_merger_release_copies()
	await _test_mesh_merger_in_place_edits()
	await _test_mesh_merger_attached()
	await _test_destruction_blast_hp_and_immunity()
	await _test_destruction_four_pillar_collapse_and_reset()
	await _test_destruction_explosive_chains_and_registry_overload()
	await _test_destruction_world_cache()
	await _test_destruction_deferred_scorch()
	await _test_destruction_scorch_budget()
	await _test_destruction_hp_by_thickness()
	_test_dynamic_chunk_blast_kick()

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
	material: String = "stone",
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
# 1. BlockVoxelSlicer Tests
# =========================================================================

func _test_voxel_slicer_basic() -> void:
	_section("BlockVoxelSlicer — Basic Grid Slicing")

	var wall := _make_box("big_wall", Vector3(4.0, 2.5, 0.5), Vector3(10.0, 1.25, 0.0),
		PackedStringArray(["destructible"]), "brick", {"hp": 80.0})
	wall.color_tint = Color(0.9, 0.4, 0.3)
	wall.audio_material = "stone"
	wall.set_meta("local_position", Vector3(2.0, 1.25, 0.0))

	_assert(BlockVoxelSlicer.should_slice(wall, 1.25), "should_slice true for 4x2.5x0.5 destructible box")
	var sliced := BlockVoxelSlicer.slice_blocks([wall], 1.25, 64)
	# round(4.0/1.25)=3, round(2.5/1.25)=2, round(0.5/1.25)=1 -> 6 cells
	_assert(sliced.size() == 6, "4x2.5x0.5 sliced into 3x2x1 = 6 cells (got %d)" % sliced.size())

	var unique_ids := {}
	var sum_pos := Vector3.ZERO
	var sum_local := Vector3.ZERO
	for c: Block in sliced:
		unique_ids[c.block_id] = true
		sum_pos += c.position
		sum_local += c.get_meta("local_position", Vector3.ZERO)
	_assert(unique_ids.size() == 6, "All 6 sliced cells have unique deterministic IDs")
	_assert(sliced[0].block_id.begins_with(wall.block_id + "__v"), "Child ID uses <parent>__v<x>_<y>_<z> format")
	_assert(sliced[0].parent_id == wall.block_id, "Child preserves parent_id")
	_assert(sliced[0].material_id == "brick", "Child preserves material_id")
	_assert(sliced[0].color_tint.is_equal_approx(wall.color_tint), "Child preserves color_tint")
	_assert(sliced[0].audio_material == "stone", "Child preserves audio_material")
	_assert(float(sliced[0].params.get("hp", 0.0)) == 80.0, "Child preserves params.hp")
	_assert(sliced[0].has_tag("destructible"), "Child preserves tags")
	_assert((sum_pos / 6.0).is_equal_approx(wall.position), "Average cell world position equals parent center")
	_assert((sum_local / 6.0).is_equal_approx(Vector3(2.0, 1.25, 0.0)), "Average cell local_position equals parent local_position")
	_assert(sliced[0].collision_size.is_equal_approx(Vector3(4.0 / 3.0, 1.25, 0.5)), "Cell size divides parent extents exactly")


func _test_voxel_slicer_cap_and_rotation() -> void:
	_section("BlockVoxelSlicer — Cell Cap & Rotation Preservation")

	var huge := _make_box("huge_cube", Vector3(10.0, 10.0, 10.0), Vector3.ZERO)
	var capped := BlockVoxelSlicer.slice_blocks([huge], 1.25, 27)
	_assert(capped.size() == 27, "10x10x10 cube clamped to max 27 cells (got %d)" % capped.size())
	_assert(capped[0].collision_size.is_equal_approx(Vector3(10.0 / 3.0, 10.0 / 3.0, 10.0 / 3.0)),
		"Capped cells remain cubic (3x3x3)")

	# 90-degree Y-rotated beam along local X (length 4m -> 4 cells of 1m) should span world Z
	var beam := _make_box("rot_beam", Vector3(4.0, 1.0, 1.0), Vector3(5.0, 2.0, 3.0))
	beam.rotation_y = PI * 0.5
	var rot_cells := BlockVoxelSlicer.slice_blocks([beam], 1.0, 27)
	_assert(rot_cells.size() == 4, "Rotated 4x1x1 beam sliced into 4 cells")
	var min_z := INF
	var max_z := -INF
	var max_x_dev := 0.0
	for c: Block in rot_cells:
		min_z = minf(min_z, c.position.z)
		max_z = maxf(max_z, c.position.z)
		max_x_dev = maxf(max_x_dev, absf(c.position.x - 5.0))
	_assert(max_x_dev < 0.001, "90-deg Y-rotated cells stay at X=5.0 (dev=%.4f)" % max_x_dev)
	_assert(absf((max_z - min_z) - 3.0) < 0.01, "90-deg Y-rotated cells span 3.0m along Z (got %.3f)" % (max_z - min_z))
	_assert(absf(rot_cells[0].rotation_y - PI * 0.5) < 0.001, "Child inherits rotation_y")


func _test_voxel_slicer_skips() -> void:
	_section("BlockVoxelSlicer — Skip Rules")

	var static_big := _make_box("static_floor", Vector3(20.0, 1.0, 20.0), Vector3.ZERO, PackedStringArray())
	var indestr := _make_box("anchor_wall", Vector3(8.0, 4.0, 1.0), Vector3.ZERO, PackedStringArray(["destructible", "indestructible"]))
	var no_slice := _make_box("keep_whole", Vector3(6.0, 4.0, 1.0), Vector3.ZERO, PackedStringArray(["destructible", "no_slice"]))
	var small := _make_box("small_crate", Vector3(1.0, 1.0, 1.0), Vector3.ZERO, PackedStringArray(["destructible"]))

	var cyl := _make_box("barrel", Vector3(2.0, 4.0, 0.0), Vector3.ZERO, PackedStringArray(["destructible", "explosive"]))
	cyl.collision_shape = BlockCategories.SHAPE_CYLINDER

	var ramp := _make_box("ramp", Vector3(4.0, 2.0, 4.0), Vector3.ZERO, PackedStringArray(["destructible"]))
	ramp.collision_shape = BlockCategories.SHAPE_RAMP

	var sphere := _make_box("orb", Vector3(3.0, 6.0, 0.0), Vector3.ZERO, PackedStringArray(["destructible"]))
	sphere.collision_shape = BlockCategories.SHAPE_SPHERE

	var input: Array = [static_big, indestr, no_slice, small, cyl, ramp, sphere]
	var out := BlockVoxelSlicer.slice_blocks(input, 1.25, 64)
	_assert(out.size() == input.size(), "All 7 non-eligible blocks returned untouched (got %d)" % out.size())
	_assert(out[0] == static_big and out[4] == cyl and out[5] == ramp and out[6] == sphere,
		"Original Block instances preserved for skipped shapes/tags")


# =========================================================================
# 2. BlockMeshMerger Destructible Tracking Tests
# =========================================================================

func _test_mesh_merger_tracking_hide_scorch_restore() -> void:
	_section("BlockMeshMerger — Tracked Merge, Hide, Scorch, Restore")

	var asm := Node3D.new()
	asm.name = "TrackedAsm"
	add_child(asm)

	# Two touching destructible boxes sharing a face at X=0.5
	var b1 := _make_box("brick_a", Vector3(1, 1, 1), Vector3(0.0, 0.5, 0.0), PackedStringArray(["destructible"]), "brick")
	var b2 := _make_box("brick_b", Vector3(1, 1, 1), Vector3(1.0, 0.5, 0.0), PackedStringArray(["destructible"]), "brick")
	BlockBuilder.build(b1, asm)
	BlockBuilder.build(b2, asm)

	await get_tree().process_frame

	var draws := BlockMeshMerger.merge(asm, [b1, b2], true)
	_assert(draws == 1, "Merged 2 destructible bricks into 1 draw (got %d)" % draws)
	_assert(asm.has_meta(BlockMeshMerger.META_DESTRUCT_INDEX), "META_DESTRUCT_INDEX attached to asm root")

	var idx: Dictionary = asm.get_meta(BlockMeshMerger.META_DESTRUCT_INDEX)
	_assert(idx.has(b1.block_id) and idx.has(b2.block_id), "Both block IDs indexed")

	var merged_mi: MeshInstance3D = (idx[b1.block_id] as Array)[0]["mesh"] as MeshInstance3D
	_assert(merged_mi != null and merged_mi.has_meta(BlockMeshMerger.META_DESTRUCT_BUFFERS),
		"Merged MeshInstance3D carries META_DESTRUCT_BUFFERS")

	# Touching boxes MUST NOT cull internal faces when tracked (24 verts each = 48 total)
	var orig_arrays := (merged_mi.mesh as ArrayMesh).surface_get_arrays(0)
	var orig_verts: PackedVector3Array = orig_arrays[Mesh.ARRAY_VERTEX]
	var orig_colors: PackedColorArray = orig_arrays[Mesh.ARRAY_COLOR]
	var orig_custom0: PackedFloat32Array = orig_arrays[Mesh.ARRAY_CUSTOM0]
	_assert(orig_verts.size() == 48, "Internal touching faces preserved (48 verts, got %d)" % orig_verts.size())

	# Hide brick_a
	var rec_a: Dictionary = (idx[b1.block_id] as Array)[0]
	var rec_b: Dictionary = (idx[b2.block_id] as Array)[0]
	var hidden_cnt := BlockMeshMerger.hide_blocks(asm, [b1.block_id])
	_assert(hidden_cnt == 1, "hide_blocks returned 1")
	_assert(BlockMeshMerger.hide_blocks(asm, [b1.block_id]) == 0, "hide_blocks is idempotent on already-hidden block")

	var after_hide := (merged_mi.mesh as ArrayMesh).surface_get_arrays(0)
	var hide_verts: PackedVector3Array = after_hide[Mesh.ARRAY_VERTEX]
	var hide_indices: PackedInt32Array = after_hide[Mesh.ARRAY_INDEX]
	var a_all_zero := true
	for vi in range(int(rec_a["v_start"]), int(rec_a["v_start"]) + int(rec_a["v_count"])):
		if hide_verts[vi] != Vector3.ZERO:
			a_all_zero = false
			break
	var b_intact := true
	for vi in range(int(rec_b["v_start"]), int(rec_b["v_start"]) + int(rec_b["v_count"])):
		if not hide_verts[vi].is_equal_approx(orig_verts[vi]):
			b_intact = false
			break
	var a_idx_zero := true
	for ii in range(int(rec_a["i_start"]), int(rec_a["i_start"]) + int(rec_a["i_count"])):
		if hide_indices[ii] != 0:
			a_idx_zero = false
			break
	_assert(a_all_zero, "Hidden block vertices collapsed to Vector3.ZERO")
	_assert(a_idx_zero, "Hidden block index span zeroed")
	_assert(b_intact, "Surviving neighbour vertices untouched")

	# Scorch brick_b (both Array and Dictionary forms)
	var sc_cnt := BlockMeshMerger.scorch_blocks(asm, [b2.block_id], 0.6)
	_assert(sc_cnt == 1, "scorch_blocks(Array, intensity) scorched 1 block")
	var after_scorch := (merged_mi.mesh as ArrayMesh).surface_get_arrays(0)
	var sc_colors: PackedColorArray = after_scorch[Mesh.ARRAY_COLOR]
	var sc_custom0: PackedFloat32Array = after_scorch[Mesh.ARRAY_CUSTOM0]
	var vb0 := int(rec_b["v_start"])
	_assert(sc_colors[vb0].r < orig_colors[vb0].r or sc_colors[vb0].b < orig_colors[vb0].b,
		"scorch_blocks darkened ARRAY_COLOR")
	var unpacked_scorch := BlockMeshMerger.unpack_tint(sc_custom0[vb0])
	_assert(sc_custom0[vb0] >= 1.0 and unpacked_scorch.r < 0.65,
		"scorch_blocks packed darkened tint into ARRAY_CUSTOM0 (r=%.2f)" % unpacked_scorch.r)

	# Restore all
	var restored := BlockMeshMerger.restore_all(asm)
	_assert(restored == 2, "restore_all restored both hidden + scorched blocks (got %d)" % restored)
	var after_restore := (merged_mi.mesh as ArrayMesh).surface_get_arrays(0)
	var rest_verts: PackedVector3Array = after_restore[Mesh.ARRAY_VERTEX]
	var rest_colors: PackedColorArray = after_restore[Mesh.ARRAY_COLOR]
	var rest_custom0: PackedFloat32Array = after_restore[Mesh.ARRAY_CUSTOM0]
	var verts_match := true
	for vi in range(orig_verts.size()):
		if not rest_verts[vi].is_equal_approx(orig_verts[vi]):
			verts_match = false
			break
	_assert(verts_match, "restore_all restored every vertex position exactly")
	_assert(rest_colors[vb0].is_equal_approx(orig_colors[vb0]), "restore_all restored ARRAY_COLOR")
	_assert(is_equal_approx(rest_custom0[vb0], orig_custom0[vb0]), "restore_all restored ARRAY_CUSTOM0")

	asm.free()


func _test_mesh_merger_chunked_tracking() -> void:
	_section("BlockMeshMerger — Chunked (>40m) Destructible Tracking")

	var asm := Node3D.new()
	asm.name = "ChunkedTrackedAsm"
	add_child(asm)

	# Two pairs separated by 50m -> triggers chunked merging
	var b1 := _make_box("c1_a", Vector3(1, 1, 1), Vector3(0, 0.5, 0), PackedStringArray(["destructible"]), "stone")
	var b2 := _make_box("c1_b", Vector3(1, 1, 1), Vector3(2, 0.5, 0), PackedStringArray(["destructible"]), "stone")
	var b3 := _make_box("c2_a", Vector3(1, 1, 1), Vector3(50, 0.5, 0), PackedStringArray(["destructible"]), "stone")
	var b4 := _make_box("c2_b", Vector3(1, 1, 1), Vector3(52, 0.5, 0), PackedStringArray(["destructible"]), "stone")
	var all_b: Array = [b1, b2, b3, b4]
	for b in all_b:
		BlockBuilder.build(b, asm)

	await get_tree().process_frame

	var draws := BlockMeshMerger.merge(asm, all_b, true)
	_assert(draws >= 2, "Chunked merge created >=2 merged draws across 50m span (got %d)" % draws)
	var hid := BlockMeshMerger.hide_blocks(asm, [b1.block_id, b3.block_id])
	_assert(hid == 2, "hide_blocks hid blocks across multiple spatial chunks (got %d)" % hid)
	var rest := BlockMeshMerger.restore_all(asm)
	_assert(rest == 2, "restore_all restored blocks across multiple spatial chunks (got %d)" % rest)

	asm.free()


func _test_mesh_merger_tracking_is_opt_in() -> void:
	_section("BlockMeshMerger — Tracking Is Opt-In (a tag alone changes nothing)")

	# The same four touching boxes merged three ways. A world that merely CONTAINS a
	# "destructible" / "explosive" block and never asked for tracking must come out
	# exactly like one with no such tag: same culled faces, no destruct metadata.
	var results: Dictionary = {}
	for variant: String in ["plain", "tagged", "tracked"]:
		var asm := Node3D.new()
		asm.name = "OptIn_%s" % variant
		add_child(asm)
		var blocks: Array = []
		for i in range(4):
			var tags := PackedStringArray()
			if variant != "plain":
				tags = PackedStringArray(["destructible"] if i % 2 == 0 else ["explosive"])
			var b := _make_box("optin_%s_%d" % [variant, i], Vector3(1, 1, 1),
				Vector3(float(i), 0.5, 0.0), tags, "brick")
			blocks.append(b)
			BlockBuilder.build(b, asm)
		await get_tree().process_frame
		BlockMeshMerger.merge(asm, blocks, variant == "tracked")

		var verts := 0
		var metas := 0
		var stack: Array = [asm]
		while not stack.is_empty():
			var n: Node = stack.pop_back()
			for m in n.get_meta_list():
				if String(m) == String(BlockMeshMerger.META_DESTRUCT_INDEX) \
						or String(m) == String(BlockMeshMerger.META_DESTRUCT_BUFFERS):
					metas += 1
			if n is MeshInstance3D and (n as MeshInstance3D).visible and (n as MeshInstance3D).mesh != null:
				var mesh: Mesh = (n as MeshInstance3D).mesh
				for s in range(mesh.get_surface_count()):
					verts += (mesh.surface_get_arrays(s)[Mesh.ARRAY_VERTEX] as PackedVector3Array).size()
			stack.append_array(n.get_children())
		results[variant] = {"verts": verts, "metas": metas,
			"hid": BlockMeshMerger.hide_blocks(asm, [blocks[0].block_id])}
		asm.free()

	var plain: Dictionary = results["plain"]
	var tagged: Dictionary = results["tagged"]
	var tracked: Dictionary = results["tracked"]
	_assert(int(tagged["metas"]) == 0,
		"Untracked merge of tagged blocks carries no destruct metadata (got %d)" % int(tagged["metas"]))
	_assert(int(tagged["verts"]) == int(plain["verts"]),
		"Tagged-but-untracked merge has the same vertices as an untagged one (%d vs %d)"
			% [int(tagged["verts"]), int(plain["verts"])])
	_assert(int(tagged["hid"]) == 0, "hide_blocks on an untracked merge hides nothing (got %d)" % int(tagged["hid"]))
	_assert(int(tracked["metas"]) >= 2,
		"track_blocks = true attaches the index and the buffers (got %d metas)" % int(tracked["metas"]))
	_assert(int(tracked["verts"]) > int(plain["verts"]),
		"A tracked merge keeps the faces an untracked one culls (%d vs %d)"
			% [int(tracked["verts"]), int(plain["verts"])])
	_assert(int(tracked["hid"]) == 1, "hide_blocks on the tracked merge hides the block (got %d)" % int(tracked["hid"]))


func _test_mesh_merger_batch_edit() -> void:
	_section("BlockMeshMerger — One Batched Edit (hide + scorch + tint, cached index)")

	var asm := Node3D.new()
	asm.name = "BatchAsm"
	add_child(asm)

	var blocks: Array = []
	for i in range(5):
		blocks.append(_make_box("batch_%d" % i, Vector3(1, 1, 1), Vector3(float(i), 0.5, 0.0),
			PackedStringArray(["destructible"]), "brick"))
		BlockBuilder.build(blocks[i], asm)
	await get_tree().process_frame
	BlockMeshMerger.merge(asm, blocks, true)

	var indices := BlockMeshMerger.collect_destruct_indices(asm)
	_assert(indices.size() == 1 and is_same(indices[0], asm.get_meta(BlockMeshMerger.META_DESTRUCT_INDEX)),
		"collect_destruct_indices hands back the live index of the merged root")
	var idx: Dictionary = indices[0]
	var id_hide: String = blocks[0].block_id
	var id_scorch: String = blocks[1].block_id
	var id_tint: String = blocks[2].block_id
	var id_both: String = blocks[3].block_id   # scorched AND tinted by the same call
	var id_plain: String = blocks[4].block_id
	var mi: MeshInstance3D = (idx[id_hide] as Array)[0]["mesh"] as MeshInstance3D
	var orig := (mi.mesh as ArrayMesh).surface_get_arrays(0)
	var orig_colors: PackedColorArray = orig[Mesh.ARRAY_COLOR]
	var orig_custom0: PackedFloat32Array = orig[Mesh.ARRAY_CUSTOM0]
	var orig_verts: PackedVector3Array = orig[Mesh.ARRAY_VERTEX]

	var tint := Color(1.0, 0.25, 0.0, 1.0)
	# The root is not needed when the index is handed in.
	var dirty := BlockMeshMerger.apply_batch_updates(
		null,
		[id_hide],
		{id_hide: 0.7, id_scorch: 0.5, id_both: 0.5},
		{id_tint: tint, id_both: tint},
		indices
	)
	_assert(dirty == 1, "One merged surface, rebuilt once for the whole batch (got %d)" % dirty)

	# Colours are compared in the tracked buffer, which is what gets uploaded: the mesh
	# itself stores them as 8-bit, so a read-back is only good to 1/255.
	var buf: Dictionary = (mi.get_meta(BlockMeshMerger.META_DESTRUCT_BUFFERS) as Array)[0]
	var colors: PackedColorArray = buf["colors"]
	var custom0: PackedFloat32Array = buf["custom0"]
	var now := (mi.mesh as ArrayMesh).surface_get_arrays(0)
	var verts: PackedVector3Array = now[Mesh.ARRAY_VERTEX]
	var mesh_colors: PackedColorArray = now[Mesh.ARRAY_COLOR]
	var uploaded := mesh_colors.size() == colors.size()
	for vi in range(mini(mesh_colors.size(), colors.size())):
		var d: Color = mesh_colors[vi] - colors[vi]
		if absf(d.r) > 0.005 or absf(d.g) > 0.005 or absf(d.b) > 0.005:
			uploaded = false
	_assert(uploaded, "The rebuilt surface carries the buffer's colours (to 8 bits)")

	var rec_hide: Dictionary = (idx[id_hide] as Array)[0]
	var hidden_ok := true
	for vi in range(int(rec_hide["v_start"]), int(rec_hide["v_start"]) + int(rec_hide["v_count"])):
		if verts[vi] != Vector3.ZERO:
			hidden_ok = false
	_assert(hidden_ok, "The hidden block's vertices are collapsed")
	_assert(not (buf["scorch_levels"] as Dictionary).has(id_hide),
		"A block hidden by the call is not scorched by it")

	# Every vertex of the scorched block is its ORIGINAL colour blended toward char,
	# and its packed tint blended the same way: the per-vertex formula, exactly.
	var char_tint := Color(0.10, 0.08, 0.07, 1.0)
	var rec_s: Dictionary = (idx[id_scorch] as Array)[0]
	var scorch_exact := true
	for vi in range(int(rec_s["v_start"]), int(rec_s["v_start"]) + int(rec_s["v_count"])):
		var oc: Color = orig_colors[vi]
		var want := Color(lerpf(oc.r, 0.06, 0.5), lerpf(oc.g, 0.05, 0.5), lerpf(oc.b, 0.04, 0.5), oc.a)
		var want0: float = BlockMeshMerger.pack_tint(BlockMeshMerger.unpack_tint(orig_custom0[vi]).lerp(char_tint, 0.5))
		if not colors[vi].is_equal_approx(want) or not is_equal_approx(custom0[vi], want0):
			scorch_exact = false
	_assert(scorch_exact, "Scorch writes the per-vertex blend on every vertex of the block")

	var packed_tint: float = BlockMeshMerger.pack_tint(tint)
	var tint_exact := true
	for bid: String in [id_tint, id_both]:
		var rec_t: Dictionary = (idx[bid] as Array)[0]
		for vi in range(int(rec_t["v_start"]), int(rec_t["v_start"]) + int(rec_t["v_count"])):
			var want := Color(tint.r, tint.g, tint.b, orig_colors[vi].a)
			if not colors[vi].is_equal_approx(want) or not is_equal_approx(custom0[vi], packed_tint):
				tint_exact = false
	_assert(tint_exact, "Tint writes the overlay colour and keeps each vertex's own alpha")
	_assert(is_equal_approx(float((buf["scorch_levels"] as Dictionary).get(id_both, 0.0)), 0.5),
		"A block scorched and tinted by one call shows the tint and keeps the scorch on record")

	var rec_p: Dictionary = (idx[id_plain] as Array)[0]
	var plain_ok := true
	for vi in range(int(rec_p["v_start"]), int(rec_p["v_start"]) + int(rec_p["v_count"])):
		if not colors[vi].is_equal_approx(orig_colors[vi]) or not verts[vi].is_equal_approx(orig_verts[vi]):
			plain_ok = false
	_assert(plain_ok, "A block the batch did not name is untouched")

	# Clearing the overlay brings the recorded scorch back on the block that had both.
	BlockMeshMerger.clear_tint_overlay(asm)
	var c_colors: PackedColorArray = buf["colors"]
	var rec_b: Dictionary = (idx[id_both] as Array)[0]
	var vb: int = int(rec_b["v_start"])
	var ocb: Color = orig_colors[vb]
	_assert(c_colors[vb].is_equal_approx(Color(lerpf(ocb.r, 0.06, 0.5), lerpf(ocb.g, 0.05, 0.5), lerpf(ocb.b, 0.04, 0.5), ocb.a)),
		"clear_tint_overlay shows the scorch that was recorded under the tint")
	var rec_t2: Dictionary = (idx[id_tint] as Array)[0]
	_assert(c_colors[int(rec_t2["v_start"])].is_equal_approx(orig_colors[int(rec_t2["v_start"])]),
		"clear_tint_overlay restores a block that was only tinted")

	_assert(BlockMeshMerger.apply_batch_updates(asm, [], {}, {}) == 0, "An empty batch does nothing")
	_assert(BlockMeshMerger.apply_batch_updates(asm, [id_hide], {}, {}) == 0,
		"Hiding an already-hidden block rebuilds nothing")

	asm.free()


## A lazy tracked surface keeps no CPU copy until an edit first touches it, then edits exactly
## as an eager one does, and drops its copy again when restore_all puts the original back.
func _test_mesh_merger_lazy_buffers() -> void:
	_section("BlockMeshMerger — Lazy Tracked Buffers")

	var results: Array = []
	for lazy in [false, true]:
		var asm := Node3D.new()
		asm.name = "LazyAsm" if lazy else "EagerAsm"
		add_child(asm)
		var verts := PackedVector3Array()
		var normals := PackedVector3Array()
		var idxs := PackedInt32Array()
		for q in range(3):
			var x0: float = float(q) * 2.0
			var base: int = verts.size()
			verts.append_array([Vector3(x0, 0, 0), Vector3(x0 + 1.0, 0, 0), Vector3(x0 + 1.0, 1, 0), Vector3(x0, 1, 0)])
			for _n in range(4):
				normals.append(Vector3(0, 0, 1))
			idxs.append_array([base, base + 1, base + 2, base, base + 2, base + 3])
		var arrays: Array = []
		arrays.resize(Mesh.ARRAY_MAX)
		arrays[Mesh.ARRAY_VERTEX] = verts
		arrays[Mesh.ARRAY_NORMAL] = normals
		arrays[Mesh.ARRAY_INDEX] = idxs
		var am := ArrayMesh.new()
		am.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, arrays)
		var mi := MeshInstance3D.new()
		mi.mesh = am
		asm.add_child(mi)
		var normals_in: PackedVector3Array = am.surface_get_arrays(0)[Mesh.ARRAY_NORMAL]
		var span_ids: Array[String] = ["a", "b", "c"]
		var span_centers: Array[Vector3] = [Vector3(0.5, 0.5, 0), Vector3(2.5, 0.5, 0), Vector3(4.5, 0.5, 0)]
		BlockMeshMerger._register_tracked_mesh(asm, mi, span_ids,
			PackedInt32Array([4, 4, 4]), PackedInt32Array([6, 6, 6]), span_centers, false, lazy)
		var buf: Dictionary = (mi.get_meta(BlockMeshMerger.META_DESTRUCT_BUFFERS) as Array)[0]
		if lazy:
			_assert(not buf.has("vertices") and not buf.has("arrays"), "A lazy surface holds no CPU copy until an edit")
		_assert(BlockMeshMerger.hide_blocks(asm, ["b"]) == 1, "hide_blocks hides the block (lazy=%s)" % lazy)
		_assert(BlockMeshMerger.scorch_blocks(asm, ["c"], 0.7) >= 1, "scorch_blocks paints the block (lazy=%s)" % lazy)
		var edited := am.surface_get_arrays(0)
		results.append([edited[Mesh.ARRAY_VERTEX], edited[Mesh.ARRAY_INDEX], edited[Mesh.ARRAY_COLOR]])
		_assert(edited[Mesh.ARRAY_NORMAL] == normals_in, "An edit keeps the surface's normals (lazy=%s)" % lazy)
		if lazy:
			_assert((buf["arrays"] as Array)[Mesh.ARRAY_NORMAL] == null, "A lazy copy leaves the normals on the mesh")
		_assert(BlockMeshMerger.restore_all(asm) == 2, "restore_all restores both blocks (lazy=%s)" % lazy)
		var back := am.surface_get_arrays(0)
		_assert(back[Mesh.ARRAY_VERTEX] == verts and back[Mesh.ARRAY_INDEX] == idxs,
			"restore_all puts the original back (lazy=%s)" % lazy)
		if lazy:
			_assert(buf.get("lazy", false) and not buf.has("vertices"), "restore_all drops the lazy copy again")
			_assert(BlockMeshMerger.hide_blocks(asm, ["a"]) == 1, "A released surface reads itself back for the next edit")
		asm.free()
	_assert(results[0] == results[1], "A lazy surface edits exactly as an eager one does")


## Three quads in a row as one tracked surface under `asm`, spans `ids`.
func _quad_row_mesh(asm: Node3D, ids: Array[String], lazy: bool) -> MeshInstance3D:
	var verts := PackedVector3Array()
	var normals := PackedVector3Array()
	var idxs := PackedInt32Array()
	for q in range(3):
		var x0: float = float(q) * 2.0
		var base: int = verts.size()
		verts.append_array([Vector3(x0, 0, 0), Vector3(x0 + 1.0, 0, 0), Vector3(x0 + 1.0, 1, 0), Vector3(x0, 1, 0)])
		for _n in range(4):
			normals.append(Vector3(0, 0, 1))
		idxs.append_array([base, base + 1, base + 2, base, base + 2, base + 3])
	var arrays: Array = []
	arrays.resize(Mesh.ARRAY_MAX)
	arrays[Mesh.ARRAY_VERTEX] = verts
	arrays[Mesh.ARRAY_NORMAL] = normals
	arrays[Mesh.ARRAY_INDEX] = idxs
	var cols := PackedColorArray()
	var c0 := PackedFloat32Array()
	for vi in verts.size():
		cols.append(Color(0.5, 0.4, 0.3))
		c0.append(BlockMeshMerger.pack_tint(Color.WHITE))
	arrays[Mesh.ARRAY_COLOR] = cols
	arrays[Mesh.ARRAY_CUSTOM0] = c0
	var am := ArrayMesh.new()
	am.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, arrays, [], {},
		Mesh.ARRAY_CUSTOM_R_FLOAT << Mesh.ARRAY_FORMAT_CUSTOM0_SHIFT)
	var mi := MeshInstance3D.new()
	mi.mesh = am
	asm.add_child(mi)
	var centers: Array[Vector3] = [Vector3(0.5, 0.5, 0), Vector3(2.5, 0.5, 0), Vector3(4.5, 0.5, 0)]
	BlockMeshMerger._register_tracked_mesh(asm, mi, ids, PackedInt32Array([4, 4, 4]), PackedInt32Array([6, 6, 6]),
		centers, false, lazy)
	return mi


## release_copies keeps the most recently edited lazy copies and drops the rest. A dropped copy of an edited surface
## takes its originals: the mesh keeps the edits, the next edit reads them back and carries on exactly as if nothing
## had been dropped, and restore_all leaves that surface alone (originals_lost says so) while restoring the others.
func _test_mesh_merger_release_copies() -> void:
	_section("BlockMeshMerger — Capped Lazy Copies")
	BlockMeshMerger._prune_dead_copies()  # what earlier tests' freed worlds left

	var asm := Node3D.new()
	asm.name = "CapAsm"
	add_child(asm)
	var m1: MeshInstance3D = _quad_row_mesh(asm, ["a", "b", "c"] as Array[String], true)
	var m2: MeshInstance3D = _quad_row_mesh(asm, ["x", "y", "z"] as Array[String], true)
	var b1: Dictionary = (m1.get_meta(BlockMeshMerger.META_DESTRUCT_BUFFERS) as Array)[0]
	var b2: Dictionary = (m2.get_meta(BlockMeshMerger.META_DESTRUCT_BUFFERS) as Array)[0]
	BlockMeshMerger.hide_blocks(asm, ["a"])
	BlockMeshMerger.hide_blocks(asm, ["x"])
	var m1_before: Array = (m1.mesh as ArrayMesh).surface_get_arrays(0)
	_assert(BlockMeshMerger.release_copies(1) == 1, "release_copies(1) drops one of two copies")
	_assert(b1.get("lazy", false) and not b1.has("vertices"), "The least recently edited copy is the one dropped")
	_assert(not b2.get("lazy", false), "The most recently edited copy is kept")
	_assert(b1.get("originals_lost", false) and BlockMeshMerger.originals_lost(asm), "An edited surface's dropped copy loses its originals")
	var m1_after: Array = (m1.mesh as ArrayMesh).surface_get_arrays(0)
	_assert(m1_after[Mesh.ARRAY_VERTEX] == m1_before[Mesh.ARRAY_VERTEX] and m1_after[Mesh.ARRAY_INDEX] == m1_before[Mesh.ARRAY_INDEX],
		"Dropping a copy leaves its mesh as it was")

	# The next edit reads the edited mesh back and ends where an undropped surface does.
	BlockMeshMerger.hide_blocks(asm, ["b"])
	var ref_asm := Node3D.new()
	add_child(ref_asm)
	var ref: MeshInstance3D = _quad_row_mesh(ref_asm, ["a", "b", "c"] as Array[String], false)
	BlockMeshMerger.hide_blocks(ref_asm, ["a"])
	BlockMeshMerger.hide_blocks(ref_asm, ["b"])
	var got: Array = (m1.mesh as ArrayMesh).surface_get_arrays(0)
	var want: Array = (ref.mesh as ArrayMesh).surface_get_arrays(0)
	_assert(got[Mesh.ARRAY_VERTEX] == want[Mesh.ARRAY_VERTEX] and got[Mesh.ARRAY_INDEX] == want[Mesh.ARRAY_INDEX],
		"An edit after a dropped copy ends where an undropped surface does")
	_assert(BlockMeshMerger.hide_blocks(asm, ["a"]) == 0, "A block hidden before the drop is still known as hidden")

	_assert(BlockMeshMerger.restore_all(asm) == 1, "restore_all restores only the surface that kept its originals")
	var m2_back: Array = (m2.mesh as ArrayMesh).surface_get_arrays(0)
	var m2_ref: Array = (_quad_row_mesh(ref_asm, ["p", "q", "r"] as Array[String], false).mesh as ArrayMesh).surface_get_arrays(0)
	_assert(m2_back[Mesh.ARRAY_VERTEX] == m2_ref[Mesh.ARRAY_VERTEX], "...and puts that one back")
	_assert(BlockMeshMerger.originals_lost(asm), "The other still says it lost its originals")
	BlockMeshMerger.release_copies(0)
	_assert(BlockMeshMerger.release_copies(0) == 0, "release_copies(0) leaves no copy")
	asm.free()
	ref_asm.free()

	# A tinted copy (Stress Vision) stays until its tint is cleared: clearing paints back from its originals.
	var t_asm := Node3D.new()
	add_child(t_asm)
	var tm: MeshInstance3D = _quad_row_mesh(t_asm, ["t1", "t2"] as Array[String], true)
	var tb: Dictionary = (tm.get_meta(BlockMeshMerger.META_DESTRUCT_BUFFERS) as Array)[0]
	var t_before: Array = (tm.mesh as ArrayMesh).surface_get_arrays(0)
	BlockMeshMerger.tint_blocks(t_asm, {"t1": Color(1, 0, 0)})
	_assert(BlockMeshMerger.release_copies(0) == 0 and tb.has("colors"), "release_copies keeps a tinted copy")
	_assert(BlockMeshMerger.clear_tint_overlay(t_asm) == 1, "...so its tint clears after a release_copies(0)")
	var t_after: Array = (tm.mesh as ArrayMesh).surface_get_arrays(0)
	_assert(t_after[Mesh.ARRAY_COLOR] == t_before[Mesh.ARRAY_COLOR] and t_after[Mesh.ARRAY_CUSTOM0] == t_before[Mesh.ARRAY_CUSTOM0],
		"...back to the colours it had")
	BlockMeshMerger.release_copies(0)

	# Freeing a world with copies in it frees them: the list holds a weak reference to each mesh, never its buffer.
	BlockMeshMerger.hide_blocks(t_asm, ["t2"])
	var holds_buffer := false
	for e: Variant in BlockMeshMerger._lazy_copies:
		holds_buffer = holds_buffer or not (e is Array and (e as Array)[0] is WeakRef)
	_assert(not BlockMeshMerger._lazy_copies.is_empty() and not holds_buffer, "The copy list holds weak references, not buffers")
	t_asm.free()
	BlockMeshMerger._prune_dead_copies()
	_assert(BlockMeshMerger._lazy_copies.is_empty(), "A freed world's copies leave the list with it")


## A block whose visuals are two meshes lands in one merged surface as TWO spans.
## Hiding it must take both. (The old per-span loop marked the block hidden on the
## first span and then skipped the second as "already hidden".)
func _test_mesh_merger_two_span_block() -> void:
	_section("BlockMeshMerger — A Block With Two Spans In One Surface")

	var asm := Node3D.new()
	asm.name = "TwoSpanAsm"
	add_child(asm)

	# Three quads in a row: twin | other | twin.
	var verts := PackedVector3Array()
	var normals := PackedVector3Array()
	var idxs := PackedInt32Array()
	for q in range(3):
		var x0: float = float(q) * 2.0
		var base: int = verts.size()
		verts.append_array([Vector3(x0, 0, 0), Vector3(x0 + 1.0, 0, 0), Vector3(x0 + 1.0, 1, 0), Vector3(x0, 1, 0)])
		for _n in range(4):
			normals.append(Vector3(0, 0, 1))
		idxs.append_array([base, base + 1, base + 2, base, base + 2, base + 3])
	var arrays: Array = []
	arrays.resize(Mesh.ARRAY_MAX)
	arrays[Mesh.ARRAY_VERTEX] = verts
	arrays[Mesh.ARRAY_NORMAL] = normals
	arrays[Mesh.ARRAY_INDEX] = idxs
	var am := ArrayMesh.new()
	am.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, arrays)
	var mi := MeshInstance3D.new()
	mi.mesh = am
	asm.add_child(mi)

	var span_ids: Array[String] = ["twin", "other", "twin"]
	var span_centers: Array[Vector3] = [Vector3(0.5, 0.5, 0), Vector3(2.5, 0.5, 0), Vector3(4.5, 0.5, 0)]
	BlockMeshMerger._register_tracked_mesh(asm, mi, span_ids,
		PackedInt32Array([4, 4, 4]), PackedInt32Array([6, 6, 6]), span_centers)
	_assert(mi.has_meta(BlockMeshMerger.META_DESTRUCT_BUFFERS), "The hand-built mesh is tracked")
	var idx: Dictionary = asm.get_meta(BlockMeshMerger.META_DESTRUCT_INDEX, {})
	_assert((idx.get("twin", []) as Array).size() == 2, "The block has two spans in the surface")

	_assert(BlockMeshMerger.hide_blocks(asm, ["twin"]) == 1, "hide_blocks counts the block once")
	var after := am.surface_get_arrays(0)
	var a_verts: PackedVector3Array = after[Mesh.ARRAY_VERTEX]
	var a_idx: PackedInt32Array = after[Mesh.ARRAY_INDEX]
	var both_gone := true
	for vi in [0, 1, 2, 3, 8, 9, 10, 11]:
		if a_verts[vi] != Vector3.ZERO:
			both_gone = false
	for ii in range(0, 6):
		if a_idx[ii] != 0:
			both_gone = false
	for ii in range(12, 18):
		if a_idx[ii] != 0:
			both_gone = false
	_assert(both_gone, "Both spans of the block are hidden, not just the first")
	var other_ok := true
	for vi in range(4, 8):
		if not a_verts[vi].is_equal_approx(verts[vi]):
			other_ok = false
	for ii in range(6, 12):
		if a_idx[ii] != idxs[ii]:
			other_ok = false
	_assert(other_ok, "The block between them is untouched")
	_assert(BlockMeshMerger.hide_blocks(asm, ["twin"]) == 0, "Hiding it again does nothing")

	asm.free()


# What the renderer holds for surface 0 of `am`, as the engine encoded it. The headless
# renderer keeps the bytes it was given and ignores a region update, which is what lets
# the test below replay the updates itself and compare with a real rebuild.
func _surface_bytes(am: ArrayMesh) -> Dictionary:
	return RenderingServer.mesh_get_surface(am.get_rid(), 0)


func _test_mesh_merger_in_place_edits() -> void:
	_section("BlockMeshMerger — Edits In Place (region uploads match a rebuild, byte for byte)")

	var asm := Node3D.new()
	asm.name = "InPlaceAsm"
	add_child(asm)
	var blocks: Array = []
	for i in range(6):
		var b := _make_box("inplace_%d" % i, Vector3(1, 1, 1), Vector3(float(i), 0.5, 0.0),
			PackedStringArray(["destructible"]), "brick")
		if i == 4:
			b.color_tint = Color(0.9, 0.4, 0.2)  # a block with a packed tint of its own
		blocks.append(b)
		BlockBuilder.build(b, asm)
	await get_tree().process_frame
	BlockMeshMerger.merge(asm, blocks, true)
	var indices := BlockMeshMerger.collect_destruct_indices(asm)
	var idx: Dictionary = indices[0]
	var mi: MeshInstance3D = (idx[blocks[0].block_id] as Array)[0]["mesh"] as MeshInstance3D
	var am := mi.mesh as ArrayMesh
	var buf: Dictionary = (mi.get_meta(BlockMeshMerger.META_DESTRUCT_BUFFERS) as Array)[0]
	var before: Dictionary = _surface_bytes(am)
	var vertex_bytes: PackedByteArray = (before["vertex_data"] as PackedByteArray).duplicate()
	var attr_bytes: PackedByteArray = (before["attribute_data"] as PackedByteArray).duplicate()
	_assert(not vertex_bytes.is_empty() and not attr_bytes.is_empty(),
		"The renderer hands back the surface's vertex and attribute bytes")

	BlockMeshMerger.region_edits = 1
	BlockMeshMerger.region_log_on = true
	BlockMeshMerger.region_log.clear()
	var tint := Color(0.2, 0.9, 0.4, 1.0)
	BlockMeshMerger.apply_batch_updates(null, [blocks[0].block_id, blocks[3].block_id],
		{blocks[1].block_id: 0.5, blocks[4].block_id: 0.35}, {blocks[2].block_id: tint}, indices)
	# A second paint of a block already painted takes the bytes kept on its record.
	BlockMeshMerger.apply_batch_updates(null, [], {blocks[1].block_id: 0.8}, {}, indices)
	BlockMeshMerger.region_log_on = false
	BlockMeshMerger.region_edits = 0

	var log: Array = BlockMeshMerger.region_log.duplicate()
	BlockMeshMerger.region_log.clear()
	var vertex_uploads := 0
	var vertex_upload_bytes := 0
	var attr_uploads := 0
	var in_bounds := true
	for entry: Array in log:
		var data: PackedByteArray = entry[3]
		var target: PackedByteArray = vertex_bytes if int(entry[1]) == 0 else attr_bytes
		var off: int = int(entry[2])
		if not is_same(entry[0], am) or off < 0 or off + data.size() > target.size():
			in_bounds = false
			continue
		for k in range(data.size()):
			target[off + k] = data[k]
		if int(entry[1]) == 0:
			vertex_bytes = target
			vertex_uploads += 1
			vertex_upload_bytes += data.size()
		else:
			attr_bytes = target
			attr_uploads += 1
	_assert(in_bounds, "Every upload lands inside the surface's own buffers")
	# Blocks 0 and 3 do not touch in the buffer: two runs, each as long as its block and
	# no longer. Nothing of the chunk between them is read or sent.
	var hidden_verts: int = 0
	for hid: String in [blocks[0].block_id, blocks[3].block_id]:
		for hrec: Dictionary in (idx[hid] as Array):
			hidden_verts += int(hrec["v_count"])
	_assert(vertex_uploads == 2, "Two hidden blocks that do not touch are two vertex uploads (got %d)" % vertex_uploads)
	_assert(vertex_upload_bytes == hidden_verts * 12,
		"...of exactly the hidden vertices' bytes (%d sent, %d hidden)" % [vertex_upload_bytes, hidden_verts * 12])
	_assert(not buf.has("vbytes"), "No byte copy of the chunk is kept to hide from")
	_assert(attr_uploads == 4, "Each painted block span is one attribute upload (got %d)" % attr_uploads)
	_assert((_surface_bytes(am)["vertex_data"] as PackedByteArray) == (before["vertex_data"] as PackedByteArray),
		"The surface itself was not rebuilt")

	# What a rebuild of the same edits gives: the tracked buffer, committed whole.
	_assert((buf.get("pending_hide", []) as Array).size() == 2,
		"An in-place hide leaves the tracked vertex array for a rebuild to bring up to date")
	BlockMeshMerger._flush_pending_hides(buf)
	var want_arrays: Array = (buf["arrays"] as Array).duplicate()
	want_arrays[Mesh.ARRAY_VERTEX] = buf["vertices"]
	want_arrays[Mesh.ARRAY_COLOR] = buf["colors"]
	want_arrays[Mesh.ARRAY_CUSTOM0] = buf["custom0"]
	var want_mesh := ArrayMesh.new()
	want_mesh.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, want_arrays, [], {}, int(buf["fmt_flags"]))
	var want: Dictionary = _surface_bytes(want_mesh)
	_assert(int(want["format"]) == int(before["format"]), "A rebuild keeps the surface's format")
	_assert(vertex_bytes == (want["vertex_data"] as PackedByteArray),
		"Replayed vertex uploads equal the rebuilt vertex buffer")
	_assert(attr_bytes == (want["attribute_data"] as PackedByteArray),
		"Replayed attribute uploads equal the rebuilt attribute buffer (colour, uv, packed tint)")
	_assert((buf["hidden_blocks"] as Dictionary).has(blocks[0].block_id)
		and is_equal_approx(float((buf["scorch_levels"] as Dictionary)[blocks[1].block_id]), 0.8),
		"...and the buffer's own record of what is hidden and scorched is the same either way")

	# A surface the in-place path does not know is rebuilt, and says so by changing.
	var restored := BlockMeshMerger.restore_all(asm)
	_assert(restored == 5, "restore_all puts every edited block back (got %d)" % restored)
	_assert((_surface_bytes(am)["vertex_data"] as PackedByteArray) == (before["vertex_data"] as PackedByteArray)
		and (_surface_bytes(am)["attribute_data"] as PackedByteArray) == (before["attribute_data"] as PackedByteArray),
		"After restore_all the surface is byte for byte what the merge built")

	asm.queue_free()
	await get_tree().process_frame


# A flat quad of `cols` x 1 cells in the XY plane, 1 m wide, centred on the origin.
func _quad_strip(cols: int, with_color: bool = false) -> ArrayMesh:
	var v := PackedVector3Array()
	var n := PackedVector3Array()
	var uv := PackedVector2Array()
	var c := PackedColorArray()
	var idx := PackedInt32Array()
	for i in range(cols):
		var x0: float = -0.5 + float(i) / float(cols)
		var x1: float = -0.5 + float(i + 1) / float(cols)
		var base: int = v.size()
		for p in [Vector3(x0, -0.5, 0.0), Vector3(x1, -0.5, 0.0), Vector3(x1, 0.5, 0.0), Vector3(x0, 0.5, 0.0)]:
			v.append(p)
			n.append(Vector3(0, 0, 1))
			uv.append(Vector2(p.x + 0.5, p.y + 0.5))
			c.append(Color(0.5, 0.6, 0.7, 1.0))
		idx.append_array(PackedInt32Array([base, base + 1, base + 2, base, base + 2, base + 3]))
	var arrays: Array = []
	arrays.resize(Mesh.ARRAY_MAX)
	arrays[Mesh.ARRAY_VERTEX] = v
	arrays[Mesh.ARRAY_NORMAL] = n
	arrays[Mesh.ARRAY_TEX_UV] = uv
	if with_color:
		arrays[Mesh.ARRAY_COLOR] = c
	arrays[Mesh.ARRAY_INDEX] = idx
	var m := ArrayMesh.new()
	m.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, arrays)
	return m


func _test_mesh_merger_attached() -> void:
	_section("BlockMeshMerger — Attached Meshes (a block's skin goes where the block goes)")

	var asm := Node3D.new()
	asm.name = "AttachedAsm"
	asm.position = Vector3(100.0, 0.0, 0.0)  # the root is not at the origin
	add_child(asm)
	var mat_a := StandardMaterial3D.new()
	var mat_b := StandardMaterial3D.new()
	var blocks: Array = []
	var items: Array = []
	var near_nodes: Array = []
	for i in range(3):
		var b := _make_box("skinned_%d" % i, Vector3(1, 1, 1), Vector3(float(i) * 2.0, 0.5, 0.0),
			PackedStringArray(["destructible"]), "brick")
		blocks.append(b)
		BlockBuilder.build(b, asm)
		# A small trim (one quad, no colour of its own) on every block...
		var trim := MeshInstance3D.new()
		trim.name = "Trim"
		trim.mesh = _quad_strip(1)
		trim.material_override = mat_a
		trim.position = Vector3(0.0, 0.0, 0.6)
		b.node.add_child(trim)
		items.append([trim, b.block_id])
		# ...and a near / far pair, the near one shown while the far one is too close.
		var far := MeshInstance3D.new()
		far.name = "Far"
		far.mesh = _quad_strip(1, true)
		far.material_override = mat_b
		far.visibility_range_begin = 30.0
		b.node.add_child(far)
		var near := MeshInstance3D.new()
		near.name = "Near"
		near.mesh = _quad_strip(100, true)  # 400 vertices: over ATTACHED_PAINT_MAX_VERTS
		near.material_override = mat_b
		near.visibility_range_end = 31.0
		b.node.add_child(near)
		near.visibility_parent = near.get_path_to(far)
		items.append([far, b.block_id])
		items.append([near, b.block_id])
		near_nodes.append(near)
	# One node that cannot be merged: its visibility parent is not among the items.
	var orphan_parent := MeshInstance3D.new()
	orphan_parent.mesh = _quad_strip(1)
	blocks[0].node.add_child(orphan_parent)
	var orphan := MeshInstance3D.new()
	orphan.name = "Orphan"
	orphan.mesh = _quad_strip(1)
	blocks[0].node.add_child(orphan)
	orphan.visibility_parent = orphan.get_path_to(orphan_parent)
	items.append([orphan, blocks[0].block_id])
	await get_tree().process_frame

	BlockMeshMerger.merge(asm, blocks, true)
	var merged := BlockMeshMerger.merge_attached(asm, items, true, 16.0)
	_assert(merged == 9, "Nine attached nodes merged away, the orphan left alone (got %d)" % merged)
	_assert(is_instance_valid(orphan) and orphan.get_parent() == blocks[0].node,
		"A node whose visibility parent is not being merged stays as it was")
	_assert(not is_instance_valid(near_nodes[0]), "Merged nodes are freed")

	var outs: Array = []
	for child in asm.get_children():
		if child is MeshInstance3D and child.has_meta(&"attached_merged"):
			outs.append(child)
	_assert(outs.size() == 3, "Three groups: the trims, the far meshes, the near meshes (got %d)" % outs.size())
	var out_trim: MeshInstance3D = null
	var out_far: MeshInstance3D = null
	var out_near: MeshInstance3D = null
	for o: MeshInstance3D in outs:
		if o.material_override == mat_a:
			out_trim = o
		elif o.visibility_range_begin > 0.0:
			out_far = o
		else:
			out_near = o
	_assert(out_trim != null and out_far != null and out_near != null,
		"Each group keeps its material and its visibility range")
	_assert(out_near != null and out_far != null and out_near.get_node_or_null(out_near.visibility_parent) == out_far,
		"The near chunk's visibility parent is the far chunk")

	var idx: Dictionary = asm.get_meta(BlockMeshMerger.META_DESTRUCT_INDEX)
	var recs: Array = idx[blocks[1].block_id]
	var attached_recs := 0
	for rec: Dictionary in recs:
		if rec.has("attached"):
			attached_recs += 1
	_assert(recs.size() == 4 and attached_recs == 3,
		"A block is indexed in its own mesh and in all three attached ones (%d records, %d attached)" % [recs.size(), attached_recs])

	# Vertices land where the node drew them: block 1 stands at x = 2, its trim 0.6 in front.
	var trim_buf: Dictionary = (out_trim.get_meta(BlockMeshMerger.META_DESTRUCT_BUFFERS) as Array)[0]
	var trim_rec: Dictionary = {}
	for rec: Dictionary in recs:
		if is_same(rec["mesh"], out_trim):
			trim_rec = rec
	var tv: PackedVector3Array = trim_buf["vertices"]
	var first: Vector3 = tv[int(trim_rec["v_start"])]
	_assert(first.is_equal_approx(Vector3(1.5, 0.0, 0.6)),
		"Attached vertices are in the root's space (got %s)" % str(first))
	var trim_arrays: Array = (out_trim.mesh as ArrayMesh).surface_get_arrays(0)
	_assert(trim_arrays[Mesh.ARRAY_COLOR] != null and trim_arrays[Mesh.ARRAY_CUSTOM0] != null,
		"A tracked attached mesh carries colour and the packed tint even when its source had neither")

	# Hide, scorch: the block's attached spans go with it.
	var id_hide: String = blocks[1].block_id
	var id_scorch: String = blocks[2].block_id
	BlockMeshMerger.apply_batch_updates(asm, [id_hide], {id_scorch: 0.6}, {})
	var hidden_everywhere := true
	for o: MeshInstance3D in outs:
		var b: Dictionary = (o.get_meta(BlockMeshMerger.META_DESTRUCT_BUFFERS) as Array)[0]
		if not (b["hidden_blocks"] as Dictionary).has(id_hide):
			hidden_everywhere = false
	_assert(hidden_everywhere, "Hiding a block hides it in every attached mesh")
	tv = trim_buf["vertices"]
	_assert(tv[int(trim_rec["v_start"])] == Vector3.ZERO, "...its attached vertices are collapsed")
	var near_buf: Dictionary = (out_near.get_meta(BlockMeshMerger.META_DESTRUCT_BUFFERS) as Array)[0]
	_assert((trim_buf["scorch_levels"] as Dictionary).has(id_scorch),
		"A small attached span is scorched with its block")
	_assert(not (near_buf["scorch_levels"] as Dictionary).has(id_scorch),
		"A span over ATTACHED_PAINT_MAX_VERTS is not painted")

	var restored := BlockMeshMerger.restore_all(asm)
	_assert(restored == 2, "restore_all restores attached meshes with the rest (got %d)" % restored)
	tv = trim_buf["vertices"]
	_assert(tv[int(trim_rec["v_start"])].is_equal_approx(Vector3(1.5, 0.0, 0.6)), "...vertices back in place")

	# The destruction system needs nothing new: a blast hides the attached spans too.
	BlockCollisionMerger.merge(asm, blocks)
	var destruction := BlockDestructionSystem.new()
	destruction.setup(asm, blocks, {"ground_y": 0.0, "use_structural_fea": false})
	var res: Dictionary = destruction.apply_blast(asm.to_global(Vector3(0.0, 0.5, 0.0)), 0.8, 500.0)
	_assert((res.get("destroyed", []) as Array).size() == 1, "A blast destroys the one block it reaches")
	var prof: Dictionary = destruction.get_last_blast_profile()
	var prof_keys_ok := true
	for pk: String in ["damage_ms", "solve_ms", "mesh_ms", "collision_ms", "nodes_ms", "registry_ms", "total_ms"]:
		if not prof.has(pk) or float(prof[pk]) < 0.0:
			prof_keys_ok = false
	_assert(prof_keys_ok and int(prof.get("removed", -1)) == 1,
		"get_last_blast_profile says where the blast's time went and that it removed 1 block")
	var parts_ms: float = float(prof["damage_ms"]) + float(prof["solve_ms"]) + float(prof["mesh_ms"]) \
		+ float(prof["collision_ms"]) + float(prof["nodes_ms"]) + float(prof["registry_ms"])
	_assert(absf(parts_ms - float(prof["total_ms"])) < 0.01, "...and its parts add up to its total")
	var mesh_prof: Dictionary = BlockMeshMerger.last_batch_profile
	_assert(int(mesh_prof.get("hide_spans", 0)) >= 3 and int(mesh_prof.get("surfaces", 0)) >= 2,
		"The mesh edit's own profile counts the block's spans (its box, its trim, its skin: %d spans on %d surfaces)" % [
			int(mesh_prof.get("hide_spans", 0)), int(mesh_prof.get("surfaces", 0))])
	_assert((trim_buf["hidden_blocks"] as Dictionary).has(blocks[0].block_id)
		and (near_buf["hidden_blocks"] as Dictionary).has(blocks[0].block_id),
		"...and its trim and skin are hidden with it")
	destruction.reset_all()
	_assert(not (trim_buf["hidden_blocks"] as Dictionary).has(blocks[0].block_id), "reset_all brings them back")

	# Untracked: fewer draws and nothing else.
	var plain := Node3D.new()
	plain.name = "PlainAttached"
	add_child(plain)
	var plain_items: Array = []
	for i in range(4):
		var holder := Node3D.new()
		holder.position = Vector3(float(i), 0.0, 0.0)
		plain.add_child(holder)
		var q := MeshInstance3D.new()
		q.mesh = _quad_strip(1)
		q.material_override = mat_a
		holder.add_child(q)
		plain_items.append([q, "plain_%d" % i])
	await get_tree().process_frame
	_assert(BlockMeshMerger.merge_attached(plain, plain_items) == 4, "An untracked merge takes the nodes too")
	_assert(not plain.has_meta(BlockMeshMerger.META_DESTRUCT_INDEX), "...and builds no index")
	var plain_out: MeshInstance3D = null
	for child in plain.get_children():
		if child is MeshInstance3D:
			plain_out = child
	_assert(plain_out != null and not plain_out.has_meta(BlockMeshMerger.META_DESTRUCT_BUFFERS)
		and (plain_out.mesh as ArrayMesh).surface_get_arrays(0)[Mesh.ARRAY_COLOR] == null,
		"...keeps no buffers and adds no colour channel the source did not have")

	# A skin node that holds another skin node (a model's body with its trim under it):
	# both merge, and freeing the outer one must not take the inner one's turn with it.
	var nest := Node3D.new()
	nest.name = "NestedAttached"
	add_child(nest)
	var nest_holder := Node3D.new()
	nest.add_child(nest_holder)
	var outer := MeshInstance3D.new()
	outer.name = "Outer"
	outer.mesh = _quad_strip(1)
	outer.material_override = mat_a
	nest_holder.add_child(outer)
	var inner := MeshInstance3D.new()
	inner.name = "Inner"
	inner.mesh = _quad_strip(2)
	inner.material_override = mat_a
	inner.position = Vector3(0.0, 1.0, 0.0)
	outer.add_child(inner)
	var keeper := Node3D.new()  # something that is not a mesh and must keep its place
	keeper.name = "Keeper"
	keeper.position = Vector3(0.0, 2.0, 0.0)
	outer.add_child(keeper)
	await get_tree().process_frame
	var keeper_at: Vector3 = keeper.global_position
	var nested := BlockMeshMerger.merge_attached(nest, [[outer, "nest_block"], [inner, "nest_block"]], true, 16.0)
	await get_tree().process_frame
	_assert(nested == 2, "A skin node and the skin node under it both merge (got %d)" % nested)
	_assert(is_instance_valid(outer) and outer.mesh == null,
		"The outer one is emptied, not freed: it still holds a node")
	_assert(is_instance_valid(keeper) and keeper.global_position.is_equal_approx(keeper_at),
		"...and what it holds stays where it was")
	var nest_idx: Dictionary = nest.get_meta(BlockMeshMerger.META_DESTRUCT_INDEX, {})
	var nest_verts := 0
	for nrec: Dictionary in (nest_idx.get("nest_block", []) as Array):
		nest_verts += int(nrec["v_count"])
	_assert(nest_verts == 4 + 8, "Both nodes' vertices are filed under the block (got %d)" % nest_verts)

	asm.queue_free()
	plain.queue_free()
	nest.queue_free()
	await get_tree().process_frame


# =========================================================================
# 3. BlockDestructionSystem Tests
# =========================================================================

func _test_destruction_blast_hp_and_immunity() -> void:
	_section("BlockDestructionSystem — Blast Falloff, HP & Indestructible Immunity")

	var root := Node3D.new()
	root.name = "BlastTestRoot"
	add_child(root)

	# Grounded destructible concrete wall (hp=80), glass pane (hp=15), indestructible floor
	var floor_b := _make_box("arena_floor", Vector3(20, 1, 20), Vector3(0, -0.5, 0),
		PackedStringArray(["indestructible"]), "concrete")
	var wall_near := _make_box("wall_near", Vector3(1, 1, 1), Vector3(0, 0.5, 0),
		PackedStringArray(["destructible"]), "concrete", {"hp": 80.0})
	var wall_tough := _make_box("wall_tough", Vector3(1, 1, 1), Vector3(2.5, 0.5, 0),
		PackedStringArray(["destructible"]), "concrete", {"hp": 120.0})
	var glass_pane := _make_box("glass_pane", Vector3(1, 1, 1), Vector3(-1.5, 0.5, 0),
		PackedStringArray(["destructible", "glass"]), "glass", {"hp": 15.0})

	var blocks: Array = [floor_b, wall_near, wall_tough, glass_pane]
	for b in blocks:
		BlockBuilder.build(b, root)

	await get_tree().process_frame

	BlockMeshMerger.merge(root, blocks, true)
	BlockCollisionMerger.merge(root, blocks)

	var sys := BlockDestructionSystem.new()
	sys.setup(root, blocks, {"ground_y": 0.0})

	var stats0 := sys.get_stats()
	_assert(stats0["total_destructible"] == 3 and stats0["destroyed_count"] == 0,
		"Tracks 3 destructible blocks (indestructible excluded)")

	# First blast: origin at (0, 0.5, 0), radius 4.0, damage 90
	# wall_near (dist 0 -> 90 dmg >= 80 HP) destroyed
	# glass_pane (dist 1.0 -> ~74 dmg >= 15 HP) destroyed
	# wall_tough (dist 2.0 -> 90 * (1 - 0.5*0.7) = 58.5 dmg < 120 HP) damaged survivor!
	# floor_b indestructible -> immune!
	var res1 := sys.apply_blast(Vector3(0, 0.5, 0), 4.0, 90.0)
	_assert(res1["destroyed"].size() == 2, "Blast 1 destroyed 2 blocks (got %d)" % res1["destroyed"].size())
	_assert(sys.is_destroyed(wall_near.block_id) and sys.is_destroyed(glass_pane.block_id),
		"wall_near and glass_pane destroyed")
	_assert(not sys.is_destroyed(floor_b.block_id), "Indestructible floor immune to blast")
	_assert(not sys.is_destroyed(wall_tough.block_id), "Tough wall survived first blast")
	_assert(wall_tough.block_id in res1["damaged"], "Tough wall reported in damaged array")
	_assert(sys.get_block_hp(wall_tough.block_id) < 120.0 and sys.get_block_hp(wall_tough.block_id) > 0.0,
		"Tough wall HP reduced by falloff damage (hp=%.1f)" % sys.get_block_hp(wall_tough.block_id))

	# Verify merged collision shapes actually shrank from 4 to 2
	var merged_body: StaticBody3D = null
	for c in root.get_children():
		if c is StaticBody3D and c.has_meta(BlockCollisionMerger.META_MERGED):
			merged_body = c
			break
	_assert(merged_body != null, "Merged StaticBody3D found")
	if merged_body != null:
		var shape_cnt := PhysicsServer3D.body_get_shape_count(merged_body.get_rid())
		_assert(shape_cnt == 2, "Collision shapes reduced from 4 to 2 after blast (got %d)" % shape_cnt)

	# Second blast finishes wall_tough
	var res2 := sys.apply_blast(Vector3(2.5, 0.5, 0), 3.0, 80.0)
	_assert(res2["destroyed"].size() == 1 and sys.is_destroyed(wall_tough.block_id),
		"Second blast destroys wounded tough wall")
	_assert(is_equal_approx(sys.get_destruction_ratio(), 1.0), "Destruction ratio reaches 1.0")

	root.free()


func _test_destruction_four_pillar_collapse_and_reset() -> void:
	_section("BlockDestructionSystem — 4-Pillar Tower Collapse BFS & Repeatable Reset")

	var root := Node3D.new()
	root.name = "TowerRoot"
	add_child(root)

	var blocks: Array = []
	# Indestructible plaza floor (top surface at Y=0)
	var plaza := _make_box("plaza", Vector3(20, 1, 20), Vector3(0, -0.5, 0),
		PackedStringArray(["indestructible", "anchor"]), "concrete")
	blocks.append(plaza)

	# Grounded bystander block beside the tower (must stay standing!)
	var bystander := _make_box("bystander", Vector3(1, 1, 1), Vector3(6, 0.5, 0),
		PackedStringArray(["destructible"]), "wood", {"hp": 50.0})
	blocks.append(bystander)

	# 4 corner pillars standing on Y=0..3 (centers at Y=1.5, corners at (+-2, +-2))
	var pillars: Array[Block] = []
	var corners := [Vector2(-2, -2), Vector2(2, -2), Vector2(-2, 2), Vector2(2, 2)]
	for ci in range(corners.size()):
		var c: Vector2 = corners[ci]
		var p := _make_box("pillar_%d" % ci, Vector3(1, 3, 1), Vector3(c.x, 1.5, c.y),
			PackedStringArray(["destructible", "support"]), "stone", {"hp": 50.0})
		pillars.append(p)
		blocks.append(p)

	# Roof slab resting on top of the 4 pillars (Y=3..4, 5x1x5) sliced into voxels!
	var roof_raw := _make_box("tower_roof", Vector3(5, 1, 5), Vector3(0, 3.5, 0),
		PackedStringArray(["destructible"]), "wood", {"hp": 50.0})
	var roof_cells := BlockVoxelSlicer.slice_blocks([roof_raw], 1.7, 27)
	_assert(roof_cells.size() == 9, "5x1x5 roof sliced into 3x1x3 = 9 cells (got %d)" % roof_cells.size())
	blocks.append_array(roof_cells)

	# Rooftop crate resting on the roof slab (Y=4..5)
	var crate := _make_box("roof_crate", Vector3(1, 1, 1), Vector3(0, 4.5, 0),
		PackedStringArray(["destructible"]), "wood_light", {"hp": 25.0})
	blocks.append(crate)

	for b in blocks:
		BlockBuilder.build(b, root)

	await get_tree().process_frame

	BlockMeshMerger.merge(root, blocks, true)
	BlockCollisionMerger.merge(root, blocks)

	var merged_body: StaticBody3D = null
	for c in root.get_children():
		if c is StaticBody3D and c.has_meta(BlockCollisionMerger.META_MERGED):
			merged_body = c
			break
	var initial_shapes := PhysicsServer3D.body_get_shape_count(merged_body.get_rid()) if merged_body else 0

	var sys := BlockDestructionSystem.new()
	sys.setup(root, blocks, {"ground_y": 0.0, "max_collapse_depth": 64, "use_structural_fea": false})

	# Blow out first 3 pillars individually (small radius 1.2 so roof isn't directly blasted)
	for pi in range(3):
		var r := sys.apply_blast(pillars[pi].position, 1.2, 100.0)
		_assert(r["collapsed"].is_empty(),
			"Destroying pillar %d leaves roof supported by remaining pillar(s)" % pi)

	_assert(not sys.is_destroyed(crate.block_id), "Rooftop crate still standing on 1 remaining pillar")

	# Blow out the 4th and final pillar -> entire 9-cell roof + rooftop crate MUST collapse!
	var final_blast := sys.apply_blast(pillars[3].position, 1.2, 100.0)
	_assert(final_blast["destroyed"].size() == 1, "Final blast directly destroyed 4th pillar")
	_assert(final_blast["collapsed"].size() == 10,
		"Structural BFS collapsed all 9 roof cells + 1 crate (got %d)" % final_blast["collapsed"].size())
	_assert(sys.is_destroyed(crate.block_id), "Rooftop crate marked destroyed via collapse")
	_assert(not sys.is_destroyed(bystander.block_id), "Grounded bystander block stayed standing")

	# Verify entry format of collapsed dicts
	var col0: Dictionary = final_blast["collapsed"][0]
	_assert(bool(col0["is_collapsed"]) and col0.has("center") and col0.has("size") and col0.has("color") and col0.has("material"),
		"Collapsed entry carries {id, center, size, color, material, tags, is_collapsed}")

	# Verify collision shapes dropped by 14 (4 pillars + 9 roof + 1 crate)
	var post_shapes := PhysicsServer3D.body_get_shape_count(merged_body.get_rid())
	_assert(post_shapes == initial_shapes - 14,
		"Collision shapes reduced from %d to %d (got %d)" % [initial_shapes, initial_shapes - 14, post_shapes])

	# Full reset_all() and verify complete repeatability!
	sys.reset_all()
	_assert(sys.get_stats()["destroyed_count"] == 0 and is_equal_approx(sys.get_destruction_ratio(), 0.0),
		"reset_all restores destroyed_count=0 and ratio=0.0")
	_assert(not sys.is_destroyed(pillars[0].block_id) and not sys.is_destroyed(crate.block_id),
		"reset_all clears destroyed flags")
	var restored_shapes := PhysicsServer3D.body_get_shape_count(merged_body.get_rid())
	_assert(restored_shapes == initial_shapes,
		"reset_all restored all %d merged collision shapes (got %d)" % [initial_shapes, restored_shapes])

	# Repeatability check: knocking out all 4 pillars a SECOND time collapses the tower again!
	for pi in range(3):
		sys.apply_blast(pillars[pi].position, 1.2, 100.0)
	var repeat_blast := sys.apply_blast(pillars[3].position, 1.2, 100.0)
	_assert(repeat_blast["collapsed"].size() == 10,
		"Post-reset repeat collapse works identically (collapsed=%d)" % repeat_blast["collapsed"].size())

	root.free()


func _test_destruction_explosive_chains_and_registry_overload() -> void:
	_section("BlockDestructionSystem — Explosive Chain Triggers & Spec §3.3 Registry Overload")

	var root := Node3D.new()
	root.name = "ChainRoot"
	add_child(root)

	var reg := BlockRegistry.new()
	add_child(reg)

	var barrel_a := _make_box("nitro_a", Vector3(0.8, 1.2, 0.8), Vector3(0, 0.6, 0),
		PackedStringArray(["destructible", "explosive"]), "power_red",
		{"hp": 15.0, "explosion_radius": 5.5, "explosion_damage": 130.0})
	var barrel_b := _make_box("nitro_b", Vector3(0.8, 1.2, 0.8), Vector3(4.5, 0.6, 0),
		PackedStringArray(["destructible", "explosive"]), "power_red",
		{"hp": 15.0, "explosion_radius": 6.0, "explosion_damage": 140.0})
	var crate_far := _make_box("crate_far", Vector3(1, 1, 1), Vector3(8.0, 0.5, 0),
		PackedStringArray(["destructible"]), "wood_light", {"hp": 25.0})

	for b in [barrel_a, barrel_b, crate_far]:
		reg.register(b)
		BlockBuilder.build(b, root)

	await get_tree().process_frame

	BlockMeshMerger.merge(root, [barrel_a, barrel_b, crate_far], true)
	BlockCollisionMerger.merge(root, [barrel_a, barrel_b, crate_far])

	# Use Spec §3.3 setup(registry, world_root, ground_y) + explode()
	var sys := BlockDestructionSystem.new()
	sys.setup(reg, root, 0.0)

	var exp1 := sys.explode(Vector3(0, 0.6, 0), 2.5, 25.0, 100.0)
	_assert(exp1["destroyed"].size() == 1 and exp1["destroyed"][0] == barrel_a,
		"explode() returns Array[Block] with destroyed barrel_a")
	_assert(exp1["chains"].size() == 1 and exp1["chains"][0] == barrel_a,
		"explode() detects barrel_a in chains")
	_assert(exp1["chain_triggers"].size() == 1 and absf(float(exp1["chain_triggers"][0]["explosion_radius"]) - 5.5) < 0.01,
		"chain_triggers carries explosion_radius=5.5 and explosion_damage=130.0")
	_assert(reg.get_block(barrel_a.block_id) == null,
		"Destroyed block unregistered from BlockRegistry")

	# Detonate the chained barrel_a -> reaches barrel_b at 4.5m!
	var trig_a: Dictionary = exp1["chain_triggers"][0]
	var chain_res := sys.apply_blast(trig_a["center"], float(trig_a["explosion_radius"]), float(trig_a["explosion_damage"]))
	_assert(chain_res["chain_triggers"].size() == 1 and chain_res["chain_triggers"][0]["id"] == barrel_b.block_id,
		"Secondary chain blast triggers barrel_b!")

	# Detonate barrel_b -> reaches crate_far at 3.5m away!
	var trig_b: Dictionary = chain_res["chain_triggers"][0]
	var chain_res2 := sys.apply_blast(trig_b["center"], float(trig_b["explosion_radius"]), float(trig_b["explosion_damage"]))
	_assert(sys.is_destroyed(crate_far.block_id), "Cascade blast from barrel_b destroys crate_far")
	_assert(is_equal_approx(chain_res2["destroyed_ratio"], 1.0), "Full cascade reaches 100% destruction")

	# reset_all re-registers everything back into BlockRegistry!
	sys.reset_all()
	_assert(reg.get_block(barrel_a.block_id) != null and reg.get_block(crate_far.block_id) != null,
		"reset_all re-registers destroyed blocks into BlockRegistry")

	root.free()
	reg.free()


## The destruction system looks the world up once: the merged meshes' index and
## which merged body holds each block's collision shape. These check that the lookup
## is reused, that it notices a world rebuilt under it, and that it can be refreshed.
func _test_destruction_world_cache() -> void:
	_section("BlockDestructionSystem — World Lookup Is Cached, Checked And Refreshable")

	var root := Node3D.new()
	root.name = "CacheRoot"
	add_child(root)

	var floor_b := _make_box("cache_floor", Vector3(30, 1, 30), Vector3(0, -0.5, 0),
		PackedStringArray(["indestructible"]), "concrete")
	var blocks: Array = [floor_b]
	var crates: Array[Block] = []
	for i in range(6):
		var c := _make_box("cache_crate_%d" % i, Vector3(1, 1, 1), Vector3(float(i) * 4.0 - 10.0, 0.5, 0),
			PackedStringArray(["destructible"]), "wood", {"hp": 20.0})
		crates.append(c)
		blocks.append(c)
	for b in blocks:
		BlockBuilder.build(b, root)
	await get_tree().process_frame
	BlockMeshMerger.merge(root, blocks, true)
	BlockCollisionMerger.merge(root, blocks)

	var sys := BlockDestructionSystem.new()
	sys.setup(root, blocks, {"ground_y": 0.0, "use_structural_fea": false})

	var body: StaticBody3D = null
	for ch in root.get_children():
		if ch is StaticBody3D and ch.has_meta(BlockCollisionMerger.META_MERGED):
			body = ch
	_assert(body != null and PhysicsServer3D.body_get_shape_count(body.get_rid()) == 7,
		"One merged body holds all 7 shapes")
	_assert(sys._shape_bodies.size() == 7 and sys._shape_bodies.get(crates[0].block_id) == body,
		"setup() recorded which body holds each block's shape")

	sys.apply_blast(crates[0].position, 1.0, 100.0)
	_assert(sys.is_destroyed(crates[0].block_id), "Blast 1 destroys crate 0")
	_assert(PhysicsServer3D.body_get_shape_count(body.get_rid()) == 6, "...and its collision shape is gone")
	var cached: Array[Dictionary] = sys._mesh_indices
	_assert(cached.size() == 1, "The mesh index was collected on the first blast")

	sys.apply_blast(crates[1].position, 1.0, 100.0)
	_assert(is_same(sys._world_mesh_indices()[0], cached[0]), "Blast 2 reuses the same index")
	_assert(PhysicsServer3D.body_get_shape_count(body.get_rid()) == 5, "Blast 2 removes its shape through the body map")
	var idx: Dictionary = root.get_meta(BlockMeshMerger.META_DESTRUCT_INDEX)
	var mi: MeshInstance3D = (idx[crates[1].block_id] as Array)[0]["mesh"] as MeshInstance3D
	var buf: Dictionary = (mi.get_meta(BlockMeshMerger.META_DESTRUCT_BUFFERS) as Array)[0]
	_assert((buf["hidden_blocks"] as Dictionary).has(crates[1].block_id), "...and hides the block in its merged mesh")

	# The world is rebuilt under the system: the root is handed a different index.
	var rebuilt: Dictionary = idx.duplicate()
	root.set_meta(BlockMeshMerger.META_DESTRUCT_INDEX, rebuilt)
	_assert(is_same(sys._world_mesh_indices()[0], rebuilt), "A root handed a new index is noticed without a refresh")

	# A second merged root appears after setup(): found only once the cache is refreshed.
	var annex := Node3D.new()
	annex.name = "Annex"
	root.add_child(annex)
	var annex_block := _make_box("annex_brick", Vector3(1, 1, 1), Vector3(0, 0.5, 8), PackedStringArray(["destructible"]), "brick")
	var annex_block_2 := _make_box("annex_brick_2", Vector3(1, 1, 1), Vector3(1, 0.5, 8), PackedStringArray(["destructible"]), "brick")
	BlockBuilder.build(annex_block, annex)
	BlockBuilder.build(annex_block_2, annex)
	await get_tree().process_frame
	BlockMeshMerger.merge(annex, [annex_block, annex_block_2], true)
	_assert(sys._world_mesh_indices().size() == 1, "A merged root added after setup() is not seen...")
	sys.refresh_world_cache()
	_assert(sys._world_mesh_indices().size() == 2, "...until refresh_world_cache()")

	# The merged body is freed behind the system's back: the next blast must still land.
	body.free()
	sys.apply_blast(crates[2].position, 1.0, 100.0)
	_assert(sys.is_destroyed(crates[2].block_id), "A blast after the merged body was freed still destroys its block")
	_assert(sys._shape_bodies.is_empty(), "...and the stale body map was rebuilt from what is left (nothing)")

	sys.reset_all()
	_assert(not sys.is_destroyed(crates[0].block_id) and not sys.is_destroyed(crates[2].block_id),
		"reset_all restores the blocks")

	root.free()


# The scorch level a tracked mesh under `root` has on record for `block_id` (0 = none).
func _scorch_on_record(root: Node, block_id: String) -> float:
	var worst := 0.0
	var stack: Array = [root]
	while not stack.is_empty():
		var n: Node = stack.pop_back()
		if n is MeshInstance3D and n.has_meta(BlockMeshMerger.META_DESTRUCT_BUFFERS):
			for buf: Dictionary in (n.get_meta(BlockMeshMerger.META_DESTRUCT_BUFFERS) as Array):
				worst = maxf(worst, float((buf["scorch_levels"] as Dictionary).get(block_id, 0.0)))
		for c in n.get_children():
			stack.append(c)
	return worst


func _test_destruction_deferred_scorch() -> void:
	_section("BlockDestructionSystem — defer_scorch (char marks land a frame after the blast)")

	var root := Node3D.new()
	root.name = "DeferScorchRoot"
	add_child(root)
	var blocks: Array = []
	blocks.append(_make_box("ds_floor", Vector3(20, 1, 20), Vector3(0, -0.5, 0),
		PackedStringArray(["indestructible"]), "concrete"))
	blocks.append(_make_box("ds_near", Vector3(1, 1, 1), Vector3(0, 0.5, 0),
		PackedStringArray(["destructible"]), "concrete", {"hp": 40.0}))
	blocks.append(_make_box("ds_tough", Vector3(1, 1, 1), Vector3(2.5, 0.5, 0),
		PackedStringArray(["destructible"]), "concrete", {"hp": 400.0}))
	blocks.append(_make_box("ds_far", Vector3(1, 1, 1), Vector3(-2.5, 0.5, 0),
		PackedStringArray(["destructible"]), "concrete", {"hp": 400.0}))
	for b in blocks:
		BlockBuilder.build(b, root)
	await get_tree().process_frame
	BlockMeshMerger.merge(root, blocks, true)
	BlockCollisionMerger.merge(root, blocks)
	var near: Block = blocks[1]
	var tough: Block = blocks[2]
	var far: Block = blocks[3]

	var sys := BlockDestructionSystem.new()
	sys.setup(root, blocks, {"ground_y": 0.0, "defer_scorch": true})
	var res := sys.apply_blast(Vector3(0, 0.5, 0), 4.0, 90.0)
	_assert(sys.is_destroyed(near.block_id) and (res["destroyed"] as Array).size() == 1,
		"The blast still removes its block at once")
	_assert((res["scorched"] as Dictionary).has(tough.block_id) and (res["scorched"] as Dictionary).has(far.block_id),
		"...and still reports which blocks it charred")
	_assert(_scorch_on_record(root, tough.block_id) == 0.0 and sys.get_pending_scorch_count() == 2,
		"No char mark is painted in the blast's own call: two blocks wait (got %d)" % sys.get_pending_scorch_count())
	_assert(sys.apply_deferred_scorch() == 0 and sys.get_pending_scorch_count() == 2,
		"In the frame of the blast the marks stay waiting")

	# One of the two is destroyed before its mark is painted: it gets none.
	sys.apply_blast(far.position, 0.6, 5000.0)
	_assert(sys.is_destroyed(far.block_id), "A second blast destroys one of the waiting blocks")
	await get_tree().process_frame
	sys.poll_fracture_results()
	_assert(sys.get_pending_scorch_count() == 0, "A later frame's poll paints what was waiting")
	_assert(_scorch_on_record(root, tough.block_id) > 0.2,
		"The surviving block carries its char mark (%.2f)" % _scorch_on_record(root, tough.block_id))
	_assert(_scorch_on_record(root, far.block_id) == 0.0, "A block destroyed while it waited is not painted")

	# reset_all drops marks that are still waiting; force paints without waiting a frame.
	sys.reset_all()
	sys.apply_blast(Vector3(0, 0.5, 0), 4.0, 90.0)
	_assert(sys.get_pending_scorch_count() >= 1 and sys.apply_deferred_scorch(true) >= 1,
		"apply_deferred_scorch(true) paints in the same frame")
	sys.apply_blast(Vector3(0, 0.5, 0), 4.0, 10.0)
	sys.reset_all()
	_assert(sys.get_pending_scorch_count() == 0 and _scorch_on_record(root, tough.block_id) == 0.0,
		"reset_all clears marks that were waiting, and the ones already painted")

	# Off by default: the mark is there when apply_blast returns.
	var plain := BlockDestructionSystem.new()
	plain.setup(root, blocks, {"ground_y": 0.0})
	plain.apply_blast(Vector3(0, 0.5, 0), 4.0, 90.0)
	_assert(plain.get_pending_scorch_count() == 0 and _scorch_on_record(root, tough.block_id) > 0.2,
		"Without defer_scorch a blast paints its marks in the same call")
	plain.reset_all()
	root.queue_free()
	await get_tree().process_frame




func _test_destruction_scorch_budget() -> void:
	_section("BlockDestructionSystem — scorch_budget_usec (char marks spread over calls, a buffer at a time)")

	var root := Node3D.new()
	root.name = "ScorchBudgetRoot"
	add_child(root)
	var blocks: Array = []
	blocks.append(_make_box("sb_floor", Vector3(20, 1, 20), Vector3(0, -0.5, 0),
		PackedStringArray(["indestructible"]), "concrete"))
	blocks.append(_make_box("sb_near", Vector3(1, 1, 1), Vector3(0, 0.5, 0),
		PackedStringArray(["destructible"]), "concrete", {"hp": 40.0}))
	blocks.append(_make_box("sb_concrete", Vector3(1, 1, 1), Vector3(2.5, 0.5, 0),
		PackedStringArray(["destructible"]), "concrete", {"hp": 400.0}))
	blocks.append(_make_box("sb_wood", Vector3(1, 1, 1), Vector3(-2.5, 0.5, 0),
		PackedStringArray(["destructible"]), "wood", {"hp": 400.0}))
	blocks.append(_make_box("sb_brick", Vector3(1, 1, 1), Vector3(0, 0.5, 2.5),
		PackedStringArray(["destructible"]), "brick", {"hp": 400.0}))
	# A material with one block is left unmerged (nothing to merge it with): give wood and brick a second each.
	blocks.append(_make_box("sb_wood_2", Vector3(1, 1, 1), Vector3(-2.5, 0.5, 1.5),
		PackedStringArray(["destructible"]), "wood", {"hp": 400.0}))
	blocks.append(_make_box("sb_brick_2", Vector3(1, 1, 1), Vector3(1.5, 0.5, 2.5),
		PackedStringArray(["destructible"]), "brick", {"hp": 400.0}))
	for b in blocks:
		BlockBuilder.build(b, root)
	await get_tree().process_frame
	BlockMeshMerger.merge(root, blocks, true)
	BlockCollisionMerger.merge(root, blocks)
	var marked: Array = [blocks[2], blocks[3], blocks[4]]
	var marked_ids: Array = []
	for b: Block in marked:
		marked_ids.append(b.block_id)

	var groups: Array = BlockMeshMerger.group_blocks_by_buffer(marked_ids,
		BlockMeshMerger.collect_destruct_indices(root))
	_assert(groups.size() == 3, "Three materials are three surface buffers (got %d groups)" % groups.size())
	var any_read_back := false
	for g: Array in groups:
		any_read_back = any_read_back or bool(g[0])
	_assert(not any_read_back, "A tracked merge keeps its copies: no buffer needs a GPU read back")

	var sys := BlockDestructionSystem.new()
	sys.setup(root, blocks, {"ground_y": 0.0, "defer_scorch": true, "scorch_budget_usec": 1})
	sys.apply_blast(Vector3(0, 0.5, 0), 4.0, 90.0)
	var waiting: int = sys.get_pending_scorch_count()
	await get_tree().process_frame
	var first: int = sys.apply_deferred_scorch()
	_assert(first >= 1 and sys.get_pending_scorch_count() == waiting - first and sys.get_pending_scorch_count() > 0,
		"A 1 us budget paints one buffer's blocks and leaves the rest waiting (%d of %d)" % [first, waiting])
	var calls: int = 1
	while sys.get_pending_scorch_count() > 0 and calls < 20:
		sys.apply_deferred_scorch()
		calls += 1
	_assert(sys.get_pending_scorch_count() == 0 and calls >= 3,
		"Later calls paint the rest, a buffer at a time (%d calls)" % calls)
	for b: Block in marked:
		_assert(_scorch_on_record(root, b.block_id) > 0.2,
			"%s carries its char mark (%.2f)" % [b.block_name, _scorch_on_record(root, b.block_id)])

	# An explicit budget of 0 paints all of it in one call.
	sys.reset_all()
	sys.apply_blast(Vector3(0, 0.5, 0), 4.0, 90.0)
	await get_tree().process_frame
	var all_n: int = sys.get_pending_scorch_count()
	_assert(all_n >= 3 and sys.apply_deferred_scorch(false, 0) == all_n and sys.get_pending_scorch_count() == 0,
		"apply_deferred_scorch(false, 0) paints every waiting mark at once (%d)" % all_n)
	sys.reset_all()

	# Re-calling setup() without scorch_budget_usec resets the budget to 0 (no leak across setups).
	sys.setup(root, blocks, {"ground_y": 0.0, "defer_scorch": true})
	_assert(sys._scorch_budget_usec == 0, "Re-calling setup() without scorch_budget_usec resets budget to 0")
	sys.apply_blast(Vector3(0, 0.5, 0), 4.0, 90.0)
	await get_tree().process_frame
	var reset_n: int = sys.get_pending_scorch_count()
	_assert(reset_n >= 3 and sys.apply_deferred_scorch() == reset_n and sys.get_pending_scorch_count() == 0,
		"After setup() without scorch_budget_usec, apply_deferred_scorch() paints all marks in one call (%d)" % reset_n)
	sys.reset_all()
	root.queue_free()
	await get_tree().process_frame

	# Lazy buffers: group_blocks_by_buffer flags needs_readback, cheap runs before dear, and
	# at most one GPU read back happens per apply_deferred_scorch() call even with a huge budget.
	var lazy_root := Node3D.new()
	lazy_root.name = "ScorchBudgetLazyRoot"
	add_child(lazy_root)
	var b_lazy1 := _make_box("sbl_lazy1", Vector3(1, 1, 1), Vector3(1.0, 0.5, 0.0),
		PackedStringArray(["destructible"]), "concrete", {"hp": 400.0})
	var b_lazy2 := _make_box("sbl_lazy2", Vector3(1, 1, 1), Vector3(-1.0, 0.5, 0.0),
		PackedStringArray(["destructible"]), "wood", {"hp": 400.0})
	var b_eager := _make_box("sbl_eager", Vector3(1, 1, 1), Vector3(0.0, 0.5, 1.0),
		PackedStringArray(["destructible"]), "brick", {"hp": 400.0})
	# Put lazy blocks before eager in registration & blocks order so cheap-before-dear is exercised.
	var m_lazy1: MeshInstance3D = _quad_row_mesh(lazy_root, [b_lazy1.block_id, "sbl_p1a", "sbl_p1b"] as Array[String], true)
	var m_lazy2: MeshInstance3D = _quad_row_mesh(lazy_root, [b_lazy2.block_id, "sbl_p2a", "sbl_p2b"] as Array[String], true)
	var m_eager: MeshInstance3D = _quad_row_mesh(lazy_root, [b_eager.block_id, "sbl_pea", "sbl_peb"] as Array[String], false)
	var buf_l1: Dictionary = (m_lazy1.get_meta(BlockMeshMerger.META_DESTRUCT_BUFFERS) as Array)[0]
	var buf_l2: Dictionary = (m_lazy2.get_meta(BlockMeshMerger.META_DESTRUCT_BUFFERS) as Array)[0]
	var buf_e: Dictionary = (m_eager.get_meta(BlockMeshMerger.META_DESTRUCT_BUFFERS) as Array)[0]
	_assert(bool(buf_l1.get("lazy", false)) and bool(buf_l2.get("lazy", false)) and not bool(buf_e.get("lazy", false)),
		"Two surfaces start lazy and one starts eager")

	var lazy_groups: Array = BlockMeshMerger.group_blocks_by_buffer(
		[b_lazy1.block_id, b_lazy2.block_id, b_eager.block_id],
		BlockMeshMerger.collect_destruct_indices(lazy_root))
	_assert(lazy_groups.size() == 3
		and bool((lazy_groups[0] as Array)[0]) and bool((lazy_groups[1] as Array)[0])
		and not bool((lazy_groups[2] as Array)[0]),
		"group_blocks_by_buffer flags lazy surfaces needs_readback=true and eager false")

	var lazy_sys := BlockDestructionSystem.new()
	lazy_sys.setup(lazy_root, [b_lazy1, b_lazy2, b_eager], {
		"ground_y": 0.0,
		"use_structural_fea": false,
		"defer_scorch": true,
		"scorch_budget_usec": 1000000,
	})
	lazy_sys.apply_blast(Vector3(0, 0.5, 0), 3.0, 50.0)
	_assert(lazy_sys.get_pending_scorch_count() == 3, "All 3 blocks wait for deferred scorch")
	await get_tree().process_frame
	var lp1: int = lazy_sys.apply_deferred_scorch()
	var still_lazy_count: int = int(bool(buf_l1.get("lazy", false))) + int(bool(buf_l2.get("lazy", false)))
	_assert(lp1 == 2 and lazy_sys.get_pending_scorch_count() == 1,
		"Generous budget paints the eager buffer + exactly one lazy buffer on call 1 (got %d, %d pending)" % [lp1, lazy_sys.get_pending_scorch_count()])
	_assert(_scorch_on_record(lazy_root, b_eager.block_id) > 0.1,
		"Cheap eager surface paints before dear lazy surfaces even when listed last")
	_assert(still_lazy_count == 1,
		"Exactly one lazy surface stays unread (lazy=true) after call 1 (got %d still lazy)" % still_lazy_count)
	var first_lazy_painted: bool = not bool(buf_l1.get("lazy", false)) and _scorch_on_record(lazy_root, b_lazy1.block_id) > 0.1 \
		and bool(buf_l2.get("lazy", false)) and _scorch_on_record(lazy_root, b_lazy2.block_id) == 0.0
	var second_lazy_painted: bool = not bool(buf_l2.get("lazy", false)) and _scorch_on_record(lazy_root, b_lazy2.block_id) > 0.1 \
		and bool(buf_l1.get("lazy", false)) and _scorch_on_record(lazy_root, b_lazy1.block_id) == 0.0
	_assert(first_lazy_painted or second_lazy_painted,
		"One lazy block is painted and read back while the other remains lazy and unpainted")
	var lp2: int = lazy_sys.apply_deferred_scorch()
	_assert(lp2 == 1 and lazy_sys.get_pending_scorch_count() == 0,
		"Call 2 paints the second lazy surface (got %d, %d pending)" % [lp2, lazy_sys.get_pending_scorch_count()])
	_assert(not bool(buf_l1.get("lazy", false)) and not bool(buf_l2.get("lazy", false))
		and _scorch_on_record(lazy_root, b_lazy1.block_id) > 0.1 and _scorch_on_record(lazy_root, b_lazy2.block_id) > 0.1,
		"After call 2 both lazy surfaces are read back and carry their char marks")
	lazy_root.queue_free()
	await get_tree().process_frame

	# Multi-buffer blocks sharing an eager primary buffer with an eager-only block + distinct
	# lazy secondary buffers: eager-only stays cheap, distinct secondary lazy buffers stay
	# separate (1 read back per call), invalid/untracked spans are ignored, and unpaintable
	# blocks are omitted without burning a turn or overwriting last_batch_profile.
	var mb_root := Node3D.new()
	mb_root.name = "ScorchBudgetMultiBufRoot"
	add_child(mb_root)
	var b_unmerged := _make_box("sbm_unmerged", Vector3(1, 1, 1), Vector3(0.0, 0.5, -2.0),
		PackedStringArray(["destructible"]), "concrete", {"hp": 400.0})
	var b_e_only := _make_box("sbm_e_only", Vector3(1, 1, 1), Vector3(0.0, 0.5, 1.0),
		PackedStringArray(["destructible"]), "concrete", {"hp": 400.0})
	var b_m1 := _make_box("sbm_m1", Vector3(1, 1, 1), Vector3(1.0, 0.5, 0.0),
		PackedStringArray(["destructible"]), "wood", {"hp": 400.0})
	var b_m2 := _make_box("sbm_m2", Vector3(1, 1, 1), Vector3(-1.0, 0.5, 0.0),
		PackedStringArray(["destructible"]), "brick", {"hp": 400.0})
	var m_shared_eager: MeshInstance3D = _quad_row_mesh(mb_root,
		[b_e_only.block_id, b_m1.block_id, b_m2.block_id] as Array[String], false)
	var m_sec_lazy1: MeshInstance3D = _quad_row_mesh(mb_root,
		[b_m1.block_id, "sbm_p1a", "sbm_p1b"] as Array[String], true)
	var m_sec_lazy2: MeshInstance3D = _quad_row_mesh(mb_root,
		[b_m2.block_id, "sbm_p2a", "sbm_p2b"] as Array[String], true)
	var sec_buf1: Dictionary = (m_sec_lazy1.get_meta(BlockMeshMerger.META_DESTRUCT_BUFFERS) as Array)[0]
	var sec_buf2: Dictionary = (m_sec_lazy2.get_meta(BlockMeshMerger.META_DESTRUCT_BUFFERS) as Array)[0]

	# Prepend a decoy untracked span (no META_DESTRUCT_BUFFERS) and out-of-range surface span
	# ahead of b_e_only's real span to ensure group_blocks_by_buffer validates spans like _batch_work_for.
	var decoy_mi := MeshInstance3D.new()
	mb_root.add_child(decoy_mi)
	var mb_idx: Dictionary = mb_root.get_meta(BlockMeshMerger.META_DESTRUCT_INDEX)
	(mb_idx[b_e_only.block_id] as Array).push_front({"mesh": m_shared_eager, "surface": 99, "v_start": 0, "v_count": 4})
	(mb_idx[b_e_only.block_id] as Array).push_front({"mesh": decoy_mi, "surface": 0, "v_start": 0, "v_count": 4})

	var mb_groups: Array = BlockMeshMerger.group_blocks_by_buffer(
		[b_unmerged.block_id, b_m1.block_id, b_e_only.block_id, b_m2.block_id],
		BlockMeshMerger.collect_destruct_indices(mb_root))
	_assert(mb_groups.size() == 3,
		"Multi-buffer grouping yields 3 real groups and omits unmerged block (got %d)" % mb_groups.size())
	var cheap_ids: Array = []
	var dear_groups: Array = []
	for g: Array in mb_groups:
		if bool(g[0]):
			dear_groups.append(g[1])
		else:
			cheap_ids.append_array(g[1] as Array)
	_assert(cheap_ids == [b_e_only.block_id],
		"Eager-only block stays cheap and is not poisoned by multi-buffer peers (got %s)" % str(cheap_ids))
	_assert(dear_groups.size() == 2,
		"Multi-buffer blocks with distinct secondary lazy buffers land in separate dear groups (got %d)" % dear_groups.size())

	var mb_sys := BlockDestructionSystem.new()
	mb_sys.setup(mb_root, [b_unmerged, b_m1, b_m2, b_e_only], {
		"ground_y": 0.0,
		"use_structural_fea": false,
		"defer_scorch": true,
		"scorch_budget_usec": 1000000,
	})
	mb_sys.apply_blast(Vector3(0, 0.5, 0), 3.0, 50.0)
	await get_tree().process_frame
	var mb_p1: int = mb_sys.apply_deferred_scorch()
	var sec_still_lazy: int = int(bool(sec_buf1.get("lazy", false))) + int(bool(sec_buf2.get("lazy", false)))
	_assert(mb_p1 == 2 and mb_sys.get_pending_scorch_count() == 1,
		"Call 1 paints eager-only + one secondary-lazy block and drops unmerged (got %d, %d pending)" % [mb_p1, mb_sys.get_pending_scorch_count()])
	_assert(_scorch_on_record(mb_root, b_e_only.block_id) > 0.1,
		"Eager-only block is painted on call 1")
	_assert(sec_still_lazy == 1,
		"Distinct secondary lazy buffers do not bundle: one remains lazy after call 1 (got %d)" % sec_still_lazy)
	var mb_p2: int = mb_sys.apply_deferred_scorch()
	_assert(mb_p2 == 1 and mb_sys.get_pending_scorch_count() == 0,
		"Call 2 paints the second secondary-lazy block (got %d, %d pending)" % [mb_p2, mb_sys.get_pending_scorch_count()])
	_assert(not bool(sec_buf1.get("lazy", false)) and not bool(sec_buf2.get("lazy", false))
		and (sec_buf1["scorch_levels"] as Dictionary).has(b_m1.block_id)
		and (sec_buf2["scorch_levels"] as Dictionary).has(b_m2.block_id),
		"Both secondary lazy buffers are read back and scorched after call 2")

	# Unpaintable-only queue and empty-indices world skip apply_batch_updates (profile untouched).
	var sentinel_prof := {"sentinel": 42}
	BlockMeshMerger.last_batch_profile = sentinel_prof
	mb_sys.apply_blast(b_unmerged.position, 0.4, 50.0)
	await get_tree().process_frame
	_assert(mb_sys.get_pending_scorch_count() == 1 and mb_sys.apply_deferred_scorch() == 0
		and mb_sys.get_pending_scorch_count() == 0 and is_same(BlockMeshMerger.last_batch_profile, sentinel_prof),
		"Unpaintable-only deferred scorch clears queue without calling apply_batch_updates")

	var empty_root := Node3D.new()
	empty_root.name = "ScorchBudgetEmptyRoot"
	add_child(empty_root)
	var empty_b := _make_box("sbe_only", Vector3(1, 1, 1), Vector3(0, 0.5, 0),
		PackedStringArray(["destructible"]), "concrete", {"hp": 400.0})
	var empty_sys := BlockDestructionSystem.new()
	empty_sys.setup(empty_root, [empty_b], {"ground_y": 0.0, "use_structural_fea": false, "defer_scorch": true})
	empty_sys.apply_blast(Vector3(0, 0.5, 0), 2.0, 50.0)
	await get_tree().process_frame
	_assert(empty_sys.get_pending_scorch_count() == 1 and empty_sys.apply_deferred_scorch() == 0
		and empty_sys.get_pending_scorch_count() == 0 and is_same(BlockMeshMerger.last_batch_profile, sentinel_prof),
		"World with no merged indices clears deferred scorch without calling apply_batch_updates")

	BlockMeshMerger.last_batch_profile = {}
	mb_root.queue_free()
	empty_root.queue_free()
	await get_tree().process_frame


func _test_destruction_hp_by_thickness() -> void:
	_section("BlockDestructionSystem — hp_by_thickness, material_hp and edge_damage")

	# How thick a block is to a blast.
	var post_t: float = BlockDestructionSystem.structural_thickness(Vector3(0.25, 3.0, 0.25))
	var rail_t: float = BlockDestructionSystem.structural_thickness(Vector3(0.12, 0.12, 2.0))
	var plank_t: float = BlockDestructionSystem.structural_thickness(Vector3(0.12, 0.4, 2.0))
	var slab_t: float = BlockDestructionSystem.structural_thickness(Vector3(10.0, 0.4, 10.0))
	_assert(is_equal_approx(post_t, 0.25), "A square post is as thick as it is wide (%.3f)" % post_t)
	_assert(is_equal_approx(BlockDestructionSystem.structural_thickness(Vector3(3.0, 0.25, 0.25)), post_t),
		"Thickness does not depend on which way the block lies")
	_assert(plank_t > rail_t and plank_t < 0.4, "A plank is thicker than a rail as thin, thinner than its width (%.3f)" % plank_t)
	_assert(slab_t > 0.4 and slab_t < 2.0, "A wide slab is far thinner than a pillar its width (%.3f)" % slab_t)

	var root := Node3D.new()
	root.name = "ThicknessRoot"
	add_child(root)
	var blocks: Array = []
	blocks.append(_make_box("th_floor", Vector3(30, 1, 30), Vector3(0, -0.5, 0),
		PackedStringArray(["indestructible"]), "concrete"))
	blocks.append(_make_box("th_rail", Vector3(0.05, 1, 0.05), Vector3(0, 0.5, 0),
		PackedStringArray(["destructible"]), "wood"))
	blocks.append(_make_box("th_post", Vector3(0.25, 1, 0.25), Vector3(1, 0.5, 0),
		PackedStringArray(["destructible"]), "wood"))
	blocks.append(_make_box("th_pillar", Vector3(2, 2, 2), Vector3(3.5, 1, 0),
		PackedStringArray(["destructible"]), "wood"))
	blocks.append(_make_box("th_marked", Vector3(2, 2, 2), Vector3(-3.5, 1, 0),
		PackedStringArray(["destructible"]), "wood", {"hp": 80.0}))
	for b in blocks:
		BlockBuilder.build(b, root)
	await get_tree().process_frame
	BlockMeshMerger.merge(root, blocks, true)
	BlockCollisionMerger.merge(root, blocks)
	var rail: Block = blocks[1]
	var post: Block = blocks[2]
	var pillar: Block = blocks[3]
	var marked: Block = blocks[4]

	# Off (the default): every wood block has wood's HP.
	var sys := BlockDestructionSystem.new()
	sys.setup(root, blocks, {"ground_y": 0.0})
	_assert(sys.get_block_hp(rail.block_id) == 35.0 and sys.get_block_hp(pillar.block_id) == 35.0,
		"Without hp_by_thickness a rail and a pillar of wood have the same HP")

	# On: HP follows thickness; a written params.hp is left alone.
	sys.setup(root, blocks, {"ground_y": 0.0, "hp_by_thickness": true})
	_assert(is_equal_approx(sys.get_block_hp(post.block_id), 35.0),
		"A block as thick as thickness_ref has its material's HP (%.1f)" % sys.get_block_hp(post.block_id))
	_assert(is_equal_approx(sys.get_block_hp(rail.block_id), 7.0),
		"A rail a fifth as thick has a fifth of it (%.1f)" % sys.get_block_hp(rail.block_id))
	_assert(is_equal_approx(sys.get_block_hp(pillar.block_id), 280.0),
		"A pillar eight times as thick has eight times it (%.1f)" % sys.get_block_hp(pillar.block_id))
	_assert(sys.get_block_hp(marked.block_id) == 80.0, "A block's own params.hp is taken as written")
	var entry: Dictionary = sys.get_block_entry(pillar.block_id)
	_assert(is_equal_approx(float(entry.get("thickness", 0.0)), 2.0) and is_equal_approx(float(entry.get("max_hp", 0.0)), 280.0),
		"A block's entry reports its thickness and its full HP")

	# One blast takes the thin things and only wounds the thick one, which takes three more.
	var res := sys.apply_blast(Vector3(0.5, 0.5, 0), 4.0, 100.0)
	_assert(sys.is_destroyed(rail.block_id) and sys.is_destroyed(post.block_id) and (res["destroyed"] as Array).size() == 2,
		"A blast destroys the rail and the post beside it")
	_assert(not sys.is_destroyed(pillar.block_id) and pillar.block_id in res["damaged"]
		and is_equal_approx(sys.get_block_hp(pillar.block_id), 215.0),
		"The pillar two metres off is wounded, not destroyed (hp=%.1f)" % sys.get_block_hp(pillar.block_id))
	var more: int = 0
	while not sys.is_destroyed(pillar.block_id) and more < 10:
		sys.apply_blast(pillar.position, 2.0, 100.0)
		more += 1
	_assert(more == 3, "It takes three more direct blasts to bring the pillar down (took %d)" % more)

	# reset_all gives every block its thickness HP back.
	sys.reset_all()
	_assert(is_equal_approx(sys.get_block_hp(pillar.block_id), 280.0) and is_equal_approx(sys.get_block_hp(rail.block_id), 7.0),
		"reset_all restores HP by thickness")

	# thickness_ref and the game's own material table.
	sys.setup(root, blocks, {"ground_y": 0.0, "hp_by_thickness": true, "thickness_ref": 0.5, "material_hp": {"wood": 100.0}})
	_assert(is_equal_approx(sys.get_block_hp(pillar.block_id), 400.0) and is_equal_approx(sys.get_block_hp(post.block_id), 50.0),
		"material_hp and thickness_ref set the scale (pillar %.1f, post %.1f)" % [
			sys.get_block_hp(pillar.block_id), sys.get_block_hp(post.block_id)])

	# edge_damage: what is left of a blast at its rim. The marked block's face is 3 m from
	# the blast, three quarters of the way out.
	sys.setup(root, blocks, {"ground_y": 0.0})
	sys.apply_blast(Vector3(0.5, 0.5, 0), 4.0, 40.0)
	var hp_default: float = sys.get_block_hp(marked.block_id)
	sys.setup(root, blocks, {"ground_y": 0.0, "edge_damage": 0.0})
	sys.apply_blast(Vector3(0.5, 0.5, 0), 4.0, 40.0)
	var hp_sharp: float = sys.get_block_hp(marked.block_id)
	_assert(is_equal_approx(hp_default, 80.0 - 40.0 * (1.0 - 0.75 * 0.7)),
		"By default 30%% of a blast reaches its rim (hp=%.2f)" % hp_default)
	_assert(is_equal_approx(hp_sharp, 80.0 - 40.0 * 0.25),
		"edge_damage 0 fades a blast to nothing at its rim (hp=%.2f)" % hp_sharp)

	root.free()


func _test_dynamic_chunk_blast_kick() -> void:
	_section("BlockDynamicChunk — a blast shoves a loose piece by its mass")

	var com := Vector3(3.0, 1.0, 0.0)
	var cfg := {"blast_origin": Vector3.ZERO, "blast_force": 15.0, "blast_reach": 12.0}
	_assert(BlockDynamicChunk.blast_kick(com, 2.0, {}) == Vector3.ZERO, "No force, no shove")
	_assert(BlockDynamicChunk.blast_kick(com, 2.0, {"blast_force": 15.0}) == Vector3.ZERO, "No origin, no shove")
	var light: Vector3 = BlockDynamicChunk.blast_kick(com, 2.0, cfg)
	var heavy: Vector3 = BlockDynamicChunk.blast_kick(com, 30.0, cfg)
	_assert(light.x > 0.0 and light.y > 0.0, "The shove is away from the blast and a little up")
	_assert(is_equal_approx(light.length() / heavy.length(), 15.0),
		"A piece fifteen times as heavy is shoved a fifteenth as fast (%.2f against %.2f m/s)" % [light.length(), heavy.length()])
	_assert(BlockDynamicChunk.blast_kick(com, 0.01, cfg).length() <= BlockDynamicChunk.MAX_BLAST_KICK + 0.001,
		"However light the piece, the shove is capped")
	_assert(BlockDynamicChunk.blast_kick(Vector3(20.0, 0.0, 0.0), 2.0, cfg) == Vector3.ZERO, "Nothing past the blast's reach")
	_assert(BlockDynamicChunk.blast_kick(Vector3(9.0, 1.0, 0.0), 2.0, cfg).length() < light.length(),
		"The shove fades with distance")

	var island := {
		"blocks": [{"center": com, "size": Vector3(1.0, 0.2, 1.0), "color": Color(0.5, 0.4, 0.3), "material": "wood"}],
		"center_of_mass": com,
		"total_mass": 2.0,
		"pivot_point": com + Vector3.DOWN,
		"tip_axis": Vector3.RIGHT,
	}
	var plain: BlockDynamicChunk = BlockDynamicChunk.create_from_island(island)
	var shoved: BlockDynamicChunk = BlockDynamicChunk.create_from_island(island, cfg)
	_assert((shoved.linear_velocity - plain.linear_velocity).is_equal_approx(light),
		"create_from_island adds the shove to the piece it builds")
	plain.free()
	shoved.free()
