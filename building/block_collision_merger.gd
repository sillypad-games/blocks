class_name BlockCollisionMerger
extends RefCounted
## The physics twin of BlockMeshMerger. Contract: addons/blocks/CLAUDE.md
## § "Collision Merger Contract".
##
## N blocks each carry StaticBody3D + CollisionShape3D (+ a Node3D root).
## Godot's main thread pays per NODE every frame — measured on the FrogMog hub
## as a 68 ms floor with the whole world hidden, from 133k physics nodes for
## 8.9k meshes. This collapses every eligible body under a root into ONE
## StaticBody3D per (layer, mask, stair_walkable) group, with each block's
## shape added through PhysicsServer3D.body_add_shape — shapes WITHOUT nodes.
## Physics is unchanged: same shapes, same world transforms, same layers.
##
## Runs at load time (WorldCacheLoader), never in the Design Studio.

const META_MERGED := "merged_collision"
const META_SHAPE_IDS := "shape_block_ids"
const META_SHAPE_SURFACES := "shape_surfaces"
const META_SHAPE_PLACEMENTS := "shape_placements"
const META_SHAPE_CONTAINERS := "shape_containers"
const STAIR_GROUP := "stair_walkable"

## Result of merge(): counts for the caller's report line.
class Result:
	var bodies_in: int = 0
	var bodies_out: int = 0
	var shapes: int = 0
	var skipped: int = 0
	var roots_pruned: int = 0


## Merge every eligible per-block body found under `root`.
##
## `blocks` may be empty — the walk finds bodies by structure. When given, it
## is used to resolve per-shape surface material (`audio_material` / `material_id`)
## and clear `block.node` when `prune_empty_roots` frees an empty block root.
## `prune_empty_roots`: when true, frees now-empty `Node3D` block roots whose
## absorbed StaticBody3D was their last child (skipping `cc_behavior_host`
## subtrees so animated behavior rigs keep their named part nodes).
## `chunk_cell`: above 0, each group is also cut into one body per cube of that many
## metres. For a world whose shapes get removed while it runs (destruction): the
## physics server re-files EVERY shape of a body when one of them goes, so one body
## holding a whole world makes each removal cost the world. Leave it 0 for a world
## that only stands there: fewer bodies is fewer nodes.
static func merge(root: Node3D, blocks: Array = [], skip_block_ids: Dictionary = {},
		prune_empty_roots: bool = false, chunk_cell: float = 0.0) -> Result:
	var res := Result.new()
	if root == null or not root.is_inside_tree():
		return res

	var block_by_id: Dictionary = {}
	for blk in blocks:
		if blk != null and "block_id" in blk:
			block_by_id[str(blk.block_id)] = blk

	# 1. Collect candidates: StaticBody3D whose parent carries block_id meta,
	#    whose only children are CollisionShape3D, and which is not skipped.
	var groups: Dictionary = {}   # key -> Array[StaticBody3D]
	var stack: Array = [root]
	while not stack.is_empty():
		var n: Node = stack.pop_back()
		for c in n.get_children():
			if c is StaticBody3D and _eligible(c, skip_block_ids):
				res.bodies_in += 1
				var key := _group_key(c)
				if chunk_cell > 0.0:
					var at: Vector3 = (c as StaticBody3D).global_position / chunk_cell
					key = "%s@%d_%d_%d" % [key, int(floorf(at.x)), int(floorf(at.y)), int(floorf(at.z))]
				if not groups.has(key):
					groups[key] = []
				groups[key].append(c)
			elif c is Area3D:
				continue          # triggers never merge; nothing under them does either
			else:
				stack.append(c)

	if res.bodies_in == 0:
		return res

	# 2. One merged body per group.
	for key in groups.keys():
		var members: Array = groups[key]
		if members.size() < 2:
			res.skipped += members.size()
			continue
		var first: StaticBody3D = members[0]
		var merged := StaticBody3D.new()
		merged.name = "MergedCollision_%s" % str(key).replace(",", "_").replace(" ", "").replace("@", "_at_").replace("-", "m")
		merged.collision_layer = first.collision_layer
		merged.collision_mask = first.collision_mask
		if first.is_in_group(STAIR_GROUP):
			merged.add_to_group(STAIR_GROUP, true)
		merged.set_meta(META_MERGED, true)
		# Anchor the merged body at the root's global transform so shape
		# transforms are root-relative — the least surprising frame for
		# anyone reading them back.
		root.add_child(merged)
		merged.global_transform = root.global_transform
		var inv := merged.global_transform.affine_inverse()
		var body_rid := merged.get_rid()

		var ids := PackedStringArray()
		var surfaces := PackedStringArray()
		var placements := PackedStringArray()
		var containers := PackedStringArray()
		for b in members:
			var parent_node: Node = b.get_parent()
			var block_id: String = str(parent_node.get_meta("block_id", ""))
			var surface: String = _resolve_surface(parent_node, block_id, block_by_id)
			var container_node: Node = _resolve_container_node(parent_node, root)
			var placement: String = _placement_id_of(container_node)
			var container_path: String = String(root.get_path_to(container_node)) if container_node != null else ""
			for sc in b.get_children():
				if not (sc is CollisionShape3D):
					continue
				var cs := sc as CollisionShape3D
				if cs.shape == null or cs.disabled:
					continue
				# World transform of the shape, re-expressed relative to the
				# merged body. Scale on the block root (rare) is baked in here.
				var rel: Transform3D = inv * cs.global_transform
				PhysicsServer3D.body_add_shape(body_rid, cs.shape.get_rid(), rel, false)
				ids.append(block_id)
				surfaces.append(surface)
				placements.append(placement)
				containers.append(container_path)
				# Retain only active added shapes so _held_shapes stays 1:1 with shape_idx.
				_retain(merged, cs.shape)
				res.shapes += 1
		merged.set_meta(META_SHAPE_IDS, ids)
		merged.set_meta(META_SHAPE_SURFACES, surfaces)
		merged.set_meta(META_SHAPE_PLACEMENTS, placements)
		merged.set_meta(META_SHAPE_CONTAINERS, containers)
		res.bodies_out += 1

		# 3. Free the per-block bodies (and optionally their now-empty block roots).
		for b in members:
			var parent_node: Node = b.get_parent()
			parent_node.remove_child(b)
			b.free()
			if prune_empty_roots and _can_prune_root(parent_node, root):
				var bid: String = str(parent_node.get_meta("block_id", ""))
				var blk = block_by_id.get(bid, null)
				if blk != null and "node" in blk and blk.node == parent_node:
					blk.node = null
				var grand: Node = parent_node.get_parent()
				if grand != null:
					grand.remove_child(parent_node)
				parent_node.free()
				res.roots_pruned += 1

	return res


## block_id for a raycast/shape-cast hit on a merged body, "" otherwise.
static func block_id_at(body: Object, shape_idx: int) -> String:
	return _meta_array_at(body, META_SHAPE_IDS, shape_idx)


## Surface material key (audio_material or material_id) for a hit shape, "" otherwise.
static func surface_at(body: Object, shape_idx: int) -> String:
	return _meta_array_at(body, META_SHAPE_SURFACES, shape_idx)


## Placement id for a hit shape on a merged body, "" otherwise.
static func placement_at(body: Object, shape_idx: int) -> String:
	return _meta_array_at(body, META_SHAPE_PLACEMENTS, shape_idx)


## Relative NodePath from the merge root to the hit shape's placement container, "" otherwise.
## Uniquely identifies the container even when placement IDs repeat across structures.
static func container_path_at(body: Object, shape_idx: int) -> String:
	return _meta_array_at(body, META_SHAPE_CONTAINERS, shape_idx)


static func _meta_array_at(body: Object, meta_key: String, shape_idx: int) -> String:
	if body == null or not (body is Node) or not (body as Node).has_meta(meta_key):
		return ""
	var arr: PackedStringArray = (body as Node).get_meta(meta_key)
	if shape_idx < 0 or shape_idx >= arr.size():
		return ""
	return arr[shape_idx]


## Remove every shape belonging to `block_id` from a merged body (runtime
## deletion — studio god-mode delete, deleted_children). Compacts all parallel
## shape arrays because PhysicsServer shape indices shift down on removal.
static func remove_block(body: StaticBody3D, block_id: String) -> int:
	return remove_shapes_of(body, {block_id: true})


## Batch variant of remove_block() for a Dictionary set of block_ids in one pass.
static func remove_shapes_of(body: StaticBody3D, ids_set: Dictionary) -> int:
	if body == null or ids_set.is_empty() or not body.has_meta(META_SHAPE_IDS):
		return 0
	var ids: PackedStringArray = body.get_meta(META_SHAPE_IDS)
	var has_surfaces: bool = body.has_meta(META_SHAPE_SURFACES)
	var surfaces: PackedStringArray = body.get_meta(META_SHAPE_SURFACES) if has_surfaces else PackedStringArray()
	var has_placements: bool = body.has_meta(META_SHAPE_PLACEMENTS)
	var placements: PackedStringArray = body.get_meta(META_SHAPE_PLACEMENTS) if has_placements else PackedStringArray()
	var has_containers: bool = body.has_meta(META_SHAPE_CONTAINERS)
	var containers: PackedStringArray = body.get_meta(META_SHAPE_CONTAINERS) if has_containers else PackedStringArray()
	var has_held: bool = body.has_meta("_held_shapes")
	var held: Array = body.get_meta("_held_shapes") if has_held else []
	var rid := body.get_rid()
	var removed := 0
	# Walk from the end so indices below stay valid as we remove.
	for i in range(ids.size() - 1, -1, -1):
		if ids_set.has(ids[i]):
			PhysicsServer3D.body_remove_shape(rid, i)
			ids.remove_at(i)
			if has_surfaces and i < surfaces.size():
				surfaces.remove_at(i)
			if has_placements and i < placements.size():
				placements.remove_at(i)
			if has_containers and i < containers.size():
				containers.remove_at(i)
			if has_held and i < held.size():
				held.remove_at(i)
			removed += 1
	if removed > 0:
		body.set_meta(META_SHAPE_IDS, ids)
		if has_surfaces:
			body.set_meta(META_SHAPE_SURFACES, surfaces)
		if has_placements:
			body.set_meta(META_SHAPE_PLACEMENTS, placements)
		if has_containers:
			body.set_meta(META_SHAPE_CONTAINERS, containers)
		if has_held:
			body.set_meta("_held_shapes", held)
	return removed


static func _resolve_surface(parent_node: Node, block_id: String, block_by_id: Dictionary) -> String:
	var blk = block_by_id.get(block_id, null)
	if blk != null:
		var am: String = str(blk.audio_material) if "audio_material" in blk else ""
		if not am.is_empty():
			return am
		var mat: String = str(blk.material_id) if "material_id" in blk else ""
		if not mat.is_empty():
			return mat
	var cc_am: String = str(parent_node.get_meta("cc_audio_material", ""))
	if not cc_am.is_empty():
		return cc_am
	return str(parent_node.get_meta("cc_material_id", ""))


static func _resolve_container_node(parent_node: Node, root: Node) -> Node:
	var cur: Node = parent_node
	while cur != null:
		if not _placement_id_of(cur).is_empty():
			return cur
		if cur == root:
			break
		cur = cur.get_parent()
	return null


static func _placement_id_of(node: Node) -> String:
	if node == null:
		return ""
	for k: String in ["assembly_placement_id", "cc_assembly_placement_id"]:
		if node.has_meta(k):
			var v: String = str(node.get_meta(k))
			if not v.is_empty():
				return v
	return ""


static func _can_prune_root(node: Node, root: Node) -> bool:
	if node == null or node == root or node.get_child_count() != 0 or node.get_script() != null:
		return false
	var cur: Node = node.get_parent()
	while cur != null:
		if cur.has_meta("cc_behavior_host"):
			return false
		if cur == root:
			break
		cur = cur.get_parent()
	return true


static func _eligible(body: StaticBody3D, skip: Dictionary) -> bool:
	var parent := body.get_parent()
	if parent == null or not parent.has_meta("block_id"):
		return false
	var bid: String = str(parent.get_meta("block_id"))
	if skip.has(bid):
		return false
	# Only plain bodies: every child must be a CollisionShape3D. A body with
	# extra children (a behaviour brain, an audio player) is somebody's
	# addressable object — leave it.
	if body.get_child_count() == 0:
		return false
	for c in body.get_children():
		if not (c is CollisionShape3D):
			return false
	# A body that is itself scripted is somebody's object too.
	if body.get_script() != null:
		return false
	return true


static func _group_key(body: StaticBody3D) -> String:
	return "%d,%d,%s" % [body.collision_layer, body.collision_mask,
		"stairs" if body.is_in_group(STAIR_GROUP) else "flat"]


## Godot frees a Shape3D when its last owner goes; the merged body owns the
## RID through the physics server but not the Resource. Park references in a
## meta array so they outlive the freed CollisionShape3D nodes.
static func _retain(merged: StaticBody3D, shape: Shape3D) -> void:
	var held: Array = merged.get_meta("_held_shapes", [])
	held.append(shape)
	merged.set_meta("_held_shapes", held)
