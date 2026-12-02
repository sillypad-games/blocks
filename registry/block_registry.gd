class_name BlockRegistry
extends Node
## Central registry for all Block instances in the world.
##
## Validates blocks on registration, maintains spatial index for
## proximity queries, tracks by category, and exports collision data
## for server sync. Designed as an autoload singleton.

signal block_added(block: Block)
signal block_removed(block: Block)
signal block_updated(block: Block)

# --- Storage ---

## All registered blocks by ID.
var _blocks: Dictionary = {}

## Blocks indexed by category.
var _by_category: Dictionary = {}

## Spatial grid for proximity queries.
var _grid: Dictionary = {}
const GRID_CELL_SIZE := 20.0

## Last validation errors (from most recent register() call that failed).
var _last_errors: Array[String] = []


func _ready() -> void:
	# Initialize all category buckets (0..7)
	for cat in [BlockCategories.TERRAIN, BlockCategories.PROP,
				BlockCategories.STRUCTURE, BlockCategories.CREATURE,
				BlockCategories.EFFECT, BlockCategories.TRIGGER_CAT,
				BlockCategories.FURNISHING, BlockCategories.TREE_CAT]:
		if not _by_category.has(cat):
			_by_category[cat] = {}
	print("[BlockRegistry] Ready")


# =========================================================================
# Registration
# =========================================================================

## Register a block. Validates first; returns true if valid and registered.
func register(block: Block) -> bool:
	block.ensure_id()

	var errors := BlockValidator.validate(block)
	if not errors.is_empty():
		_last_errors = errors
		push_warning("[BlockRegistry] Block '%s' (%s) failed validation: %s" % [
			block.block_name, block.block_id, ", ".join(errors)])
		return false

	# Prevent duplicate registration
	if _blocks.has(block.block_id):
		push_warning("[BlockRegistry] Block '%s' already registered" % block.block_id)
		return false

	_blocks[block.block_id] = block
	block.active = true
	block.instantiated_at = int(Time.get_unix_time_from_system())

	# Category index (lazy-init bucket so even pre-_ready or custom categories never drop)
	if not _by_category.has(block.category):
		_by_category[block.category] = {}
	(_by_category[block.category] as Dictionary)[block] = true

	# Spatial index
	_grid_insert(block)

	# Wire parent-child links if parent exists
	if block.has_parent() and _blocks.has(block.parent_id):
		var parent_block: Block = _blocks[block.parent_id]
		parent_block.add_child_link(block.block_id)

	block_added.emit(block)
	_last_errors = []
	return true


## Unregister a block and remove from all indices.
func unregister(block_id: String) -> void:
	if not _blocks.has(block_id):
		return

	var block: Block = _blocks[block_id]
	block.active = false
	block.destroyed_at = int(Time.get_unix_time_from_system())

	# Remove from parent's child list
	if block.has_parent() and _blocks.has(block.parent_id):
		var parent_block: Block = _blocks[block.parent_id]
		parent_block.remove_child_link(block_id)

	# Remove from category index
	if _by_category.has(block.category):
		(_by_category[block.category] as Dictionary).erase(block)

	# Remove from spatial index
	_grid_remove(block)

	_blocks.erase(block_id)
	block_removed.emit(block)


## Below this many ids unregister_many() just calls unregister() on each: one native
## Array.erase per block beats a scripted pass over the whole bucket for a handful.
const BULK_UNREGISTER_MIN := 16


## Unregister many blocks at once: an explosion's worth, a zone unload. Returns how
## many were registered.
##
## The end state is the one calling unregister() on each id in order leaves, bucket
## order included. What differs is the cost: unregister() searches the block's grid
## cell from the front every time, where this compacts each touched cell once. A
## category bucket is a Dictionary used as an ordered set (Block -> true), so leaving
## one costs the same however many blocks the world holds: as an Array it was a pass
## over the whole bucket, 3.4 ms per rocket in a 14,000-block world.
## `block_removed` fires for every block, in order, AFTER all of them are out, so a
## listener never sees a half-removed batch.
func unregister_many(block_ids: Array) -> int:
	if block_ids.size() < BULK_UNREGISTER_MIN:
		var n := 0
		for id_v in block_ids:
			var bid := str(id_v)
			if _blocks.has(bid):
				unregister(bid)
				n += 1
		return n

	var now := int(Time.get_unix_time_from_system())
	var gone: Dictionary = {}  # Block -> true
	var removed: Array[Block] = []
	var cells: Dictionary = {}
	for id_v in block_ids:
		var block_id := str(id_v)
		var block: Block = _blocks.get(block_id)
		if block == null:
			continue
		block.active = false
		block.destroyed_at = now
		if block.has_parent() and _blocks.has(block.parent_id):
			(_blocks[block.parent_id] as Block).remove_child_link(block_id)
		if _by_category.has(block.category):
			(_by_category[block.category] as Dictionary).erase(block)
		cells[_grid_key(block.position)] = true
		gone[block] = true
		removed.append(block)
		_blocks.erase(block_id)

	for key in cells:
		if _grid.has(key):
			var cell: Array = _grid[key]
			_compact_without(cell, gone)
			if cell.is_empty():
				_grid.erase(key)

	for block: Block in removed:
		block_removed.emit(block)
	return removed.size()


## Drop every element of `arr` that is a key of `gone`, keeping the rest in order.
static func _compact_without(arr: Array, gone: Dictionary) -> void:
	var w := 0
	for r in range(arr.size()):
		var b = arr[r]
		if gone.has(b):
			continue
		if w != r:
			arr[w] = b
		w += 1
	arr.resize(w)


## Update a block's position (re-indexes spatially).
func update_position(block_id: String, new_pos: Vector3) -> void:
	if not _blocks.has(block_id):
		return
	var block: Block = _blocks[block_id]
	_grid_remove(block)
	block.position = new_pos
	_grid_insert(block)
	block_updated.emit(block)


# =========================================================================
# Queries
# =========================================================================

## Get a block by ID (null if not found).
func get_block(block_id: String) -> Block:
	return _blocks.get(block_id)


## Get all blocks in a category.
## Every block of a category, in the order they were registered. A fresh Array each
## call (the bucket itself is a Dictionary): hold on to it rather than asking per block.
func get_blocks_by_category(category: int) -> Array:
	return (_by_category.get(category, {}) as Dictionary).keys()


## Get blocks matching a tag.
func get_blocks_by_tag(tag: String) -> Array[Block]:
	var result: Array[Block] = []
	for block in _blocks.values():
		if tag in block.tags:
			result.append(block)
	return result


## Get all blocks near a position within radius (XZ distance).
func get_blocks_near(pos: Vector3, radius: float) -> Array[Block]:
	var result: Array[Block] = []
	var r_sq := radius * radius
	var min_gx := int(floor((pos.x - radius) / GRID_CELL_SIZE))
	var max_gx := int(floor((pos.x + radius) / GRID_CELL_SIZE))
	var min_gz := int(floor((pos.z - radius) / GRID_CELL_SIZE))
	var max_gz := int(floor((pos.z + radius) / GRID_CELL_SIZE))

	for gx in range(min_gx, max_gx + 1):
		for gz in range(min_gz, max_gz + 1):
			var key := "%d_%d" % [gx, gz]
			if _grid.has(key):
				for block: Block in _grid[key]:
					var dx := block.position.x - pos.x
					var dz := block.position.z - pos.z
					if dx * dx + dz * dz <= r_sq:
						result.append(block)
	return result


## Query registry for the nearest block within snap_radius of hit_point.
## Returns a Dictionary with block info for the VR inspector, or {} if none found.
func get_block_at_position(hit_point: Vector3, snap_radius: float) -> Dictionary:
	var nearest: Block = null
	var nearest_dist_sq := snap_radius * snap_radius

	var min_gx := int(floor((hit_point.x - snap_radius) / GRID_CELL_SIZE))
	var max_gx := int(floor((hit_point.x + snap_radius) / GRID_CELL_SIZE))
	var min_gz := int(floor((hit_point.z - snap_radius) / GRID_CELL_SIZE))
	var max_gz := int(floor((hit_point.z + snap_radius) / GRID_CELL_SIZE))

	for gx in range(min_gx, max_gx + 1):
		for gz in range(min_gz, max_gz + 1):
			var key := "%d_%d" % [gx, gz]
			if not _grid.has(key):
				continue
			for block: Block in _grid[key]:
				var d := block.position.distance_squared_to(hit_point)
				if d < nearest_dist_sq:
					nearest_dist_sq = d
					nearest = block

	if nearest == null:
		return {}

	return {
		"block_id":      nearest.block_id,
		"assembly_name": nearest.block_name,
		"element_type":  nearest.source_file.get_file().get_basename() if not nearest.source_file.is_empty() else "",
		"category":      nearest.category,
		"material":      nearest.material_id,
		"position":      nearest.position,
		"size":          nearest.collision_size,
	}


## Get all children of a block (resolved from child_ids).
func get_child_blocks(block_id: String) -> Array[Block]:
	var result: Array[Block] = []
	var block := get_block(block_id)
	if block == null:
		return result
	for cid in block.child_ids:
		var child := get_block(cid)
		if child != null:
			result.append(child)
	return result


## Get the parent block (null if no parent or not found).
func get_parent_block(block_id: String) -> Block:
	var block := get_block(block_id)
	if block == null or not block.has_parent():
		return null
	return get_block(block.parent_id)


## Walk up the parent chain to the root block.
func get_root(block_id: String) -> Block:
	var block := get_block(block_id)
	if block == null:
		return null
	var visited := {}  # Cycle detection
	while block.has_parent() and _blocks.has(block.parent_id):
		if visited.has(block.block_id):
			push_warning("[BlockRegistry] Cycle detected in parent chain at '%s'" % block.block_id)
			return block
		visited[block.block_id] = true
		block = _blocks[block.parent_id]
	return block


## Walk the full tree of descendants (BFS).
func get_descendants(block_id: String) -> Array[Block]:
	var result: Array[Block] = []
	var queue: Array[String] = [block_id]
	var visited := {}

	while not queue.is_empty():
		var current_id: String = queue.pop_front()
		if visited.has(current_id):
			continue
		visited[current_id] = true
		var block := get_block(current_id)
		if block == null:
			continue
		if current_id != block_id:  # Don't include self
			result.append(block)
		for cid in block.child_ids:
			if not visited.has(cid):
				queue.append(cid)

	return result


## Find a path between two blocks through parent/child links (BFS).
## Returns array of block_ids forming the path, or empty if no path exists.
func find_path(from_id: String, to_id: String) -> Array[String]:
	if from_id == to_id:
		return [from_id]
	if not _blocks.has(from_id) or not _blocks.has(to_id):
		return []

	# BFS through parent + child links
	var queue: Array[String] = [from_id]
	var came_from: Dictionary = {}  # block_id -> previous block_id
	came_from[from_id] = ""

	while not queue.is_empty():
		var current_id: String = queue.pop_front()
		var current := get_block(current_id)
		if current == null:
			continue

		# Collect all neighbors (parent + children)
		var neighbors: Array[String] = []
		if current.has_parent():
			neighbors.append(current.parent_id)
		for cid in current.child_ids:
			neighbors.append(cid)

		for neighbor_id in neighbors:
			if came_from.has(neighbor_id):
				continue
			came_from[neighbor_id] = current_id
			if neighbor_id == to_id:
				# Reconstruct path
				var path: Array[String] = []
				var step := to_id
				while step != "":
					path.append(step)
					step = came_from[step]
				path.reverse()
				return path
			queue.append(neighbor_id)

	return []  # No path found


## Get all registered blocks.
func get_all_blocks() -> Array:
	return _blocks.values()


## Get count of registered blocks.
func get_block_count() -> int:
	return _blocks.size()


## Get last validation errors from a failed register().
func get_last_errors() -> Array[String]:
	return _last_errors


# =========================================================================
# Server Collision Export
# =========================================================================

## Export all server-collidable blocks as collision box dictionaries.
func export_collision_boxes() -> Array[Dictionary]:
	var boxes: Array[Dictionary] = []
	for block: Block in _blocks.values():
		var dict := block.to_collision_dict()
		if not dict.is_empty():
			boxes.append(dict)
	return boxes


## Get all active blocks.
func get_active_blocks() -> Array[Block]:
	var result: Array[Block] = []
	for block: Block in _blocks.values():
		if block.active:
			result.append(block)
	return result


# =========================================================================
# Bulk operations
# =========================================================================

## Unregister all blocks in O(N) time. Useful for scene transitions.
## Avoids the O(N²) Array.erase() storm of calling unregister() per block.
func clear() -> void:
	var now := int(Time.get_unix_time_from_system())
	for block: Block in _blocks.values():
		block.active = false
		block.destroyed_at = now
	_blocks.clear()
	for cat in _by_category:
		(_by_category[cat] as Dictionary).clear()
	_grid.clear()
	_last_errors.clear()


# =========================================================================
# Spatial Grid (private)
# =========================================================================

func _grid_key(pos: Vector3) -> String:
	var gx := int(floor(pos.x / GRID_CELL_SIZE))
	var gz := int(floor(pos.z / GRID_CELL_SIZE))
	return "%d_%d" % [gx, gz]


func _grid_insert(block: Block) -> void:
	var key := _grid_key(block.position)
	if not _grid.has(key):
		_grid[key] = []
	_grid[key].append(block)


func _grid_remove(block: Block) -> void:
	var key := _grid_key(block.position)
	if _grid.has(key):
		_grid[key].erase(block)
		if _grid[key].is_empty():
			_grid.erase(key)
