extends SceneTree
## Standalone zero-dependency smoke test for addons/blocks.
## Symlinks addons/blocks into res://addons/blocks inside this isolated project
## (or resolves it via project path) and exercises core Block creation,
## validation, registry, builder, mesh merger, and collision merger with ZERO
## FrogMog scripts present.

var _passed := 0
var _failed := 0


func _assert(cond: bool, msg: String) -> void:
	if cond:
		_passed += 1
	else:
		_failed += 1
		push_error("FAIL: %s" % msg)


func _init() -> void:
	call_deferred("_run")


func _run() -> void:
	# 1. Layer registration (game-agnostic default + custom layer)
	BlockBuilder.organic_mesh_dir = "res://assets/meshes/organic"
	BlockShapeGen.generate_all()
	_assert(BlockLayers.resolve("WORLD") == 1, "Default WORLD layer is 1")
	_assert(BlockLayers.resolve("PLATFORM") == 2, "Default PLATFORM layer is 2")
	BlockLayers.register({"CUSTOM_ROOM": 14})
	_assert(BlockLayers.resolve("CUSTOM_ROOM") == 14, "Registered custom layer resolves")

	# 2. Material registration (headless default + custom palette)
	BlockMaterials.register_materials({"palette": {"test_teal": Color(0.1, 0.7, 0.6)}})
	_assert(BlockMaterials.has_material("test_teal"), "Registered palette material exists")
	var mat := BlockMaterials.get_material("test_teal")
	_assert(mat != null, "get_material returns Material")

	# 3. Registry category buckets (including FURNISHING=6 and TREE_CAT=7) + O(1) clear
	var reg := BlockRegistry.new()
	root.add_child(reg)

	var b1 := Block.new()
	b1.block_name = "chair_01"
	b1.category = BlockCategories.FURNISHING
	b1.collision_shape = BlockCategories.SHAPE_BOX
	b1.collision_size = Vector3(1, 1, 1)
	b1.material_id = "test_teal"
	b1.position = Vector3(0, 0.5, 0)
	_assert(reg.register(b1), "Register FURNISHING block")
	_assert(reg.get_blocks_by_category(BlockCategories.FURNISHING).size() == 1,
		"FURNISHING category bucket populated")

	var b2 := Block.new()
	b2.block_name = "oak_01"
	b2.category = BlockCategories.TREE_CAT
	b2.collision_shape = BlockCategories.SHAPE_BOX
	b2.collision_size = Vector3(1, 2, 1)
	b2.material_id = "test_teal"
	b2.position = Vector3(1.0, 1.0, 0)
	_assert(reg.register(b2), "Register TREE_CAT block")
	_assert(reg.get_blocks_by_category(BlockCategories.TREE_CAT).size() == 1,
		"TREE_CAT category bucket populated")

	var hit_info := reg.get_block_at_position(Vector3(0, 0.5, 0), 2.0)
	_assert(hit_info.get("size", Vector3.ZERO) == Vector3(1, 1, 1),
		"get_block_at_position returns real collision_size")

	# 4. Build + MeshMerger + CollisionMerger (with surface/container meta & empty root pruning)
	var merge_root := Node3D.new()
	merge_root.name = "MergeRoot"
	root.add_child(merge_root)
	var struct_a := Node3D.new()
	struct_a.name = "StructA"
	merge_root.add_child(struct_a)
	var container := Node3D.new()
	container.name = "TestAsm"
	container.set_meta("assembly_placement_id", "place_test_01")
	struct_a.add_child(container)
	# V10 check: a container carrying ONLY runtime world_node_id must NOT be treated as a placement
	var runtime_only := Node3D.new()
	runtime_only.name = "RuntimeOnly"
	runtime_only.set_meta("world_node_id", "asm_runtime_99")
	merge_root.add_child(runtime_only)

	var b3 := Block.new()
	b3.block_name = "runtime_block"
	b3.category = BlockCategories.STRUCTURE
	b3.collision_shape = BlockCategories.SHAPE_BOX
	b3.collision_size = Vector3(1, 1, 1)
	b3.material_id = "test_teal"
	b3.position = Vector3(3.0, 0.5, 0)

	var n1 := BlockBuilder.build(b1, container)
	var n2 := BlockBuilder.build(b2, container)
	var n3 := BlockBuilder.build(b3, runtime_only)
	_assert(n1 != null and n2 != null and n3 != null, "BlockBuilder built all nodes")

	BlockMeshMerger.merge(container, [b1, b2])
	var cm := BlockCollisionMerger.merge(merge_root, [b1, b2, b3], {}, true)
	_assert(cm.bodies_in == 3 and cm.bodies_out == 1 and cm.shapes == 3,
		"BlockCollisionMerger collapsed 3 bodies into 1 (in=%d out=%d shapes=%d)" % [cm.bodies_in, cm.bodies_out, cm.shapes])
	_assert(cm.roots_pruned == 2, "Pruned the 2 empty block roots (pruned=%d)" % cm.roots_pruned)

	var merged_body: StaticBody3D = null
	for c in merge_root.get_children():
		if c is StaticBody3D and c.has_meta(BlockCollisionMerger.META_MERGED):
			merged_body = c
			break
	_assert(merged_body != null, "Merged StaticBody3D exists")
	if merged_body != null:
		var idx_b1 := -1
		var idx_b3 := -1
		for si in range(3):
			if BlockCollisionMerger.block_id_at(merged_body, si) == b1.block_id:
				idx_b1 = si
			elif BlockCollisionMerger.block_id_at(merged_body, si) == b3.block_id:
				idx_b3 = si
		_assert(idx_b1 >= 0 and idx_b3 >= 0, "All merged block IDs resolvable")
		_assert(BlockCollisionMerger.surface_at(merged_body, idx_b1) == "test_teal",
			"surface_at returns material_id")
		_assert(BlockCollisionMerger.placement_at(merged_body, idx_b1) == "place_test_01",
			"placement_at returns ancestor placement id")
		_assert(BlockCollisionMerger.container_path_at(merged_body, idx_b1) == "StructA/TestAsm",
			"container_path_at returns unique root-relative container path")
		_assert(BlockCollisionMerger.placement_at(merged_body, idx_b3) == "",
			"V10: placement_at ignores runtime world_node_id")
		_assert(BlockCollisionMerger.container_path_at(merged_body, idx_b3) == "",
			"V10: container_path_at empty when no placement container exists")
		var removed := BlockCollisionMerger.remove_block(merged_body, b1.block_id)
		_assert(removed == 1, "remove_block removed 1 shape")
		_assert(BlockCollisionMerger.surface_at(merged_body, 0) == "test_teal",
			"Remaining surface compacted")

	# 5. Registry O(1) clear
	reg.clear()
	_assert(reg.get_block_count() == 0, "Registry clear empties _blocks")
	_assert(reg.get_blocks_by_category(BlockCategories.FURNISHING).is_empty(),
		"Registry clear empties category buckets")

	# 6. Block.params + params.<key> override + has_tag()
	var pb := BlockFile.file_to_block({
		"type": "element",
		"name": "moving_pad",
		"tags": ["no_merge", "no_collision_merge"],
		"properties": {
			"category": "structure",
			"collision": {"shape": "box", "size": [2, 0.5, 2], "interaction": "walkable"},
			"params": {"speed": 4.0, "axis": "x"},
		},
	})
	_assert(pb.has_tag("no_merge") and pb.has_tag("no_collision_merge"), "Block.has_tag checks tags")
	_assert(float(pb.params.get("speed", 0.0)) == 4.0, "BlockFile parses properties.params")
	BlockFile.apply_overrides(pb, {"params.speed": 9.5, "params.axis": "z"})
	_assert(float(pb.params.get("speed", 0.0)) == 9.5 and str(pb.params.get("axis", "")) == "z",
		"BlockFile.apply_overrides updates params.<key>")

	# 7. BlockBehavior + BlockBehaviorRegistry + BlockBehaviorRuntime (zero game deps)
	var dyn_script := GDScript.new()
	dyn_script.source_code = """extends BlockBehavior
var attached := false
var torn_down := false
var found_barrel: Node3D = null
func _on_attach() -> void:
	attached = true
	found_barrel = find_part("barrel")
func teardown() -> void:
	torn_down = true
"""
	dyn_script.reload()
	BlockBehaviorRegistry.register("test_turret", dyn_script)
	_assert(BlockBehaviorRegistry.has_behavior("test_turret"), "BlockBehaviorRegistry registers custom script")
	var host := Node3D.new()
	host.name = "TurretHost"
	var barrel := Node3D.new()
	barrel.name = "barrel"
	host.add_child(barrel)
	host.set_meta("world_behavior", {"id": "test_turret", "params": {"rate": 3}})
	root.add_child(host)

	var rt := BlockBehaviorRuntime.new()
	rt.set_world_root(container)
	var attached_count := rt.attach_to_tree(host)
	_assert(attached_count == 1, "attach_to_tree attaches declared behavior")
	_assert(rt.attach_to_tree(host) == 0, "attach_to_tree is idempotent")
	var bhv: BlockBehavior = null
	for ch in host.get_children():
		if ch is BlockBehavior:
			bhv = ch
			break
	_assert(bhv != null and bool(bhv.get("attached")), "Behavior _on_attach ran")
	_assert(bhv != null and bhv.get("found_barrel") == barrel, "Behavior find_part resolved child Node3D")
	_assert(bhv != null and int(bhv.param("rate", 0)) == 3, "Behavior param() returned declared value")
	rt.detach(host)
	_assert(bhv != null and bool(bhv.get("torn_down")), "detach() called teardown()")
	BlockBehaviorRegistry.unregister("test_turret")
	host.free()

	merge_root.free()
	reg.free()

	print("[StandaloneBlocksTest] Passed: %d, Failed: %d" % [_passed, _failed])
	quit(0 if _failed == 0 else 1)
