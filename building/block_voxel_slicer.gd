class_name BlockVoxelSlicer
extends RefCounted
## Build-time utility that subdivides large destructible box blocks into
## brick-sized Block cells before BlockBuilder, BlockMeshMerger, and
## BlockCollisionMerger run.
##
## Preserves material, color tint, tags, params, audio material, local
## transform/rotation, scale factor, and `local_position` metadata.
## Skips non-destructible blocks, non-box shapes (ramps, cylinders, spheres,
## arches, etc.), scene/GLB visuals, blocks tagged "no_slice" or
## "indestructible", and blocks already at or below target cell size.

const DEFAULT_VOXEL_SIZE := 1.25
const MIN_VOXEL_SIZE := 0.35
const DEFAULT_MAX_CELLS := 128


## Return true if `block` is eligible to be subdivided into multiple cells.
static func should_slice(block: Block, default_voxel_size: float = DEFAULT_VOXEL_SIZE) -> bool:
	if block == null:
		return false
	if block.mesh_type != 0:
		return false
	if block.collision_shape != BlockCategories.SHAPE_BOX:
		return false
	if block.has_tag("indestructible") or block.has_tag("no_slice"):
		return false
	var is_destructible: bool = (
		block.has_tag("destructible")
		or block.has_tag("explosive")
		or block.interaction == BlockCategories.INTERACT_DESTRUCTIBLE
		or block.params.has("voxel_size")
	)
	if not is_destructible:
		return false
	var size: Vector3 = block.collision_size
	if size.x <= 0.001 or size.y <= 0.001 or size.z <= 0.001:
		return false
	var vs: float = _resolve_voxel_size(block, default_voxel_size)
	var nx: int = maxi(1, int(round(size.x / vs)))
	var ny: int = maxi(1, int(round(size.y / vs)))
	var nz: int = maxi(1, int(round(size.z / vs)))
	return (nx * ny * nz) > 1


## Subdivide eligible destructible box blocks in `blocks` into brick-sized
## child Block resources. Non-eligible or already-small blocks are returned
## untouched in their original order.
static func slice_blocks(
	blocks: Array,
	default_voxel_size: float = DEFAULT_VOXEL_SIZE,
	max_cells_per_block: int = DEFAULT_MAX_CELLS
) -> Array[Block]:
	var result: Array[Block] = []
	var cap: int = maxi(max_cells_per_block, 1)

	for item in blocks:
		if not (item is Block):
			continue
		var block: Block = item as Block
		if not should_slice(block, default_voxel_size):
			result.append(block)
			continue

		var vs: float = _resolve_voxel_size(block, default_voxel_size)
		var size: Vector3 = block.collision_size
		var counts: Vector3i = _compute_cell_counts(size, vs, cap)
		var total_cells: int = counts.x * counts.y * counts.z
		if total_cells <= 1:
			result.append(block)
			continue

		block.ensure_id()
		var cell_size := Vector3(
			size.x / float(counts.x),
			size.y / float(counts.y),
			size.z / float(counts.z)
		)
		var has_mesh_size: bool = block.mesh_size != Vector3.ZERO
		var cell_mesh_size := Vector3(
			block.mesh_size.x / float(counts.x),
			block.mesh_size.y / float(counts.y),
			block.mesh_size.z / float(counts.z)
		) if has_mesh_size else Vector3.ZERO

		var rot_basis := Basis.from_euler(Vector3(block.rotation_x, block.rotation_y, block.rotation_z))
		var has_local_pos: bool = block.has_meta("local_position")
		var parent_local_pos: Vector3 = block.get_meta("local_position") if has_local_pos else Vector3.ZERO
		var center_ix: int = counts.x / 2
		var center_iy: int = counts.y / 2
		var center_iz: int = counts.z / 2
		var base_name: String = block.block_name if not block.block_name.is_empty() else "voxel"

		for ix in range(counts.x):
			for iy in range(counts.y):
				for iz in range(counts.z):
					var local_center := Vector3(
						((float(ix) + 0.5) / float(counts.x) - 0.5) * size.x,
						((float(iy) + 0.5) / float(counts.y) - 0.5) * size.y,
						((float(iz) + 0.5) / float(counts.z) - 0.5) * size.z
					)
					var world_offset: Vector3 = rot_basis * ((block.collision_offset + local_center) * block.scale_factor)

					var child := Block.new()
					child.block_id = "%s__v%d_%d_%d" % [block.block_id, ix, iy, iz]
					child.block_name = "%s_%d_%d_%d" % [base_name, ix, iy, iz]
					child.category = block.category
					child.tags = block.tags.duplicate()

					child.collision_shape = BlockCategories.SHAPE_BOX
					child.collision_size = cell_size
					child.collision_offset = Vector3.ZERO
					child.collision_layer = block.collision_layer
					child.collision_mask_layers = block.collision_mask_layers.duplicate()

					child.interaction = block.interaction
					child.trigger_radius = block.trigger_radius
					child.server_collidable = block.server_collidable

					child.mesh_type = block.mesh_type
					child.mesh_size = cell_mesh_size
					child.material_id = block.material_id
					child.shader_path = block.shader_path
					child.scene_path = block.scene_path
					child.cast_shadow = block.cast_shadow
					child.color_tint = block.color_tint
					child.material_params = block.material_params.duplicate(true)
					child.material_type_id = block.material_type_id
					child.materials_list = block.materials_list.duplicate(true)
					child.noise_strength = block.noise_strength
					child.noise_scale = block.noise_scale
					child.audio_material = block.audio_material

					if not block.light_config.is_empty() and ix == center_ix and iy == center_iy and iz == center_iz:
						child.light_config = block.light_config.duplicate(true)

					child.position = block.position + world_offset
					child.rotation_x = block.rotation_x
					child.rotation_y = block.rotation_y
					child.rotation_z = block.rotation_z
					child.scale_factor = block.scale_factor

					child.creator = block.creator
					child.version = block.version
					child.created_at = block.created_at
					child.params = block.params.duplicate(true)
					child.parent_id = block.block_id
					child.source_file = block.source_file
					child.state = block.state.duplicate(true)

					if has_local_pos:
						child.set_meta("local_position", parent_local_pos + world_offset)
					if block.has_meta("assembly_child_def_index"):
						child.set_meta("assembly_child_def_index", block.get_meta("assembly_child_def_index"))
					if block.has_meta("cc_assembly_placement_id"):
						child.set_meta("cc_assembly_placement_id", block.get_meta("cc_assembly_placement_id"))

					result.append(child)

	return result


static func _resolve_voxel_size(block: Block, default_voxel_size: float) -> float:
	var raw: float = float(block.params.get("voxel_size", default_voxel_size))
	return maxf(raw, MIN_VOXEL_SIZE)


## Compute grid cell counts (nx, ny, nz) clamped to `max_cells` while keeping
## cells as close to cubic as possible.
static func _compute_cell_counts(size: Vector3, voxel_size: float, max_cells: int) -> Vector3i:
	var vs: float = maxf(voxel_size, MIN_VOXEL_SIZE)
	var nx: int = maxi(1, int(round(size.x / vs)))
	var ny: int = maxi(1, int(round(size.y / vs)))
	var nz: int = maxi(1, int(round(size.z / vs)))

	if nx * ny * nz <= max_cells:
		return Vector3i(nx, ny, nz)

	# Repeatedly reduce whichever subdivided axis currently has the finest cell
	# dimension so aspect ratios stay balanced and we stay near `max_cells`.
	var counts := [nx, ny, nz]
	var dims := [size.x, size.y, size.z]
	while counts[0] * counts[1] * counts[2] > max_cells:
		var best_axis := -1
		var smallest_cell := INF
		for axis in range(3):
			if counts[axis] <= 1:
				continue
			var cell_dim: float = dims[axis] / float(counts[axis])
			if cell_dim < smallest_cell:
				smallest_cell = cell_dim
				best_axis = axis
		if best_axis < 0:
			break
		counts[best_axis] -= 1

	return Vector3i(counts[0], counts[1], counts[2])
