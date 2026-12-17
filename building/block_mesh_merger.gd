class_name BlockMeshMerger
## Merges same-material MeshInstance3D nodes in an assembly into combined meshes.
##
## Reduces draw calls from N (one per block) to ~M (one per unique material).
## Collision nodes are untouched. Blocks with neurons are skipped (need individual updates).
## Small assemblies (≤MAX_MERGE_EXTENT) merge all blocks together.
## Large assemblies are split into CHUNK_SIZE spatial buckets and merged per-chunk,
## keeping each chunk's AABB small enough for visibility_range culling.
##
## Face culling: before merging, detects axis-aligned BoxMesh pairs that share a
## touching face and removes the internal (invisible) triangles from both sides.
## This saves GPU fill rate on dense structures (e.g. 84-block store in FrogTown).

## Minimum block count to trigger mesh merging in an assembly.
## 2 is the minimum useful — merging 2 meshes into 1 halves draw calls.
const MIN_MERGE_BLOCKS := 2

## Maximum spatial extent (meters) for an assembly to be merge-eligible.
## Assemblies spanning more than this have their merged mesh AABB center far from
## the player, causing visibility_range culling to hide the entire assembly.
## Large assemblies (terrain, perimeter, forest rings) keep per-block vis culling.
const MAX_MERGE_EXTENT := 40.0

## Tolerance for "touching" face detection (meters). Blocks may not perfectly align.
const FACE_TOUCH_TOLERANCE := 0.05

## Minimum fraction of a face's extent that must be covered before culling it.
## Prevents a tiny baseboard (0.3m) from culling an entire 6m wall face.
const MIN_FACE_COVERAGE := 0.75

## Dot product threshold for matching a triangle normal to a blocked direction.
const NORMAL_DOT_THRESHOLD := 0.9

## Spatial chunk size (meters) for merging large assemblies.
## Each chunk's merged AABB stays small enough for visibility_range culling.
const CHUNK_SIZE := 16.0

## Bucket edge (meters) for the face-cull pair spatial hash (TL-42). Boxes are
## bucketed by their tolerance-inflated AABBs; only same-bucket pairs are
## tested for touching faces. Sized around typical block edge lengths — bigger
## buckets test more non-touching pairs, smaller ones insert big boxes into
## more buckets.
const PAIR_HASH_CELL := 4.0

## Visibility range for chunked merged meshes. Safe because chunk AABBs are ≤16m.
const CHUNK_VIS_RANGE := 80.0

## Metadata key stored on `asm_root` when block-level destruction tracking is enabled.
## Maps `block_id -> Array[{mesh, surface, v_start, v_count, i_start, i_count, center}]`.
const META_DESTRUCT_INDEX := "destruct_mesh_index"

## Metadata key stored on each tracked merged `MeshInstance3D`.
## Array of per-surface buffer dicts `{vertices, orig_vertices, indices, orig_indices,
## colors, orig_colors, custom0, orig_custom0, arrays, fmt_flags, material,
## hidden_blocks, scorch_levels}`.
const META_DESTRUCT_BUFFERS := "destruct_mesh_buffers"

## GC-91 tint stamp encoding: ONE float per vertex (ARRAY_CUSTOM_R_FLOAT),
## 1 + r8*65536 + g8*256 + b8 for a stamped vertex, 0.0 for an unstamped one
## (the shader then uses the material's tint_color). Every value is an integer
## below 2^24, so a float holds it exactly. It replaced RGBA8 (a=1 as the
## marker) on 2026-09-28: Godot 4.6's GLES3 driver binds a 4-byte custom format
## as ONE component, so phones read an RGBA8 stamp as (r, 0, 0, 1) — red — and
## a mesh with no CUSTOM0 as (0, 0, 0, 1) — black. block_world.gdshader decodes
## this; the two must not drift apart. 4 bytes per vertex, as before.
const TINT_FORMAT := Mesh.ARRAY_CUSTOM_R_FLOAT


## The stamp for one tint (rounded to 8 bits per channel exactly as the RGBA8
## stamp was, so mesh-cache keys and dedup buckets see the same quantisation).
static func pack_tint(c: Color) -> float:
	var r8: int = clampi(int(round(c.r * 255.0)), 0, 255)
	var g8: int = clampi(int(round(c.g * 255.0)), 0, 255)
	var b8: int = clampi(int(round(c.b * 255.0)), 0, 255)
	return 1.0 + float(r8) * 65536.0 + float(g8) * 256.0 + float(b8)


## Decode a packed float tint back into an RGB Color (0.0 -> Color.WHITE).
static func unpack_tint(packed: float) -> Color:
	if packed < 1.0:
		return Color.WHITE
	var v: int = int(round(packed - 1.0))
	var r8: int = clampi((v >> 16) & 0xFF, 0, 255)
	var g8: int = clampi((v >> 8) & 0xFF, 0, 255)
	var b8: int = clampi(v & 0xFF, 0, 255)
	return Color(float(r8) / 255.0, float(g8) / 255.0, float(b8) / 255.0, 1.0)


## Converts RGBA8 stamp bytes (4 per vertex, a > 127 = stamped) — the form the
## block-skin generators build — to the packed float array a mesh carries.
static func pack_tint_bytes(b: PackedByteArray) -> PackedFloat32Array:
	var f := PackedFloat32Array()
	f.resize(b.size() / 4)
	for i in f.size():
		var o := i * 4
		f[i] = (1.0 + float(b[o]) * 65536.0 + float(b[o + 1]) * 256.0 + float(b[o + 2])) if b[o + 3] > 127 else 0.0
	return f


## Metres that map to a full 1.0 in the size channel of the seed stamp below.
## 8-bit colour gives ~16mm resolution over this range, far finer than the
## screen-size gate that consumes it needs.
const SEED_SIZE_REF := 4.0


# --- Per-block seed stamp (GC-93) -------------------------------------------
#
# Merging collapses N block nodes into ONE MeshInstance3D, so the shader's
# NODE_POSITION_WORLD hash — the only thing that has ever varied block tint —
# resolves to a single value for the entire group. Every block in a merged group
# renders one flat colour and block boundaries stop reading as boundaries.
#
# That is independent of the shader's `color_variation` amount: turning it back
# up only re-tints whole GROUPS, which is why it cannot be fixed on the shader
# side alone. Widening what merges (walkable blocks, the per-instance-edit gate)
# therefore removed per-block variation as a side effect.
#
# The seed has to travel WITH the geometry, so it goes in a vertex attribute.
# Per-instance shader parameters were measured and rejected before this: they
# share one fixed global buffer (GL Compatibility reports a 4096-instance
# hardware cap, and Forward+/RTX 2070 overflowed as well) against the ~153k
# instances this world needs. A mesh attribute has no such cap and costs 4 bytes
# per vertex.
#
# COLOR channel layout, all 0..1:
#   r = per-block seed   — arbitrary but STABLE across runs, so bakes match
#   g = reserved, always 0.0
#   b = sqrt(the block's MIDDLE world-space extent / SEED_SIZE_REF)
#   a = 0.0 marks "stamped"
#
# Alpha is the marker because unstamped geometry defaults to opaque white, so
# a == 1.0 reliably means "no data here". Nothing else writes vertex COLOR on
# block geometry, and no block material enables vertex_color_use_as_albedo.
#
# Green is RESERVED rather than used. It carried a per-merge-group seed for
# structure-level tint until that was measured against the compiler's mesh
# dedup: the dedup keys on surface_get_arrays(), ARRAY_COLOR is now part of
# that, and the group seed was derived from the merge root's NODE NAME — which
# Godot auto-uniquifies for sibling placements (x_root, x_root2). Two placements
# of one assembly stopped being byte-identical and could no longer collapse,
# against a pass measured at 13,391 duplicate meshes / 242MB on frog_town alone.
# Any future use of this channel must be PLACEMENT-INVARIANT for that reason.
#
# CONSUMERS: block_world.gdshader reads r/b in its procedural branch. The
# textured branch and block_world_procedural.gdshader ignore the stamp entirely,
# so textured materials pay 4 bytes/vertex for data they never read.


## Merge same-material meshes under an assembly root node.
## blocks: Array of Block resources belonging to this assembly.
## track_blocks: when true, disables internal face culling for this merge and builds
##   META_DESTRUCT_INDEX + META_DESTRUCT_BUFFERS for fast runtime hide/scorch/restore.
##   It is OPT-IN and nothing else turns it on: a "destructible" or "explosive" tag
##   on a block does not. A world that merely contains such a block (a prop crate in
##   a shop, say) must merge exactly as it would without the destruction module:
##   same culled faces, no buffers kept in memory. The caller that owns a
##   BlockDestructionSystem passes true for the roots it will blast.
## Small assemblies (extent <= MAX_MERGE_EXTENT) merge all blocks together.
## Large assemblies are split into CHUNK_SIZE spatial buckets and merged per-chunk,
## enabling terrain, perimeter, and forest ring assemblies to benefit from merging
## while keeping each chunk's AABB small enough for visibility_range culling.
## Returns the number of merged MeshInstance3D nodes created.
static func merge(asm_root: Node3D, blocks: Array, track_blocks: bool = false) -> int:
	if blocks.is_empty():
		return 0

	# Compute spatial extent
	var min_x := INF
	var max_x := -INF
	var min_z := INF
	var max_z := -INF
	for block in blocks:
		var p: Vector3 = block.get_meta("local_position", block.position)
		min_x = minf(min_x, p.x)
		max_x = maxf(max_x, p.x)
		min_z = minf(min_z, p.z)
		max_z = maxf(max_z, p.z)
	var extent := maxf(max_x - min_x, max_z - min_z)

	if extent <= MAX_MERGE_EXTENT:
		# Small assembly — merge all blocks into one group (existing behavior)
		return _merge_group(asm_root, blocks, "", extent, track_blocks)

	# Large assembly — bucket blocks into spatial chunks and merge each independently
	var chunks := _bucket_by_chunk(blocks, CHUNK_SIZE)
	var chunks_merged := 0
	var draws_merged := 0
	for chunk_key: String in chunks:
		var chunk_blocks: Array = chunks[chunk_key]
		if chunk_blocks.size() >= MIN_MERGE_BLOCKS:
			var m := _merge_group(asm_root, chunk_blocks, chunk_key, CHUNK_SIZE, track_blocks)
			if m > 0:
				chunks_merged += 1
				draws_merged += m
	if chunks_merged > 0:
		print("[BlockMeshMerger] Chunked merge: %d chunks merged in '%s' (extent=%.0fm, %d chunks total)" % [
			chunks_merged, asm_root.name, extent, chunks.size()])
	return draws_merged


## Bucket blocks into spatial chunks by their XZ position on a grid.
## Returns Dictionary of "cx_cz" -> Array[Block].
static func _bucket_by_chunk(blocks: Array, chunk_size: float) -> Dictionary:
	var chunks: Dictionary = {}
	for block in blocks:
		var p: Vector3 = block.get_meta("local_position", block.position)
		var cx := int(floorf(p.x / chunk_size))
		var cz := int(floorf(p.z / chunk_size))
		var key := "%d_%d" % [cx, cz]
		if not chunks.has(key):
			chunks[key] = []
		chunks[key].append(block)
	return chunks


## Core merge logic for a group of blocks (full assembly or single chunk).
## Returns the number of merged MeshInstance3D nodes created.
static func _merge_group(
	asm_root: Node3D, blocks: Array, chunk_id: String, extent: float,
	track_blocks: bool = false
) -> int:
	var is_chunk := not chunk_id.is_empty()

	# Identify blocks tagged "no_merge" (moving platforms, dynamic springs, etc.)
	var skip_ids: Dictionary = {}
	for block in blocks:
		if block.tags.has("no_merge"):
			skip_ids[block.block_id] = true

	# Collect mergeable meshes grouped by material
	# Key: material instance ID + shadow mode
	var groups: Dictionary = {}  # key -> {material, shadow, meshes: [{mesh, xform, node}]}
	var mesh_count := 0

	for block in blocks:
		if block.node == null or not is_instance_valid(block.node):
			continue
		if skip_ids.has(block.block_id):
			continue
		if block.mesh_type != 0:
			continue  # skip scene visuals — only merge primitives
		if not block.materials_list.is_empty():
			continue  # multi-material blocks rendered individually — cannot merge different surface materials
		# WALKABLE blocks used to be excluded here outright. The recorded symptom
		# was "vanishing into the merged mesh while their collision survived →
		# walkable-but-invisible", and the ban covered TWO mechanisms at once:
		# merging AND face-culling. Only one of them can delete a visible surface.
		#
		# Merging concatenates triangles; it cannot remove the face a player is
		# looking at. _find_culled_faces CAN — it drops triangles whose direction
		# is blocked by a touching neighbour, and a landing slab sandwiched between
		# other boxes is exactly the shape that loses its top face that way.
		#
		# So walkable blocks now MERGE (they are marked below and excluded from
		# face-culling instead). Measured cost of the wider ban: 12,228 drawable
		# walkable blocks forming only 1,074 (assembly x material) groups —
		# 11,154 avoidable draw calls, 91% of all walkable geometry.

		var mesh_inst := block.node.get_node_or_null("Mesh") as MeshInstance3D
		if mesh_inst == null or mesh_inst.mesh == null:
			continue

		var mat = mesh_inst.material_override
		if mat == null:
			continue

		# GC-91 TINT COLLAPSE — see CLAUDE.md § "Tint rides in ARRAY_CUSTOM0".
		# A block whose ONLY material override is color_tint was minted a
		# distinct ShaderMaterial per (id, tint), so every tint became its own
		# merge group and its own draw call: 65% of the hub's mesh outputs.
		# Group such blocks under the BASE material and carry the tint in a
		# vertex attribute instead. Blocks with any OTHER override (roughness,
		# metallic, noise…) keep their forked material — those genuinely differ.
		var stamp_tint := Color(0, 0, 0, 0)          # a=0 -> "no tint stamp"
		if block.color_tint != Color.WHITE and block.material_params.is_empty() \
				and block.shader_path.is_empty() and block.material_type_id.is_empty():
			var base_mat = BlockMaterials.get_material(block.material_id)
			if base_mat is ShaderMaterial:
				mat = base_mat
				stamp_tint = Color(block.color_tint.r, block.color_tint.g, block.color_tint.b, 1.0)

		var shadow_mode: int = mesh_inst.cast_shadow
		var key := "%d_%d" % [mat.get_instance_id(), shadow_mode]

		# One arrays fetch answering both questions asked of surface 0.
		var surf := _surface_info(mesh_inst.mesh)

		if not groups.has(key):
			groups[key] = {"material": mat, "shadow": shadow_mode, "meshes": []}

		# Transform: block node global transform * mesh local transform, then
		# convert to asm_root-local space. Using global_transform accounts for
		# the full parent chain (assembly container, structure container, etc.)
		# which is critical for zone-level merging where asm_root is the zone
		# node, not the block's immediate parent.
		var rel_xform: Transform3D = asm_root.global_transform.affine_inverse() * block.node.global_transform * mesh_inst.transform
		groups[key]["meshes"].append({
			"mesh": mesh_inst.mesh,
			"transform": rel_xform,
			"node": mesh_inst,
			"shape": block.collision_shape,
			"block_id": block.block_id,
			"center": rel_xform.origin,
			# Does surface 0 carry UVs? generate_tangents() below is a hard ERROR
			# without them, and a failed commit yields an invalid merged mesh —
			# geometry that silently does not render while its collision survives.
			# That is almost certainly the original "walkable-but-invisible"
			# defect: walkable geometry includes UV-less meshes, so merging them
			# broke tangent generation for the whole group.
			"has_uv": bool(surf["has_uv"]),
			# Vertices this entry contributes on the append_from fast path.
			# Read from the arrays rather than surface_get_array_len(), which is
			# declared on ArrayMesh, NOT on Mesh — calling it on the BoxMesh a
			# block actually carries is a runtime error that aborts the whole
			# merge, leaving the assembly with no merged mesh at all.
			"vert_count": int(surf["vert_count"]),
			"idx_count": int(surf["idx_count"]),
			# Walkable surfaces merge but must NEVER be a face-cull source or
			# target — see the note above the WALKABLE branch in the collect loop.
			"walkable": block.interaction == BlockCategories.INTERACT_WALKABLE,
			# A tracked merge keeps all 6 faces of every block, so hiding one
			# never exposes hollow back-face holes on its neighbours. Decided by
			# the merge, never by a block's tags (see merge()).
			"no_face_cull": track_blocks,
			# GC-93 seed stamp — see the block comment at the top of this file.
			"seed": _block_seed(block),
			# GC-91 tint stamp — a=1 means "tinted"; packed into ARRAY_CUSTOM0
			# as one float (TINT_FORMAT / pack_tint) by _stamp_seeds.
			"tint": stamp_tint,
			# Authored extents are pre-scale: BlockBuilder puts scale_factor on
			# the block root, and shipped content authors it down to 0.55 — a
			# 1.8x overstatement against a gate whose whole useful range is 3.1x.
			#
			# Scaled by rel_xform, the SAME transform that produces the vertices
			# just below, and deliberately not by the block's global transform.
			# That keeps the stamp a pure function of the merged mesh's contents,
			# which is what the compiler's mesh dedup requires: two placements of
			# one assembly build identical vertices, so they must get identical
			# colours or they can never collapse. The cost is that scale applied
			# ABOVE the merge root is invisible here, so a scaled-up placement is
			# gated at its unscaled size — bounded, and preferable to defeating a
			# dedup pass measured at 242MB on frog_town alone.
			"gate_dim": _block_gate_dim(block) * _min_scale(rel_xform.basis),
		})
		mesh_count += 1

	if mesh_count < MIN_MERGE_BLOCKS:
		return 0

	var merged_count := 0
	var removed_count := 0
	var total_faces_culled := 0

	for key: String in groups:
		var group: Dictionary = groups[key]
		var meshes: Array = group["meshes"]
		if meshes.size() < 2:
			continue  # not worth merging a single mesh

		# Detect shared internal faces between touching BoxMesh pairs
		var culled_faces: Dictionary = _find_culled_faces(meshes)

		var st := SurfaceTool.new()
		st.begin(Mesh.PRIMITIVE_TRIANGLES)

		# Vertex spans in append order, consumed by _stamp_seeds() after commit.
		# The seed is applied AFTER committing rather than through set_color()
		# because the fast path below is append_from(), which copies the source
		# surface wholesale and never sees set_color(). Routing every entry
		# through a per-vertex SurfaceTool instead would cost a GDScript loop
		# over ~96 vertices per box across the whole world.
		var span_counts := PackedInt32Array()
		var span_idx_counts := PackedInt32Array()
		var span_colors := PackedColorArray()
		var span_tints := PackedColorArray()   # GC-91: per-span tint for ARRAY_CUSTOM0
		var span_ids: Array[String] = []
		var span_centers: Array[Vector3] = []

		for i: int in range(meshes.size()):
			var entry: Dictionary = meshes[i]
			if culled_faces.has(i):
				# Selective copy — skip triangles facing blocked directions.
				#
				# The surviving triangles MUST go through their own SurfaceTool
				# and re-enter `st` via append_from. Feeding add_vertex() calls
				# into a SurfaceTool that has already ingested indexed geometry
				# via append_from() leaves those vertices ORPHANED — they land in
				# ARRAY_VERTEX but no triangle index ever references them, so the
				# whole entry silently vanishes from the render while its
				# collision survives (store walls invisible-but-solid, 2026-07-03).
				var sub := SurfaceTool.new()
				sub.begin(Mesh.PRIMITIVE_TRIANGLES)
				total_faces_culled += _append_with_culling(
					sub, entry["mesh"], entry["transform"], culled_faces[i])
				# index() converts the raw add_vertex stream to an indexed
				# surface — append_from() only splices sources whose indexing
				# matches the destination tool (BoxMesh surfaces are indexed);
				# a non-indexed source gets its vertices copied but no indices,
				# recreating the orphaning this block exists to avoid.
				sub.index()
				var sub_mesh: ArrayMesh = sub.commit()
				if sub_mesh != null and sub_mesh.get_surface_count() > 0:
					# Vertices were already transformed by _append_with_culling.
					st.append_from(sub_mesh, 0, Transform3D.IDENTITY)
					# index() above deduplicated, so the committed length — not
					# the number of add_vertex calls — is what got appended.
					span_counts.append(sub_mesh.surface_get_array_len(0))
					var sub_arrays := sub_mesh.surface_get_arrays(0)
					var sub_ic := (sub_arrays[Mesh.ARRAY_INDEX] as PackedInt32Array).size() if (sub_arrays.size() > Mesh.ARRAY_INDEX and sub_arrays[Mesh.ARRAY_INDEX] != null) else 0
					span_idx_counts.append(sub_ic)
					span_colors.append(_seed_color(entry))
					span_tints.append(entry["tint"])
					span_ids.append(str(entry["block_id"]))
					span_centers.append(entry["center"])
			else:
				# No faces to cull — use fast path
				st.append_from(entry["mesh"], 0, entry["transform"])
				span_counts.append(int(entry["vert_count"]))
				span_idx_counts.append(int(entry["idx_count"]))
				span_colors.append(_seed_color(entry))
				span_tints.append(entry["tint"])
				span_ids.append(str(entry["block_id"]))
				span_centers.append(entry["center"])

		# Do NOT call generate_normals() — source meshes already have correct
		# per-face normals (flat shading). Regenerating would smooth-average 90°
		# box corners, creating visible shading gradients on every face.
		#
		# generate_tangents() is a HARD ERROR ("UVs are required to generate
		# tangents") if ANY appended surface lacks UVs, and the resulting commit
		# is an invalid mesh — geometry that never renders while its collision
		# survives. Skip it for mixed groups rather than losing the whole group:
		# tangents only matter for normal-mapped materials, and a group containing
		# UV-less primitives is not one of those.
		var all_have_uv := true
		for e: Dictionary in meshes:
			if not bool(e.get("has_uv", true)):
				all_have_uv = false
				break
		if all_have_uv:
			st.generate_tangents()
		var merged_mesh: ArrayMesh = st.commit()
		merged_mesh = _stamp_seeds(merged_mesh, span_counts, span_colors, span_tints, track_blocks)

		var merged_inst := MeshInstance3D.new()
		var name_suffix := ("_c" + chunk_id) if is_chunk else ""
		merged_inst.name = "Merged_%d%s" % [merged_count, name_suffix]
		merged_inst.mesh = merged_mesh
		merged_inst.material_override = group["material"]
		merged_inst.cast_shadow = group["shadow"] as GeometryInstance3D.ShadowCastingSetting

		# Zone-level merging places chunks at the merge root's origin, but vertices
		# span the full map. Visibility range culling measures distance from the
		# node origin — unusable when origin ≠ chunk center. Rely on frustum
		# culling instead (Godot auto-culls off-screen AABBs).
		# Assembly-level chunks (asm_root != zone) keep vis range since their
		# origin IS near their vertices.

		asm_root.add_child(merged_inst)
		if track_blocks:
			_register_tracked_mesh(asm_root, merged_inst, span_ids, span_counts, span_idx_counts, span_centers)
		merged_count += 1

		# Remove original mesh nodes immediately (not queue_free) so that
		# post-merge cleanup can detect empty block roots via get_child_count()==0.
		# Safe because we're done reading from meshes and the merged mesh is committed.
		for entry in meshes:
			(entry["node"] as Node3D).free()
			removed_count += 1

	if merged_count > 0 and not is_chunk:
		var cull_info := ""
		if total_faces_culled > 0:
			cull_info = ", %d internal faces culled" % total_faces_culled
		print("[BlockMeshMerger] Mesh merge: %d meshes → %d draws in '%s' (extent=%.0fm%s)" % [
			removed_count, merged_count, asm_root.name, extent, cull_info])

	return merged_count


## Detect shared internal faces between touching axis-aligned BoxMesh pairs.
##
## For each pair of BoxMesh entries in the same material group, computes AABBs
## from the transform origin + box size, then checks each axis for touching faces
## with overlap on the other two axes. Returns a Dictionary mapping entry index
## to an Array of blocked normal directions (Vector3) for that entry.
##
## Only processes SHAPE_BOX entries — cylinders, spheres, ramps are skipped.
## True when the basis maps each local axis onto a world axis (axis-aligned box).
## Rotated boxes get a wrong origin±half_size AABB, so face-culling must skip them
## or they falsely cull a neighbour's visible face (collidable-but-invisible blocks).
static func _basis_is_axis_aligned(b: Basis) -> bool:
	var o: Basis = b.orthonormalized()
	for v: Vector3 in [o.x, o.y, o.z]:
		var a: Vector3 = v.abs()
		if maxf(a.x, maxf(a.y, a.z)) < 0.9995:
			return false
	return true


static func _find_culled_faces(meshes: Array) -> Dictionary:
	# culled[entry_index] = Array[Vector3] of blocked normal directions
	var culled: Dictionary = {}

	# Pre-compute AABB data for box entries only
	# aabb_data[i] = {min: Vector3, max: Vector3} or null if not a box
	var aabb_data: Array = []
	aabb_data.resize(meshes.size())

	for i: int in range(meshes.size()):
		var entry: Dictionary = meshes[i]
		# Walkable surfaces are never a cull source OR target. Face-culling is the
		# only part of merging that can delete a face the player is looking at, and
		# a landing slab boxed in by neighbours is precisely the shape that loses
		# its top face — the "walkable-but-invisible" defect. Merging them is safe;
		# culling them is not, so only the culling half is refused here.
		if bool(entry.get("walkable", false)) or bool(entry.get("no_face_cull", false)):
			aabb_data[i] = null
			continue
		if entry["shape"] != BlockCategories.SHAPE_BOX:
			aabb_data[i] = null
			continue
		var mesh: Mesh = entry["mesh"]
		if not mesh is BoxMesh:
			aabb_data[i] = null
			continue
		# Rotation guard: the AABB below is origin ± half_size, which is valid ONLY
		# for axis-aligned boxes. A rotated box (e.g. a ramp landing slab authored at
		# 26.565°) gets a WRONG AABB and can falsely cull a neighbour's *visible* face,
		# leaving collidable-but-invisible geometry. Skip culling for non-axis-aligned
		# boxes — treat like a non-box: never a cull source or target.
		if not _basis_is_axis_aligned(entry["transform"].basis):
			aabb_data[i] = null
			continue
		var box_mesh: BoxMesh = mesh as BoxMesh
		var half_size: Vector3 = box_mesh.size * 0.5
		var origin: Vector3 = entry["transform"].origin
		aabb_data[i] = {
			"min": origin - half_size,
			"max": origin + half_size,
		}

	# Candidate pairs via a spatial hash instead of the all-pairs sweep.
	# All-pairs is O(N²): a 628-block assembly is ~197k pair tests × 3 axes in
	# GDScript — the bulk of an 11.2s main-thread stall on hot reload (TL-42).
	# Face culling only ever applies to TOUCHING boxes, so bucketing AABBs on a
	# coarse grid and testing only same-bucket pairs is exact, not approximate:
	# every touching pair shares at least one bucket once each AABB is inflated
	# by the touch tolerance.
	var buckets: Dictionary = {}  # Vector3i cell -> Array[int] (entry indices)
	for i: int in range(meshes.size()):
		if aabb_data[i] == null:
			continue
		var bmin: Vector3 = aabb_data[i]["min"] - Vector3.ONE * FACE_TOUCH_TOLERANCE
		var bmax: Vector3 = aabb_data[i]["max"] + Vector3.ONE * FACE_TOUCH_TOLERANCE
		for cx in range(int(floorf(bmin.x / PAIR_HASH_CELL)), int(floorf(bmax.x / PAIR_HASH_CELL)) + 1):
			for cy in range(int(floorf(bmin.y / PAIR_HASH_CELL)), int(floorf(bmax.y / PAIR_HASH_CELL)) + 1):
				for cz in range(int(floorf(bmin.z / PAIR_HASH_CELL)), int(floorf(bmax.z / PAIR_HASH_CELL)) + 1):
					var cell := Vector3i(cx, cy, cz)
					if not buckets.has(cell):
						buckets[cell] = []
					buckets[cell].append(i)

	var tested: Dictionary = {}  # packed pair key -> true
	for cell_key: Vector3i in buckets:
		var bucket: Array = buckets[cell_key]
		for bi: int in range(bucket.size()):
			for bj: int in range(bi + 1, bucket.size()):
				var i: int = bucket[bi]
				var j: int = bucket[bj]
				var pair_key: int = i * meshes.size() + j
				if tested.has(pair_key):
					continue
				tested[pair_key] = true
				_cull_touching_pair(i, j, aabb_data, culled)

	return culled


## Test one candidate box pair for touching faces and record culled directions.
## Body unchanged from the original all-pairs loop — only the pair enumeration
## moved to the spatial hash above.
static func _cull_touching_pair(i: int, j: int, aabb_data: Array, culled: Dictionary) -> void:
	var a_min: Vector3 = aabb_data[i]["min"]
	var a_max: Vector3 = aabb_data[i]["max"]
	var b_min: Vector3 = aabb_data[j]["min"]
	var b_max: Vector3 = aabb_data[j]["max"]

	# Check each axis for touching faces
	# Axis X: A's +X face touches B's -X face (or vice versa)
	# Axis Y: A's +Y face touches B's -Y face (or vice versa)
	# Axis Z: A's +Z face touches B's -Z face (or vice versa)
	for axis: int in range(3):
		# Get the two perpendicular axes
		var perp1: int = (axis + 1) % 3
		var perp2: int = (axis + 2) % 3

		# Check overlap on perpendicular axes (both must overlap)
		var overlap1 := minf(a_max[perp1], b_max[perp1]) - maxf(a_min[perp1], b_min[perp1])
		var overlap2 := minf(a_max[perp2], b_max[perp2]) - maxf(a_min[perp2], b_min[perp2])
		if overlap1 < FACE_TOUCH_TOLERANCE or overlap2 < FACE_TOUCH_TOLERANCE:
			continue  # no meaningful overlap on perpendicular axes

		# Per-block face extents on perpendicular axes
		var a_extent1 := a_max[perp1] - a_min[perp1]
		var a_extent2 := a_max[perp2] - a_min[perp2]
		var b_extent1 := b_max[perp1] - b_min[perp1]
		var b_extent2 := b_max[perp2] - b_min[perp2]

		# Coverage ratio: how much of each face is covered by the overlap
		var a_cov1 := overlap1 / a_extent1 if a_extent1 > 0.001 else 1.0
		var a_cov2 := overlap2 / a_extent2 if a_extent2 > 0.001 else 1.0
		var b_cov1 := overlap1 / b_extent1 if b_extent1 > 0.001 else 1.0
		var b_cov2 := overlap2 / b_extent2 if b_extent2 > 0.001 else 1.0
		var a_covered := a_cov1 >= MIN_FACE_COVERAGE and a_cov2 >= MIN_FACE_COVERAGE
		var b_covered := b_cov1 >= MIN_FACE_COVERAGE and b_cov2 >= MIN_FACE_COVERAGE

		# Check if A's max face touches B's min face on this axis
		if absf(a_max[axis] - b_min[axis]) < FACE_TOUCH_TOLERANCE:
			var normal_pos := Vector3.ZERO
			normal_pos[axis] = 1.0
			var normal_neg := Vector3.ZERO
			normal_neg[axis] = -1.0
			# Only cull A's face if B covers enough of it — but NEVER cull an
			# upward (+Y) face. Walkable platforms/landings/decks rest flush
			# against neighbours; culling their top leaves them collidable but
			# invisible (the horde ramp/landing slabs vanished this way).
			if a_covered and axis != 1:
				if not culled.has(i):
					culled[i] = []
				culled[i].append(normal_pos)
			# Only cull B's face if A covers enough of it
			if b_covered:
				if not culled.has(j):
					culled[j] = []
				culled[j].append(normal_neg)

		# Check if B's max face touches A's min face on this axis
		elif absf(b_max[axis] - a_min[axis]) < FACE_TOUCH_TOLERANCE:
			var normal_pos := Vector3.ZERO
			normal_pos[axis] = 1.0
			var normal_neg := Vector3.ZERO
			normal_neg[axis] = -1.0
			# NEVER cull an upward (+Y) face — see note above.
			if b_covered and axis != 1:
				if not culled.has(j):
					culled[j] = []
				culled[j].append(normal_pos)
			if a_covered:
				if not culled.has(i):
					culled[i] = []
				culled[i].append(normal_neg)


## Append mesh triangles to a SurfaceTool, skipping triangles whose face normal
## matches any of the blocked directions.
##
## Returns the number of triangles (faces) that were culled.
static func _append_with_culling(
	st: SurfaceTool, mesh: Mesh, xform: Transform3D,
	blocked_normals: Array
) -> int:
	if mesh.get_surface_count() == 0:
		return 0

	var arrays: Array = mesh.surface_get_arrays(0)
	if arrays.is_empty():
		return 0

	var verts: PackedVector3Array = arrays[Mesh.ARRAY_VERTEX]
	# Normals may not exist yet — compute face normals from triangle winding
	var has_normals := arrays[Mesh.ARRAY_NORMAL] != null and (arrays[Mesh.ARRAY_NORMAL] as PackedVector3Array).size() > 0
	var mesh_normals: PackedVector3Array = arrays[Mesh.ARRAY_NORMAL] if has_normals else PackedVector3Array()

	var indices: PackedInt32Array
	if arrays[Mesh.ARRAY_INDEX] != null:
		indices = arrays[Mesh.ARRAY_INDEX]
	else:
		# No index buffer — vertices are already in triangle order
		indices = PackedInt32Array()
		for k in range(verts.size()):
			indices.append(k)

	# Check for UVs (invariant across all triangles)
	var has_uvs := arrays[Mesh.ARRAY_TEX_UV] != null and (arrays[Mesh.ARRAY_TEX_UV] as PackedVector2Array).size() > 0
	var uvs: PackedVector2Array = arrays[Mesh.ARRAY_TEX_UV] if has_uvs else PackedVector2Array()

	var tri_count := indices.size() / 3
	var culled_count := 0

	for t: int in range(tri_count):
		var idx0 := indices[t * 3]
		var idx1 := indices[t * 3 + 1]
		var idx2 := indices[t * 3 + 2]

		var v0: Vector3 = verts[idx0]
		var v1: Vector3 = verts[idx1]
		var v2: Vector3 = verts[idx2]

		# Compute face normal in local mesh space
		var face_normal: Vector3
		if has_normals:
			# Use average of vertex normals (for flat-shaded BoxMesh, all 3 are identical)
			face_normal = ((mesh_normals[idx0] + mesh_normals[idx1] + mesh_normals[idx2]) / 3.0).normalized()
		else:
			face_normal = (v1 - v0).cross(v2 - v0).normalized()

		# Check if this face normal matches any blocked direction
		var is_blocked := false
		for blocked: Vector3 in blocked_normals:
			if face_normal.dot(blocked) > NORMAL_DOT_THRESHOLD:
				is_blocked = true
				break

		if is_blocked:
			culled_count += 1
			continue

		# Transform vertices and normals to assembly-local space
		var tv0: Vector3 = xform * v0
		var tv1: Vector3 = xform * v1
		var tv2: Vector3 = xform * v2
		# Transform normals using the basis (rotation only, no translation)
		var xform_basis: Basis = xform.basis
		var tn: Vector3
		if has_normals:
			tn = (xform_basis * mesh_normals[idx0]).normalized()
		else:
			tn = (tv1 - tv0).cross(tv2 - tv0).normalized()

		st.set_normal(tn)
		if has_uvs:
			st.set_uv(uvs[idx0])
		st.add_vertex(tv0)

		if has_normals:
			tn = (xform_basis * mesh_normals[idx1]).normalized()
		st.set_normal(tn)
		if has_uvs:
			st.set_uv(uvs[idx1])
		st.add_vertex(tv1)

		if has_normals:
			tn = (xform_basis * mesh_normals[idx2]).normalized()
		st.set_normal(tn)
		if has_uvs:
			st.set_uv(uvs[idx2])
		st.add_vertex(tv2)

	return culled_count


## Does surface 0 of `mesh` carry UVs?
##
## SurfaceTool.generate_tangents() raises "UVs are required to generate tangents"
## and produces an invalid commit if any appended surface lacks them. Checking up
## front is cheaper than losing a merged group to a failed commit — and a failed
## commit is invisible geometry with live collision, which is exactly the class of
## defect that got whole block categories banned from merging.
## Stable 0..1 value from a string. String.hash() is a fixed integer hash in the
## engine, so this is deterministic across runs, machines and platforms — which
## it has to be, because the result is baked into the compiled world cache and a
## drifting seed would rewrite every .scn on every compile.
static func _string_seed(s: String) -> float:
	# absi() before the modulo: GDScript's % keeps the sign of the dividend, so a
	# negative hash would yield a negative seed that the 8-bit colour channel
	# silently clamps to 0 — every affected block sharing one tint. Identity for
	# the non-negative values String.hash() actually returns, so seeds and any
	# existing bake are unchanged by it.
	return float(absi(s.hash()) % 65536) / 65535.0


## Per-block seed, keyed on the block's own geometry: local position and size,
## both quantised to the millimetre so float noise cannot shift a seed between
## compiles.
##
## Deliberately NOT keyed on block_id. `Block.ensure_id()` seeds ids with
## Time.get_ticks_msec(), and it is the id path `BlockFile` actually uses for
## JSON-loaded blocks (block_file.gd:331, :491 — `ensure_stable_id()` exists but
## is not wired in), so an id-derived seed would hand the same world a different
## palette on every bake and give two developers' caches different colours.
##
## Position at millimetre precision is a per-block IDENTITY, not the 0.5m
## spatial BUCKET that caused GC-39b: hashing decorrelates, so blocks 60mm apart
## get unrelated seeds instead of sharing a cell. Two blocks identical in both
## position and size would share a tint, which is harmless — they are congruent.
static func _block_seed(block) -> float:
	var p: Vector3 = block.get_meta("local_position", block.position)
	var d: Vector3 = block.mesh_size if block.mesh_size != Vector3.ZERO else block.collision_size
	return _string_seed("%d|%d|%d|%d|%d|%d" % [
		int(roundf(p.x * 1000.0)),
		int(roundf(p.y * 1000.0)),
		int(roundf(p.z * 1000.0)),
		int(roundf(d.x * 1000.0)),
		int(roundf(d.y * 1000.0)),
		int(roundf(d.z * 1000.0)),
	])


## A block's real world-space extents in metres.
##
## The authored vector is NOT extents for round shapes: BlockBuilder feeds
## dims.x to top_radius/radius and dims.y to height, and a sphere is authored
## [radius, height, 0]. Reading those as sizes halves every sphere and cylinder,
## and a structural zero read as "0m thick" would suppress variation on every
## sphere in the world.
static func _block_extents(block) -> Vector3:
	var dims: Vector3 = block.mesh_size if block.mesh_size != Vector3.ZERO else block.collision_size
	match block.collision_shape:
		BlockCategories.SHAPE_SPHERE, BlockCategories.SHAPE_CYLINDER, BlockCategories.SHAPE_CAPSULE:
			var height: float = dims.y if dims.y > 0.0001 else dims.x * 2.0
			return Vector3(dims.x * 2.0, height, dims.x * 2.0)
		_:
			return dims


## The dimension the screen-size gate judges a block by: its MIDDLE extent.
##
## Not the smallest. A block's visible face is bounded by its two LARGEST
## extents, so the short side of the face you are actually looking at is the
## middle one. Gating on min() judges a 2 x 0.2 x 3m wall panel as a 0.2m
## sliver even though it presents a 2x3m face, and measured across the hub's
## procedural blocks that is the difference between a median gate dimension of
## 0.11m (tint gone at 7.3m — useless) and 0.20m. A needle thin on two axes
## still has a small middle extent and is still correctly suppressed.
static func _block_gate_dim(block) -> float:
	var e := _block_extents(block)
	var nonzero: Array[float] = []
	for i: int in range(3):
		if e[i] > 0.0001:
			nonzero.append(e[i])
	if nonzero.is_empty():
		return 0.5
	nonzero.sort()
	# size 3 -> middle, size 2 -> larger, size 1 -> the only one.
	return nonzero[nonzero.size() / 2]


## Smallest scale component of a basis — the conservative reading of how much a
## transform shrinks the geometry under it.
static func _min_scale(b: Basis) -> float:
	var s := b.get_scale()
	return maxf(minf(s.x, minf(s.y, s.z)), 0.0001)


## Pack one entry's seed data into the vertex colour documented at the top.
##
## The size channel is stored as sqrt(size / SEED_SIZE_REF) and decoded by
## squaring. Vertex colour is 8-bit, and a linear 0-4m ramp spends most of its
## 256 steps on sizes the gate does not care about while quantising a 6cm block
## to 4.7cm — a 22% error on precisely the small end the gate exists to judge.
## The square curve puts the resolution where the decision is made.
##
## EVERY CHANNEL MUST BE PLACEMENT-INVARIANT. The compiler's mesh dedup keys its
## buckets on surface_get_arrays(), which now includes ARRAY_COLOR, so any
## channel that differs between two placements of the same assembly becomes the
## sole reason their meshes cannot collapse. An earlier revision keyed the green
## channel on the merge root's NODE NAME — and sibling placements get
## auto-uniquified names (x_root, x_root2), which would have defeated the dedup
## pass measured at 13,391 duplicate meshes / 242MB on frog_town alone. The seed
## is hashed from assembly-LOCAL position and size for the same reason.
static func _seed_color(entry: Dictionary) -> Color:
	var size_norm := clampf(float(entry.get("gate_dim", 0.5)) / SEED_SIZE_REF, 0.0, 1.0)
	return Color(float(entry.get("seed", 0.5)), 0.0, sqrt(size_norm), 0.0)


## Decode the size channel back to metres. The shader does this inline; keep the
## two in step, and never let a caller open-code the curve.
static func decode_size(channel: float) -> float:
	return channel * channel * SEED_SIZE_REF


## Write the per-span seed colours onto a committed merged surface.
##
## Rebuilds the surface from its own arrays with ARRAY_COLOR added. The spans
## must account for exactly the committed vertex count — if they do not, the
## surface is returned UNTOUCHED rather than stamped with a shifted mapping,
## because a misaligned stamp would tint blocks with their neighbour's seed and
## look like a rendering bug rather than a merge bug. Losing the variation is
## visible only as flatness; corrupting it is visible as wrong colour.
static func _stamp_seeds(
	mesh: ArrayMesh, span_counts: PackedInt32Array, span_colors: PackedColorArray,
	span_tints: PackedColorArray = PackedColorArray(),
	force_custom0: bool = false
) -> ArrayMesh:
	if mesh == null or mesh.get_surface_count() == 0 or span_counts.is_empty():
		return mesh

	var expected := 0
	for c: int in span_counts:
		expected += c
	var committed := mesh.surface_get_array_len(0)
	if expected != committed:
		push_warning(
			"[BlockMeshMerger] GC-93 seed stamp skipped: %d span vertices vs %d committed"
			% [expected, committed])
		return mesh

	var colors := PackedColorArray()
	for i: int in range(span_counts.size()):
		var chunk := PackedColorArray()
		chunk.resize(span_counts[i])
		chunk.fill(span_colors[i])
		colors.append_array(chunk)

	var arrays: Array = mesh.surface_get_arrays(0)
	arrays[Mesh.ARRAY_COLOR] = colors
	# GC-91 tint stamp → ARRAY_CUSTOM0 as one packed float (TINT_FORMAT, 4
	# bytes/vertex). Only written when at least one span is tinted (or when
	# force_custom0 is true for destructible scorch painting); an all-untinted
	# untracked surface pays nothing and the shader reads 0 (= "use the
	# tint_color uniform") for its missing attribute on every renderer.
	var fmt_flags: int = 0
	if span_tints.size() == span_counts.size():
		var any_tint := force_custom0
		if not any_tint:
			for t: Color in span_tints:
				if t.a > 0.5:
					any_tint = true
					break
		if any_tint:
			# ARRAY_CUSTOM0 as R_FLOAT must be a PackedFloat32Array of ONE float
			# per vertex — any other packed type makes add_surface_from_arrays
			# fail SILENTLY (0 surfaces), which the surfaceless-mesh guard below
			# would then quietly turn into "no tint stamp".
			var packed := PackedFloat32Array()
			for i: int in range(span_counts.size()):
				var t: Color = span_tints[i]
				var span := PackedFloat32Array()
				span.resize(span_counts[i])
				span.fill(pack_tint(t) if t.a > 0.5 else 0.0)
				packed.append_array(span)
			arrays[Mesh.ARRAY_CUSTOM0] = packed
			fmt_flags = TINT_FORMAT << Mesh.ARRAY_FORMAT_CUSTOM0_SHIFT
	var stamped := ArrayMesh.new()
	stamped.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, arrays, [], {}, fmt_flags)
	# Never hand back a surfaceless mesh. If add_surface_from_arrays ever fails,
	# returning `stamped` would put an EMPTY mesh on the merged instance while
	# every collision body survives — this repo's documented invisible-but-solid
	# failure, and the reason whole block categories were once banned from
	# merging. Falling back to the unstamped original costs only the variation.
	if stamped.get_surface_count() == 0:
		push_warning("[BlockMeshMerger] GC-93 seed stamp produced no surface; keeping unstamped mesh")
		return mesh
	var mat := mesh.surface_get_material(0)
	if mat != null:
		stamped.surface_set_material(0, mat)
	return stamped


## Surface 0's UV presence, vertex count, and index count, from a single arrays fetch.
##
## `Mesh` exposes surface_get_arrays() but NOT surface_get_array_len() — that is
## declared on ArrayMesh, and a block's visual is a PrimitiveMesh (BoxMesh,
## CylinderMesh, …). Reading the length off the vertex array is the portable way
## to ask a Mesh how many vertices it has.
static func _surface_info(mesh: Mesh) -> Dictionary:
	var info := {"has_uv": false, "vert_count": 0, "idx_count": 0}
	if mesh == null or mesh.get_surface_count() == 0:
		return info
	var arrays: Array = mesh.surface_get_arrays(0)
	if arrays.is_empty():
		return info
	if arrays.size() > Mesh.ARRAY_TEX_UV and arrays[Mesh.ARRAY_TEX_UV] != null:
		info["has_uv"] = (arrays[Mesh.ARRAY_TEX_UV] as PackedVector2Array).size() > 0
	if arrays[Mesh.ARRAY_VERTEX] != null:
		info["vert_count"] = (arrays[Mesh.ARRAY_VERTEX] as PackedVector3Array).size()
	if arrays.size() > Mesh.ARRAY_INDEX and arrays[Mesh.ARRAY_INDEX] != null:
		info["idx_count"] = (arrays[Mesh.ARRAY_INDEX] as PackedInt32Array).size()
	return info


static func _surface_has_uv(mesh: Mesh) -> bool:
	if mesh == null or mesh.get_surface_count() == 0:
		return false
	var arrays: Array = mesh.surface_get_arrays(0)
	if arrays.is_empty() or arrays.size() <= Mesh.ARRAY_TEX_UV:
		return false
	var uv = arrays[Mesh.ARRAY_TEX_UV]
	return uv != null and (uv as PackedVector2Array).size() > 0


# =========================================================================
# Runtime Destructible Mesh Operations (Hole Punching, Scorching, Restore)
# =========================================================================

## Record per-block vertex/index spans on `asm_root` (META_DESTRUCT_INDEX) and
## CPU surface buffers on `merged_inst` (META_DESTRUCT_BUFFERS) for O(local)
## runtime hiding, scorching, and instant full restore without rebuilding blocks.
##
## `lazy`: keep no CPU copy until an edit first touches the surface (`_ensure_buffer`, from
## `_batch_work_for`, reads it back from the mesh then, before anything is written), and drop
## it again once `restore_all` has put the original back. A world of many chunks that a blast
## touches a few of at a time then holds copies of those few: a game's 1,620-chunk arena kept
## ~710 MB of copies it mostly never edited, which ran a phone out of memory (2026-12-15).
static func _register_tracked_mesh(
	asm_root: Node3D,
	merged_inst: MeshInstance3D,
	span_ids: Array[String],
	span_counts: PackedInt32Array,
	span_idx_counts: PackedInt32Array,
	span_centers: Array[Vector3],
	attached: bool = false,
	lazy: bool = false
) -> void:
	var am := merged_inst.mesh as ArrayMesh
	if am == null or am.get_surface_count() == 0:
		return
	var arrays: Array = []
	var n_verts: int = 0
	var n_indices: int = 0
	if lazy:
		n_verts = am.surface_get_array_len(0)
		n_indices = am.surface_get_array_index_len(0)
	else:
		arrays = am.surface_get_arrays(0)
		if arrays.is_empty() or arrays[Mesh.ARRAY_VERTEX] == null:
			return
		n_verts = (arrays[Mesh.ARRAY_VERTEX] as PackedVector3Array).size()
		if arrays.size() > Mesh.ARRAY_INDEX and arrays[Mesh.ARRAY_INDEX] != null:
			n_indices = (arrays[Mesh.ARRAY_INDEX] as PackedInt32Array).size()

	var expected_v := 0
	for vc: int in span_counts:
		expected_v += vc
	if n_verts <= 0 or expected_v != n_verts:
		push_warning("[BlockMeshMerger] Tracked span mismatch: %d vs %d vertices" % [expected_v, n_verts])
		return

	var expected_i := 0
	for ic: int in span_idx_counts:
		expected_i += ic
	var use_exact_idx_spans: bool = n_indices > 0 and expected_i == n_indices

	var surf_buf := {
		"material": am.surface_get_material(0),
		"hidden_blocks": {},
		"scorch_levels": {},
		"tint_overlay": {},
		"spans": {},
	}
	if lazy:
		surf_buf["lazy"] = true
	else:
		_fill_buffer(surf_buf, arrays)
	merged_inst.set_meta(META_DESTRUCT_BUFFERS, [surf_buf])
	_index_tracked_spans(asm_root, merged_inst, surf_buf, span_ids, span_counts, span_idx_counts,
		span_centers, attached, use_exact_idx_spans)


## The CPU copy an edit works on, from the surface's arrays as read back from its mesh.
static func _fill_buffer(surf_buf: Dictionary, arrays: Array) -> void:
	var verts: PackedVector3Array = arrays[Mesh.ARRAY_VERTEX]
	var indices := PackedInt32Array()
	if arrays.size() > Mesh.ARRAY_INDEX and arrays[Mesh.ARRAY_INDEX] != null:
		indices = arrays[Mesh.ARRAY_INDEX]

	var colors := PackedColorArray()
	if arrays.size() > Mesh.ARRAY_COLOR and arrays[Mesh.ARRAY_COLOR] != null:
		colors = arrays[Mesh.ARRAY_COLOR]
	if colors.size() != verts.size():
		colors = PackedColorArray()
		colors.resize(verts.size())
		colors.fill(Color.WHITE)

	var custom0 := PackedFloat32Array()
	var fmt_flags: int = 0
	if arrays.size() > Mesh.ARRAY_CUSTOM0 and arrays[Mesh.ARRAY_CUSTOM0] != null:
		custom0 = arrays[Mesh.ARRAY_CUSTOM0]
	if custom0.size() == verts.size() and not custom0.is_empty():
		fmt_flags = TINT_FORMAT << Mesh.ARRAY_FORMAT_CUSTOM0_SHIFT
	else:
		custom0 = PackedFloat32Array()
		custom0.resize(verts.size())
		custom0.fill(0.0)
		fmt_flags = TINT_FORMAT << Mesh.ARRAY_FORMAT_CUSTOM0_SHIFT

	surf_buf["vertices"] = verts.duplicate()
	surf_buf["orig_vertices"] = verts.duplicate()
	surf_buf["indices"] = indices.duplicate()
	surf_buf["orig_indices"] = indices.duplicate()
	surf_buf["colors"] = colors.duplicate()
	surf_buf["orig_colors"] = colors.duplicate()
	surf_buf["custom0"] = custom0.duplicate()
	surf_buf["orig_custom0"] = custom0.duplicate()
	surf_buf["arrays"] = arrays
	surf_buf["fmt_flags"] = fmt_flags


## A lazy buffer's CPU copy, read back from the mesh the first time an edit needs it (the mesh
## then still holds the original). False when the mesh has nothing to read.
static func _ensure_buffer(mi: MeshInstance3D, s_idx: int, buf: Dictionary) -> bool:
	_copy_seq += 1
	buf["touch"] = _copy_seq
	if not buf.get("lazy", false):
		return true
	var am := mi.mesh as ArrayMesh
	if am == null or s_idx >= am.get_surface_count():
		return false
	var arrays: Array = am.surface_get_arrays(s_idx)
	if arrays.is_empty() or arrays[Mesh.ARRAY_VERTEX] == null:
		return false
	_fill_buffer(buf, arrays)
	if not buf.get("listed", false):  # still listed when restore_all released it and release_copies has not pruned yet
		buf["listed"] = true
		_lazy_copies.append([weakref(mi), s_idx])
		if _lazy_copies.size() >= _prune_at:
			_prune_dead_copies()
	# Normals and tangents are only for a rebuild (_commit_surface_buffer), and no edit changes them, so the mesh
	# keeps the only copy: 28 of a surface's ~95 bytes a vertex.
	arrays[Mesh.ARRAY_NORMAL] = null
	arrays[Mesh.ARRAY_TANGENT] = null
	buf["normals_on_mesh"] = true
	buf.erase("lazy")
	buf["lazy_origin"] = true
	return true


## Drop a lazy buffer's CPU copy once its mesh holds the original again.
static func _release_buffer(buf: Dictionary) -> void:
	for k in ["vertices", "orig_vertices", "indices", "orig_indices", "colors", "orig_colors",
			"custom0", "orig_custom0", "arrays", "fmt_flags", "pending_hide", "layout", "normals_on_mesh"]:
		buf.erase(k)
	buf.erase("lazy_origin")
	buf["lazy"] = true


## Every lazy surface holding a CPU copy (`_ensure_buffer` adds it; release_copies prunes), in the order they filled:
## [weakref(mesh instance), surface index]. Weak, so a world freed with copies still in it frees them: a strong
## reference here kept every edited chunk's arrays of a match left mid-round until the process quit.
static var _lazy_copies: Array = []
## _ensure_buffer drops entries whose mesh is gone when the list reaches this size (then twice what is left).
static var _prune_at: int = 1024
## Stamps each edit's buffers (`touch`): release_copies keeps the most recently edited.
static var _copy_seq: int = 0


## Keep at most `keep` lazy surfaces' CPU copies, the most recently edited, across every tracked world in the process,
## and drop the rest. Returns how many were dropped.
##
## A copy with no edit on it goes as restore_all would drop it. One whose surface has edits (hidden, scorched or tinted
## blocks) takes the surface's originals with it (`originals_lost`): the mesh keeps the edits, a later edit reads them
## back from it, but restore_all can no longer undo them and leaves such a surface alone. So a caller that drops edited
## copies reloads those meshes itself before restore_all (`originals_lost(root)` says whether it must). For a world whose
## meshes can be loaded again (a baked one) and whose edits must not cost more memory the longer it is played: a game's
## 1,620-chunk arena filled ~8 MB of copies a blast and ran an iPhone out of memory in under two minutes (2026-12-15).
static func release_copies(keep: int) -> int:
	if _lazy_copies.size() <= maxi(keep, 0):
		return 0  # nothing to drop: every frame of a capped world that did not edit anything new
	var live: Array = []  # [touch, buf, entry]
	for e: Array in _lazy_copies:
		var buf: Dictionary = _listed_buffer(e)
		if buf.is_empty():
			continue
		if not buf.get("lazy_origin", false):
			buf.erase("listed")  # released elsewhere (restore_all)
			continue
		live.append([int(buf.get("touch", 0)), buf, e])
	_lazy_copies = []
	if live.size() > keep:
		live.sort_custom(func(a: Array, b: Array) -> bool: return int(a[0]) < int(b[0]))
	var drop: int = live.size() - maxi(keep, 0)
	var dropped := 0
	for rec: Array in live:
		var buf: Dictionary = rec[1]
		# A tint overlay (clear_tint_overlay) needs its originals until it is cleared: such a copy stays.
		if dropped < drop and (buf.get("tint_overlay", {}) as Dictionary).is_empty():
			if not (buf["hidden_blocks"] as Dictionary).is_empty() or not (buf["scorch_levels"] as Dictionary).is_empty():
				buf["originals_lost"] = true
			_release_buffer(buf)
			buf.erase("listed")
			dropped += 1
		else:
			_lazy_copies.append(rec[2])
	return dropped


## The buffer a _lazy_copies entry names, or {} when its mesh is gone (and its copy with it).
static func _listed_buffer(e: Array) -> Dictionary:
	var obj: Object = (e[0] as WeakRef).get_ref()
	if obj == null or not obj.has_meta(META_DESTRUCT_BUFFERS):
		return {}
	var bufs: Array = obj.get_meta(META_DESTRUCT_BUFFERS)
	var s_idx: int = int(e[1])
	return bufs[s_idx] if s_idx < bufs.size() else {}


static func _prune_dead_copies() -> void:
	var kept: Array = []
	for e: Array in _lazy_copies:
		if not _listed_buffer(e).is_empty():
			kept.append(e)
	_lazy_copies = kept
	_prune_at = maxi(1024, kept.size() * 2)


## Whether any tracked surface under `root` lost its originals to release_copies: restore_all cannot undo its edits.
static func originals_lost(root: Node) -> bool:
	var stack: Array[Node] = [root]
	while not stack.is_empty():
		var n: Node = stack.pop_back()
		if n is MeshInstance3D and n.has_meta(META_DESTRUCT_BUFFERS):
			for buf: Dictionary in n.get_meta(META_DESTRUCT_BUFFERS):
				if buf.get("originals_lost", false):
					return true
		for child in n.get_children():
			stack.append(child)
	return false


static func _index_tracked_spans(asm_root: Node3D, merged_inst: MeshInstance3D, surf_buf: Dictionary,
		span_ids: Array[String], span_counts: PackedInt32Array, span_idx_counts: PackedInt32Array,
		span_centers: Array[Vector3], attached: bool, use_exact_idx_spans: bool) -> void:
	var index: Dictionary = asm_root.get_meta(META_DESTRUCT_INDEX, {})
	var spans_map: Dictionary = surf_buf["spans"]
	var v_cursor := 0
	var i_cursor := 0
	for k in range(span_counts.size()):
		var v_cnt: int = span_counts[k]
		var i_cnt: int = span_idx_counts[k] if use_exact_idx_spans else 0
		var bid: String = span_ids[k] if k < span_ids.size() else ""
		var ctr: Vector3 = span_centers[k] if k < span_centers.size() else Vector3.ZERO
		if not bid.is_empty():
			if not index.has(bid):
				index[bid] = []
			var rec := {
				"mesh": merged_inst,
				"surface": 0,
				"v_start": v_cursor,
				"v_count": v_cnt,
				"i_start": i_cursor if use_exact_idx_spans else -1,
				"i_count": i_cnt,
				"center": ctr,
			}
			if attached:
				rec["attached"] = true
			(index[bid] as Array).append(rec)
			if not spans_map.has(bid):
				spans_map[bid] = []
			(spans_map[bid] as Array).append({"v_start": v_cursor, "v_count": v_cnt})
		v_cursor += v_cnt
		if use_exact_idx_spans:
			i_cursor += i_cnt

	asm_root.set_meta(META_DESTRUCT_INDEX, index)


## Hide one or more tracked blocks in merged meshes under `root` by degenerating
## their triangles (collapsing vertices + zeroing index ranges) and committing
## each affected surface once. Accepts Array[String], Array, PackedStringArray,
## or Dictionary (keys used as block IDs). Returns number of blocks hidden.
static func hide_blocks(root: Node, block_ids) -> int:
	if root == null:
		return 0
	var ids: Array[String] = _normalize_block_ids(block_ids)
	if ids.is_empty():
		return 0

	var indices := _collect_destruct_indices(root)
	if indices.is_empty():
		return 0
	return _apply_batch(indices, ids, {}, {})[_BATCH_HIDDEN]


## Darken/scorch surviving tracked blocks around a blast crater in-place.
## `targets` may be EITHER:
##   - Dictionary mapping `block_id: String -> amount: float` (0..0.85), OR
##   - Array / PackedStringArray of block IDs, all scorched by `intensity`.
## Darkens both ARRAY_COLOR and packed ARRAY_CUSTOM0 tint so charring is visible
## on both custom shaders (CUSTOM0 tint) and StandardMaterial3D (vertex COLOR).
## A block under a live tint overlay (Stress Vision) has its scorch RECORDED, so
## clear_tint_overlay() brings it back, and is not repainted now.
## Returns number of blocks scorched.
static func scorch_blocks(root: Node, targets, intensity: float = 0.5) -> int:
	if root == null:
		return 0

	var scorch_map: Dictionary = {}
	if targets is Dictionary:
		for k in (targets as Dictionary):
			var amt: float = clampf(float((targets as Dictionary)[k]), 0.0, 0.85)
			if amt > 0.001:
				scorch_map[str(k)] = amt
	elif targets is Array or targets is PackedStringArray:
		var clamped := clampf(intensity, 0.0, 0.85)
		if clamped > 0.001:
			for item in targets:
				var bid := str(item)
				if not bid.is_empty():
					scorch_map[bid] = clamped
	else:
		return 0

	if scorch_map.is_empty():
		return 0

	var indices := _collect_destruct_indices(root)
	if indices.is_empty():
		return 0
	return _apply_batch(indices, [], scorch_map, {})[_BATCH_SCORCHED]


## Apply a temporary per-block vertex tint overlay (e.g. live Stress Vision
## heatmap) in-place across tracked merged meshes under `root`.
## `block_colors`: Dictionary mapping `block_id: String -> Color`.
## Preserves `orig_colors`, `orig_custom0`, and active `scorch_levels` so
## `clear_tint_overlay(root)` cleanly restores original appearance + scorch.
## Returns number of blocks tinted.
static func tint_blocks(root: Node, block_colors: Dictionary) -> int:
	if root == null or block_colors.is_empty():
		return 0

	var indices := _collect_destruct_indices(root)
	if indices.is_empty():
		return 0
	return _apply_batch(indices, [], {}, block_colors)[_BATCH_TINTED]


## Single-pass batched update for hide + scorch + tint overlay across tracked
## merged meshes. Mutates each affected surface buffer in memory and commits
## every dirty surface EXACTLY ONCE (eliminating redundant GPU surface rebuilds
## when hiding crater blocks, scorching rim blocks, and updating Stress Vision
## on the same blast or fracture wave).
##
## `indices` is what collect_destruct_indices(root) returns. Finding it walks every
## node under `root`, which costs more than the edit itself on a small blast, so a
## caller that edits the same world many times collects it once and passes it in.
## Leave it empty and it is collected here. Returns the number of surfaces rebuilt.
static func apply_batch_updates(
	root: Node,
	hide_ids: Array = [],
	scorch_map: Dictionary = {},
	tint_map: Dictionary = {},
	indices: Array[Dictionary] = []
) -> int:
	if hide_ids.is_empty() and scorch_map.is_empty() and tint_map.is_empty():
		return 0
	if indices.is_empty():
		if root == null:
			return 0
		indices = _collect_destruct_indices(root)
		if indices.is_empty():
			return 0
	return _apply_batch(indices, hide_ids, scorch_map, tint_map)[_BATCH_DIRTY]


## Every destruct index under `root`: one Dictionary per merged assembly root,
## `block_id -> Array` of span records. The Dictionaries are the live ones (a mesh
## tracked later under the same assembly root shows up in them), so the result stays
## good until a NEW merged root is added under `root` or one is freed.
static func collect_destruct_indices(root: Node) -> Array[Dictionary]:
	if root == null:
		return []
	return _collect_destruct_indices(root)


## Blocks filed by surface buffer for a paint spread over frames (BlockDestructionSystem
## "scorch_budget_usec"): [needs_readback: bool, block ids (as given)] per buffer, in first-seen
## order. A lazy buffer has no CPU copy yet and is read back from the GPU before its first edit
## (_ensure_buffer), which on a phone's GL driver waits for every frame in flight: that is the
## expensive part, so the caller can do the cheap groups first and at most one read back a frame.
##
## A block with any lazy paintable span is filed under its first lazy buffer (needs_readback = true)
## rather than its first eager buffer, so eager-only blocks in a shared buffer stay cheap and
## multi-buffer blocks with distinct lazy secondary buffers stay in separate dear groups. Because
## apply_batch_updates operates at block granularity, a single block whose own spans touch 2+
## distinct lazy buffers will still read back each of those lazy buffers when painted. Blocks with
## no live paintable span are omitted.
static func group_blocks_by_buffer(block_ids: Array, indices: Array[Dictionary]) -> Array:
	var groups: Dictionary = {}
	var order: Array = []
	for bid_var in block_ids:
		var bid := str(bid_var)
		if bid.is_empty():
			continue
		var first_key: String = ""
		var lazy_key: String = ""
		for index: Dictionary in indices:
			var recs = index.get(bid)
			if recs == null:
				continue
			for rec: Dictionary in (recs as Array):
				if rec.has("attached") and int(rec["v_count"]) > attached_paint_max_verts:
					continue
				var mi_v: Variant = rec.get("mesh")
				if typeof(mi_v) != TYPE_OBJECT or not is_instance_valid(mi_v):
					continue
				var mi := mi_v as MeshInstance3D
				if mi == null or not mi.has_meta(META_DESTRUCT_BUFFERS):
					continue
				var bufs: Array = mi.get_meta(META_DESTRUCT_BUFFERS)
				var s_idx: int = int(rec.get("surface", 0))
				if s_idx < 0 or s_idx >= bufs.size():
					continue
				var k: String = "%d:%d" % [mi.get_instance_id(), s_idx]
				if first_key.is_empty():
					first_key = k
				if lazy_key.is_empty() and bool((bufs[s_idx] as Dictionary).get("lazy", false)):
					lazy_key = k
		if first_key.is_empty():
			continue
		var lazy: bool = not lazy_key.is_empty()
		var key: String = lazy_key if lazy else first_key
		var g: Variant = groups.get(key)
		if g == null:
			g = [lazy, []]
			groups[key] = g
			order.append(key)
		((g as Array)[1] as Array).append(bid_var)
	var out: Array = []
	for k in order:
		out.append(groups[k])
	return out


# What _apply_batch() returns, by slot.
const _BATCH_DIRTY := 0     # surfaces rebuilt
const _BATCH_HIDDEN := 1    # blocks newly hidden
const _BATCH_SCORCHED := 2  # blocks whose scorch level was recorded
const _BATCH_TINTED := 3    # blocks given a tint overlay


## The one implementation behind hide_blocks / scorch_blocks / tint_blocks /
## apply_batch_updates.
##
## Pass 1 finds each block's spans and files them under the surface buffer they live
## in. Pass 2 takes one buffer at a time: it pulls that buffer's arrays into locals
## ONCE, edits every span, writes them back once and rebuilds the surface once. (A
## packed array read out of a Dictionary shares its storage until the first write, so
## reading it per block copied the whole chunk's array per block.)
##
## Within a buffer the order is hide, then scorch, then tint, which is the order the
## three passes always ran in: a block hidden by this call is not scorched or tinted,
## and a block tinted by this call keeps its scorch on record without being repainted.
##
## Scorch and tint derive a vertex's new colour from its ORIGINAL one. A block's
## original colour and packed tint are almost always the same on every vertex (the
## per-block seed and the per-block tint). Such a span is "flat" (_span_is_flat,
## remembered on its record): one colour is computed and written to every vertex.
## Any other span recomputes only when the original changes from one vertex to the
## next. Both give exactly what computing every vertex gives.
static func _apply_batch(
	indices: Array[Dictionary],
	hide_ids: Array,
	scorch_map: Dictionary,
	tint_map: Dictionary
) -> PackedInt32Array:
	var works: Dictionary = {}  # surface key -> [mesh, surface, buf, hide recs, scorch items, tint items]
	var hidden_set: Dictionary = {}
	var t_file := Time.get_ticks_usec()
	var us_hide := 0
	var us_paint := 0
	var us_upload := 0
	var us_rebuild := 0
	var n_hide_spans := 0
	var n_paint_spans := 0
	var n_paint_verts := 0

	# --- Pass 1: file every span under its surface buffer --------------------
	for bid_var in hide_ids:
		var bid := str(bid_var)
		if bid.is_empty():
			continue
		var fresh: Array = []  # buffers this block was hidden in by THIS call
		for index: Dictionary in indices:
			var recs = index.get(bid)
			if recs == null:
				continue
			for rec: Dictionary in (recs as Array):
				var w = _batch_work_for(rec, works)
				if w == null:
					continue
				var hidden_map: Dictionary = (w[2] as Dictionary)["hidden_blocks"]
				if hidden_map.has(bid):
					# Hidden before this call: nothing to do. Hidden a moment ago by an
					# earlier span of the same block: this span goes too.
					var mine := false
					for f in fresh:
						if is_same(f, w):
							mine = true
							break
					if not mine:
						continue
				else:
					hidden_map[bid] = true
					hidden_set[bid] = true
					fresh.append(w)
				(w[3] as Array).append(rec)

	for bid_var in scorch_map:
		var bid := str(bid_var)
		var req_amt: float = clampf(float(scorch_map[bid_var]), 0.0, 0.85)
		if bid.is_empty() or req_amt <= 0.001:
			continue
		var over_tinted: bool = tint_map.has(bid)
		for index: Dictionary in indices:
			var recs = index.get(bid)
			if recs == null:
				continue
			for rec: Dictionary in (recs as Array):
				if rec.has("attached") and int(rec["v_count"]) > attached_paint_max_verts:
					continue
				var w = _batch_work_for(rec, works)
				if w == null:
					continue
				var sc: Array = w[4]
				sc.append(bid)
				sc.append(rec)
				sc.append(req_amt)
				sc.append(over_tinted)

	for bid_var in tint_map:
		var bid := str(bid_var)
		var col_val = tint_map[bid_var]
		if bid.is_empty() or not (col_val is Color):
			continue
		for index: Dictionary in indices:
			var recs = index.get(bid)
			if recs == null:
				continue
			for rec: Dictionary in (recs as Array):
				if rec.has("attached") and int(rec["v_count"]) > attached_paint_max_verts:
					continue
				var w = _batch_work_for(rec, works)
				if w == null:
					continue
				var tn: Array = w[5]
				tn.append(bid)
				tn.append(rec)
				tn.append(col_val)

	# --- Pass 2: one buffer at a time ----------------------------------------
	var char_tint := Color(0.10, 0.08, 0.07, 1.0)
	var scorched_set: Dictionary = {}
	var tinted_set: Dictionary = {}
	var dirty_count := 0

	var in_place_ok: bool = _use_region_edits()
	var us_file: int = Time.get_ticks_usec() - t_file
	for wkey in works:
		var w: Array = works[wkey]
		var t0 := Time.get_ticks_usec()
		var buf: Dictionary = w[2]
		var hidden_map: Dictionary = buf["hidden_blocks"]
		var dirty := false
		# In place: only the bytes that changed go to the GPU. Otherwise (the headless
		# renderer, a format _region_layout_of does not know) the surface is rebuilt.
		var am: ArrayMesh = (w[0] as MeshInstance3D).mesh as ArrayMesh
		var lay: Dictionary = _region_layout_of(am, buf) if (in_place_ok and int(w[1]) == 0) else {}
		var in_place: bool = not lay.is_empty()
		var rebuild := false

		# 1. Hide: collapse the block's vertices, which leaves every one of its triangles
		# empty. In place that is an upload of zeros per run of spans (_hide_in_place);
		# otherwise the tracked arrays are edited here, index range included, and the
		# surface rebuilt.
		var hide_recs: Array = w[3]
		if not hide_recs.is_empty() and in_place and _hide_in_place(am, buf, hide_recs):
			dirty = true
		elif not hide_recs.is_empty():
			var verts: PackedVector3Array = buf["vertices"]
			var idxs: PackedInt32Array = buf["indices"]
			# Let go of the Dictionary's hold on the arrays: with one owner the writes
			# below edit them where they are, instead of copying the whole chunk first.
			buf["vertices"] = PackedVector3Array()
			buf["indices"] = PackedInt32Array()
			var n_v: int = verts.size()
			var n_i: int = idxs.size()
			for rec: Dictionary in hide_recs:
				var v_start: int = int(rec["v_start"])
				var v_end: int = mini(v_start + int(rec["v_count"]), n_v)
				for vi in range(v_start, v_end):
					verts[vi] = Vector3.ZERO
				var i_start: int = int(rec.get("i_start", -1))
				var i_count: int = int(rec.get("i_count", 0))
				if i_start >= 0 and i_count > 0 and n_i > 0:
					var i_end: int = mini(i_start + i_count, n_i)
					for ii in range(i_start, i_end):
						idxs[ii] = 0
			buf["vertices"] = verts
			buf["indices"] = idxs
			rebuild = true
			dirty = true

		n_hide_spans += hide_recs.size()
		var t1 := Time.get_ticks_usec()
		us_hide += t1 - t0
		var sc: Array = w[4]
		var tn: Array = w[5]
		if not sc.is_empty() or not tn.is_empty():
			var colors: PackedColorArray = buf["colors"]
			var orig_colors: PackedColorArray = buf["orig_colors"]
			var custom0: PackedFloat32Array = buf["custom0"]
			var orig_custom0: PackedFloat32Array = buf["orig_custom0"]
			buf["colors"] = PackedColorArray()
			buf["custom0"] = PackedFloat32Array()
			var painted_spans: Array = []  # v_start, v_end, rec: three slots a span
			var n_c: int = colors.size()
			var n_0: int = custom0.size()
			var n_o0: int = mini(n_0, orig_custom0.size())
			var painted := false

			# 2. Scorch: blend the original colour and tint toward char.
			if not sc.is_empty():
				var levels: Dictionary = buf["scorch_levels"]
				var overlay_now: Dictionary = buf.get("tint_overlay", {})
				for k in range(0, sc.size(), 4):
					var bid: String = sc[k]
					if hidden_map.has(bid):
						continue
					var amt: float = maxf(float(levels.get(bid, 0.0)), float(sc[k + 2]))
					levels[bid] = amt
					scorched_set[bid] = true
					if bool(sc[k + 3]) or overlay_now.has(bid):
						continue
					var rec: Dictionary = sc[k + 1]
					var v_start: int = int(rec["v_start"])
					var v_end: int = mini(v_start + int(rec["v_count"]), n_c)
					if v_start >= v_end:
						continue
					var z_end: int = mini(v_end, n_o0)
					var last_oc: Color = orig_colors[v_start]
					var out_c := Color(
						lerpf(last_oc.r, 0.06, amt),
						lerpf(last_oc.g, 0.05, amt),
						lerpf(last_oc.b, 0.04, amt),
						last_oc.a
					)
					var flat: int = int(rec.get("flat", -1))
					if flat < 0:
						flat = _span_is_flat(orig_colors, orig_custom0, v_start, v_end, z_end)
						rec["flat"] = flat
					if flat == 1:
						# One original colour and one original tint for the whole block.
						for vi in range(v_start, v_end):
							colors[vi] = out_c
						if v_start < z_end:
							var flat_0: float = pack_tint(unpack_tint(orig_custom0[v_start]).lerp(char_tint, amt))
							for vi in range(v_start, z_end):
								custom0[vi] = flat_0
					else:
						for vi in range(v_start, v_end):
							var oc: Color = orig_colors[vi]
							if oc != last_oc:
								last_oc = oc
								out_c = Color(
									lerpf(oc.r, 0.06, amt),
									lerpf(oc.g, 0.05, amt),
									lerpf(oc.b, 0.04, amt),
									oc.a
								)
							colors[vi] = out_c
						if v_start < z_end:
							var last_o0: float = orig_custom0[v_start]
							var out_0: float = pack_tint(unpack_tint(last_o0).lerp(char_tint, amt))
							for vi in range(v_start, z_end):
								var o0: float = orig_custom0[vi]
								if o0 != last_o0:
									last_o0 = o0
									out_0 = pack_tint(unpack_tint(o0).lerp(char_tint, amt))
								custom0[vi] = out_0
					painted_spans.append(v_start)
					painted_spans.append(v_end)
					painted_spans.append(rec)
					painted = true

			# 3. Tint overlay: the overlay colour, keeping each vertex's own alpha.
			if not tn.is_empty():
				var overlay_map: Dictionary = buf.get("tint_overlay", {})
				buf["tint_overlay"] = overlay_map
				for k in range(0, tn.size(), 3):
					var bid: String = tn[k]
					if hidden_map.has(bid):
						continue
					var tint_col: Color = tn[k + 2]
					overlay_map[bid] = tint_col
					tinted_set[bid] = true
					var rec: Dictionary = tn[k + 1]
					var v_start: int = int(rec["v_start"])
					var v_end: int = mini(v_start + int(rec["v_count"]), n_c)
					if v_start < v_end:
						var last_a: float = orig_colors[v_start].a
						var out_c := Color(tint_col.r, tint_col.g, tint_col.b, last_a)
						var flat: int = int(rec.get("flat", -1))
						if flat < 0:
							flat = _span_is_flat(orig_colors, orig_custom0, v_start, v_end, mini(v_end, n_o0))
							rec["flat"] = flat
						if flat == 1:
							for vi in range(v_start, v_end):
								colors[vi] = out_c
						else:
							for vi in range(v_start, v_end):
								var oa: float = orig_colors[vi].a
								if oa != last_a:
									last_a = oa
									out_c = Color(tint_col.r, tint_col.g, tint_col.b, oa)
								colors[vi] = out_c
						var packed: float = pack_tint(tint_col)
						for vi in range(v_start, mini(v_end, n_0)):
							custom0[vi] = packed
						painted_spans.append(v_start)
						painted_spans.append(v_end)
						painted_spans.append(rec)
					painted = true

			buf["colors"] = colors
			buf["custom0"] = custom0
			var t2 := Time.get_ticks_usec()
			us_paint += t2 - t1
			for k in range(0, painted_spans.size(), 3):
				n_paint_spans += 1
				n_paint_verts += int(painted_spans[k + 1]) - int(painted_spans[k])
			if painted:
				dirty = true
				if in_place and not rebuild:
					var arrays: Array = buf["arrays"]
					for k in range(0, painted_spans.size(), 3):
						_upload_span_attributes(am, lay, arrays, painted_spans[k + 2] as Dictionary,
							colors, custom0, int(painted_spans[k]), int(painted_spans[k + 1]))
					us_upload += Time.get_ticks_usec() - t2
				else:
					rebuild = true

		# One rebuild per chunk that could not be edited in place.
		if dirty:
			if rebuild:
				var t3 := Time.get_ticks_usec()
				_commit_surface_buffer(w[0] as MeshInstance3D, int(w[1]), buf)
				us_rebuild += Time.get_ticks_usec() - t3
			dirty_count += 1

	last_batch_profile = {
		"file_ms": float(us_file) / 1000.0,
		"hide_ms": float(us_hide) / 1000.0,
		"paint_ms": float(us_paint) / 1000.0,
		"upload_ms": float(us_upload) / 1000.0,
		"rebuild_ms": float(us_rebuild) / 1000.0,
		"surfaces": works.size(),
		"hide_spans": n_hide_spans,
		"paint_spans": n_paint_spans,
		"paint_verts": n_paint_verts,
	}
	return PackedInt32Array([dirty_count, hidden_set.size(), scorched_set.size(), tinted_set.size()])


## 1 when every vertex of the span has the same ORIGINAL colour and the same original
## packed tint, else 0. The originals never change, so a span record keeps the answer
## (its "flat" key) and a flat block is repainted with plain writes: no read, no compare.
static func _span_is_flat(
	orig_colors: PackedColorArray,
	orig_custom0: PackedFloat32Array,
	v_start: int,
	v_end: int,
	z_end: int
) -> int:
	var c0: Color = orig_colors[v_start]
	for vi in range(v_start + 1, v_end):
		if orig_colors[vi] != c0:
			return 0
	if v_start < z_end:
		var t0: float = orig_custom0[v_start]
		for vi in range(v_start + 1, z_end):
			if orig_custom0[vi] != t0:
				return 0
	return 1


## The work entry of the surface buffer `rec` points into, made on first use:
## [mesh, surface, buf, hide recs, scorch items, tint items]. A scorch item is four
## slots (block id, rec, amount, tinted by this call) and a tint item three (block id,
## rec, colour), flat in one Array. null when the mesh is gone or no longer tracked.
static func _batch_work_for(rec: Dictionary, works: Dictionary) -> Variant:
	var mi_v: Variant = rec.get("mesh")
	# Test the Variant before typing it: a mesh freed behind our back errors on the cast.
	if typeof(mi_v) != TYPE_OBJECT or not is_instance_valid(mi_v):
		return null
	var s_idx: int = int(rec.get("surface", 0))
	var iid: int = (mi_v as Object).get_instance_id()
	var wkey: Variant = iid if s_idx == 0 else "%d:%d" % [iid, s_idx]
	var w = works.get(wkey)
	if w != null:
		return w
	var mi: MeshInstance3D = mi_v as MeshInstance3D
	if mi == null or not mi.has_meta(META_DESTRUCT_BUFFERS):
		return null
	var bufs: Array = mi.get_meta(META_DESTRUCT_BUFFERS)
	if s_idx < 0 or s_idx >= bufs.size():
		return null
	if not _ensure_buffer(mi, s_idx, bufs[s_idx]):
		return null
	var entry: Array = [mi, s_idx, bufs[s_idx], [], [], []]
	works[wkey] = entry
	return entry


# -------------------------------------------------------------------------
# Editing a tracked surface in place
# -------------------------------------------------------------------------
#
# Rebuilding a surface costs its whole chunk: every vertex encoded again, new GPU
# buffers, every instance of the mesh told it changed. A blast changes a few dozen
# blocks of it. The engine can overwrite a byte range of a surface's buffers instead
# (ArrayMesh.surface_update_vertex_region / surface_update_attribute_region), and a
# surface's layout is fixed by its format:
#   vertex buffer    : every position first, 12 bytes each, then normals and tangents
#   attribute buffer : per vertex, [colour RGBA8][uv][uv2][custom0], whichever it has
# A hide is one upload of zeros per run of hidden spans that touch. A paint is one
# upload per block span.

## -1: decide from the renderer (off under the headless one, which ignores a region
## update, so there a surface is rebuilt and can be read back). 0 / 1: force it.
static var region_edits: int = -1

## Where the last _apply_batch spent its time (ms) and how much it touched: `file_ms`
## (finding each block's spans), `hide_ms`, `paint_ms` (new colours into the tracked
## arrays), `upload_ms` (painted spans to the GPU), `rebuild_ms` (surfaces that could not
## be edited in place), with `surfaces`, `hide_spans`, `paint_spans`, `paint_verts`.
## For a profiler; a new Dictionary each call.
static var last_batch_profile: Dictionary = {}

## Tests: with `region_log_on`, every upload is also appended to `region_log` as
## [ArrayMesh, 0 = vertex buffer / 1 = attribute buffer, byte offset, bytes].
static var region_log_on: bool = false
static var region_log: Array = []


static func _use_region_edits() -> bool:
	if region_edits < 0:
		region_edits = 0 if DisplayServer.get_name() == "headless" else 1
	return region_edits == 1


## Where a tracked surface keeps what a hide and a paint write, or {} when it has to be
## rebuilt instead (a compressed or 2D surface, one without colour or the packed tint,
## one with more custom channels than this file writes). Kept on the buffer until the
## surface is rebuilt.
static func _region_layout_of(am: ArrayMesh, buf: Dictionary) -> Dictionary:
	var kept = buf.get("layout")
	if kept is Dictionary:
		return kept
	var lay := {}
	buf["layout"] = lay
	if am == null or am.get_surface_count() != 1:
		return lay
	var n: int = (buf["vertices"] as PackedVector3Array).size()
	if n == 0 or am.surface_get_array_len(0) != n:
		return lay
	var fmt: int = am.surface_get_format(0)
	if (fmt & (Mesh.ARRAY_FLAG_COMPRESS_ATTRIBUTES | Mesh.ARRAY_FLAG_USE_2D_VERTICES)) != 0:
		return lay
	if (fmt & Mesh.ARRAY_FORMAT_COLOR) == 0 or (fmt & Mesh.ARRAY_FORMAT_CUSTOM0) == 0:
		return lay
	if (fmt & (Mesh.ARRAY_FORMAT_CUSTOM1 | Mesh.ARRAY_FORMAT_CUSTOM2 | Mesh.ARRAY_FORMAT_CUSTOM3)) != 0:
		return lay
	if ((fmt >> Mesh.ARRAY_FORMAT_CUSTOM0_SHIFT) & Mesh.ARRAY_FORMAT_CUSTOM_MASK) != TINT_FORMAT:
		return lay
	var has_uv: bool = (fmt & Mesh.ARRAY_FORMAT_TEX_UV) != 0
	var has_uv2: bool = (fmt & Mesh.ARRAY_FORMAT_TEX_UV2) != 0
	var a_stride: int = RenderingServer.mesh_surface_get_format_attribute_stride(fmt, n)
	if RenderingServer.mesh_surface_get_format_vertex_stride(fmt, n) != 12 \
			or a_stride != 8 + (8 if has_uv else 0) + (8 if has_uv2 else 0):
		return lay
	lay["a_stride"] = a_stride
	lay["c_off"] = RenderingServer.mesh_surface_get_format_offset(fmt, n, Mesh.ARRAY_COLOR)
	lay["z_off"] = RenderingServer.mesh_surface_get_format_offset(fmt, n, Mesh.ARRAY_CUSTOM0)
	lay["uv_off"] = RenderingServer.mesh_surface_get_format_offset(fmt, n, Mesh.ARRAY_TEX_UV) if has_uv else -1
	lay["uv2_off"] = RenderingServer.mesh_surface_get_format_offset(fmt, n, Mesh.ARRAY_TEX_UV2) if has_uv2 else -1
	return lay


## Hide the spans of `recs` without touching the tracked vertex array: a script write
## per vertex is what a hide used to cost, and a skinned block is hundreds of them.
## A hidden vertex is a zero position, so nothing has to be read back: each run of spans
## that touch is one upload of zeros, sized by the run. (This used to keep the chunk's
## positions a second time as bytes and splice every hide into that copy, so one upload
## covered a chunk. The splice copied the whole chunk three times over per blast, and on
## a world of skinned blocks that was most of what a blast cost.)
## The spans go on "pending_hide": the tracked vertex array is brought up to date only
## if the surface is ever rebuilt (_flush_pending_hides). Always true: the layout check
## that let the caller in (_region_layout_of) already knows positions are 12 bytes here.
static func _hide_in_place(am: ArrayMesh, buf: Dictionary, recs: Array) -> bool:
	var n_v: int = (buf["vertices"] as PackedVector3Array).size()
	var spans: Array[Vector2i] = []
	for rec: Dictionary in recs:
		var a: int = int(rec["v_start"])
		var b: int = mini(a + int(rec["v_count"]), n_v)
		if a < b:
			spans.append(Vector2i(a, b))
	if spans.is_empty():
		return true
	spans.sort()
	var lo: int = spans[0].x
	var hi: int = spans[0].y
	for k in range(1, spans.size()):
		var sp: Vector2i = spans[k]
		if sp.x <= hi:
			hi = maxi(hi, sp.y)
			continue
		_upload_zero_positions(am, lo, hi)
		lo = sp.x
		hi = sp.y
	_upload_zero_positions(am, lo, hi)
	var pending = buf.get("pending_hide")
	if pending is Array:
		(pending as Array).append_array(recs)
	else:
		buf["pending_hide"] = recs.duplicate()
	return true


static func _upload_zero_positions(am: ArrayMesh, v_from: int, v_to: int) -> void:
	var zeros := PackedByteArray()
	zeros.resize((v_to - v_from) * 12)  # a resize fills with zeros
	am.surface_update_vertex_region(0, v_from * 12, zeros)
	if region_log_on:
		region_log.append([am, 0, v_from * 12, zeros])


## Write the hides _hide_in_place() only sent to the GPU into the tracked vertex array.
## Called before a rebuild, which builds the surface from that array.
static func _flush_pending_hides(buf: Dictionary) -> void:
	var pending = buf.get("pending_hide")
	if not (pending is Array) or (pending as Array).is_empty():
		return
	var verts: PackedVector3Array = buf["vertices"]
	buf["vertices"] = PackedVector3Array()
	var n_v: int = verts.size()
	for rec: Dictionary in (pending as Array):
		var v_start: int = int(rec["v_start"])
		var v_end: int = mini(v_start + int(rec["v_count"]), n_v)
		for vi in range(v_start, v_end):
			verts[vi] = Vector3.ZERO
	buf["vertices"] = verts
	buf.erase("pending_hide")


## Send the colour and packed tint of one block span to the surface. The span's bytes
## are kept on its record: the texture coordinates in them never change, so a second
## paint of the same block writes two values a vertex.
static func _upload_span_attributes(
	am: ArrayMesh, lay: Dictionary, arrays: Array, rec: Dictionary,
	colors: PackedColorArray, custom0: PackedFloat32Array, v_start: int, v_end: int
) -> void:
	var n: int = v_end - v_start
	if n <= 0:
		return
	var stride: int = lay["a_stride"]
	var c_off: int = lay["c_off"]
	var z_off: int = lay["z_off"]
	var bytes := PackedByteArray()
	var kept = rec.get("attr")
	if kept is PackedByteArray and (kept as PackedByteArray).size() == n * stride:
		bytes = kept
		kept = null
		rec.erase("attr")  # one owner, so the writes below do not copy it
	else:
		bytes.resize(n * stride)
		var uv_off: int = lay["uv_off"]
		if uv_off >= 0 and arrays[Mesh.ARRAY_TEX_UV] != null:
			var uvs: PackedVector2Array = arrays[Mesh.ARRAY_TEX_UV]
			for k in range(n):
				var t: Vector2 = uvs[v_start + k]
				bytes.encode_float(k * stride + uv_off, t.x)
				bytes.encode_float(k * stride + uv_off + 4, t.y)
		var uv2_off: int = lay["uv2_off"]
		if uv2_off >= 0 and arrays[Mesh.ARRAY_TEX_UV2] != null:
			var uv2s: PackedVector2Array = arrays[Mesh.ARRAY_TEX_UV2]
			for k in range(n):
				var t2: Vector2 = uv2s[v_start + k]
				bytes.encode_float(k * stride + uv2_off, t2.x)
				bytes.encode_float(k * stride + uv2_off + 4, t2.y)
	var last_c: Color = colors[v_start]
	var c8: int = _rgba8(last_c)
	for k in range(n):
		var c: Color = colors[v_start + k]
		if c != last_c:
			last_c = c
			c8 = _rgba8(c)
		var o: int = k * stride
		bytes.encode_u32(o + c_off, c8)
		bytes.encode_float(o + z_off, custom0[v_start + k])
	am.surface_update_attribute_region(0, v_start * stride, bytes)
	if region_log_on:
		region_log.append([am, 1, v_start * stride, bytes.duplicate()])
	rec["attr"] = bytes


## A colour as the engine stores it in a vertex: four bytes, each channel cut (not
## rounded) to 0..255, red in the lowest byte.
static func _rgba8(c: Color) -> int:
	return int(clampf(c.r * 255.0, 0.0, 255.0)) \
		| (int(clampf(c.g * 255.0, 0.0, 255.0)) << 8) \
		| (int(clampf(c.b * 255.0, 0.0, 255.0)) << 16) \
		| (int(clampf(c.a * 255.0, 0.0, 255.0)) << 24)


# -------------------------------------------------------------------------
# Attached meshes: what a game hangs on a block besides its own "Mesh" node
# -------------------------------------------------------------------------

## A tracked span of an attached mesh with more vertices than this is hidden with its
## block but never scorched or tinted. Painting is a script loop over every vertex of
## the span, and a carved skin can be thousands of them where a box is 24.
const ATTACHED_PAINT_MAX_VERTS := 256

## The limit in force. A game with heavy skins and a tight frame lowers it; 0 leaves
## every attached span unpainted.
static var attached_paint_max_verts: int = ATTACHED_PAINT_MAX_VERTS


## Merge meshes that hang on blocks without being a block's own "Mesh" node: a skin, a
## trim, a sign face. merge() never looks at them, so in a tracked world they stay one
## draw each and stay standing when their block is blown away.
##
## `items` is an Array of [MeshInstance3D, block_id] pairs; every node must be in the
## tree under `root`. Their surfaces are grouped by material, shadow mode, render
## layers, visibility range and which vertex arrays they carry, and cut into cubes of
## `chunk_size` metres by where each node's PARENT stands (the block), so the pieces of
## one block share a cell. A node whose `visibility_parent` is another node in `items`
## keeps that link, chunk to chunk. Each group becomes one MeshInstance3D under `root`
## and the nodes are freed (one that has children of its own is emptied and kept, so
## they keep their place). A node listed twice counts once, for the last block id given.
##
## With `track_blocks`, every merged mesh is registered the way merge(..., true)
## registers its own: hide_blocks / scorch_blocks / tint_blocks / restore_all and
## BlockDestructionSystem then treat a block's attached meshes as part of the block
## (see ATTACHED_PAINT_MAX_VERTS for the one difference).
##
## Left as it is, and not counted: a node with no mesh, a skeleton or blend shapes, a
## surface that is not triangles or carries bones or a custom channel other than the
## packed tint (TINT_FORMAT), and a node whose visibility parent could not be kept.
## A per-instance shader parameter is not carried over: leave such a node out.
## Returns the number of nodes merged away.
static func merge_attached(root: Node3D, items: Array, track_blocks: bool = false,
		chunk_size: float = CHUNK_SIZE) -> int:
	if root == null or items.is_empty() or not root.is_inside_tree():
		return 0
	var cell: float = maxf(chunk_size, 0.5)
	var inv_root: Transform3D = root.global_transform.affine_inverse()

	# --- 1. What each node would contribute, and under which key ----------------
	var cands: Dictionary = {}  # node instance id -> {node, block_id, keys, parts, xform}
	for item in items:
		if not (item is Array) or (item as Array).size() < 2:
			continue
		var node_v: Variant = (item as Array)[0]
		if typeof(node_v) != TYPE_OBJECT or not is_instance_valid(node_v):
			continue
		var mi := node_v as MeshInstance3D
		if mi == null or mi.mesh == null or not mi.is_inside_tree() or cands.has(mi.get_instance_id()):
			continue
		if mi.skin != null or mi.get_blend_shape_count() > 0 or mi.mesh.get_surface_count() == 0:
			continue
		var anchor: Node3D = mi.get_parent() as Node3D
		if anchor == null:
			anchor = mi
		var at: Vector3 = (inv_root * anchor.global_position) / cell
		var xform: Transform3D = inv_root * mi.global_transform
		var node_key := "%d|%d|%.2f|%.2f|%.2f|%.2f|%d|%d|%d_%d_%d" % [
			mi.cast_shadow, mi.layers,
			mi.visibility_range_begin, mi.visibility_range_end,
			mi.visibility_range_begin_margin, mi.visibility_range_end_margin,
			mi.visibility_range_fade_mode, mi.gi_mode,
			int(floorf(at.x)), int(floorf(at.y)), int(floorf(at.z))]
		var keys: Array[String] = []
		var parts: Array = []
		var ok := true
		for si in range(mi.mesh.get_surface_count()):
			if mi.mesh is ArrayMesh and (mi.mesh as ArrayMesh).surface_get_primitive_type(si) != Mesh.PRIMITIVE_TRIANGLES:
				ok = false
				break
			var arrays: Array = mi.mesh.surface_get_arrays(si)
			var sig: int = _attached_signature(arrays)
			if sig < 0:
				ok = false
				break
			var mat: Material = mi.get_active_material(si)
			keys.append("%d|%d|%s" % [mat.get_instance_id() if mat != null else 0, sig, node_key])
			parts.append({"arrays": arrays, "material": mat, "sig": sig})
		if not ok:
			continue
		cands[mi.get_instance_id()] = {
			"node": mi, "block_id": str((item as Array)[1]), "keys": keys, "parts": parts, "xform": xform,
		}

	# --- 2. Visibility parents: kept when the parent merges into ONE chunk -------
	for iid in cands.keys():
		var cand: Dictionary = cands[iid]
		var mi: MeshInstance3D = cand["node"]
		if mi.visibility_parent.is_empty():
			continue
		var vp: Node = mi.get_node_or_null(mi.visibility_parent)
		var pc = cands.get(vp.get_instance_id()) if vp != null else null
		var parent_key := ""
		if pc != null:
			var pkeys: Array[String] = (pc as Dictionary)["keys"]
			parent_key = pkeys[0]
			for pk in pkeys:
				if pk != parent_key:
					parent_key = ""
					break
		if parent_key.is_empty():
			cands.erase(iid)  # its parent stays a node, or splits: leave this one alone too
			continue
		var keys: Array[String] = cand["keys"]
		for k in range(keys.size()):
			keys[k] = "%s>%s" % [keys[k], parent_key]
	# A node dropped above takes the nodes that hang on it along, however deep.
	var dropped := true
	while dropped:
		dropped = false
		for iid in cands.keys():
			var mi: MeshInstance3D = (cands[iid] as Dictionary)["node"]
			if mi.visibility_parent.is_empty():
				continue
			var vp: Node = mi.get_node_or_null(mi.visibility_parent)
			if vp == null or not cands.has(vp.get_instance_id()):
				cands.erase(iid)
				dropped = true

	# --- 3. One mesh per key ----------------------------------------------------
	var groups: Dictionary = {}  # key -> {material, sig, sample, parent_key, spans: [[arrays, xform, block_id]]}
	for iid in cands:
		var cand: Dictionary = cands[iid]
		var keys: Array[String] = cand["keys"]
		var parts: Array = cand["parts"]
		for k in range(keys.size()):
			var g = groups.get(keys[k])
			if g == null:
				var part: Dictionary = parts[k]
				g = {
					"material": part["material"], "sig": part["sig"], "sample": cand["node"],
					"parent_key": keys[k].get_slice(">", 1) if keys[k].contains(">") else "",
					"spans": [],
				}
				groups[keys[k]] = g
			((g as Dictionary)["spans"] as Array).append([(parts[k] as Dictionary)["arrays"], cand["xform"], cand["block_id"]])

	var made: Dictionary = {}  # key -> merged MeshInstance3D
	var failed := false
	for key: String in groups:
		var g: Dictionary = groups[key]
		var built: Array = _concat_attached(g["spans"] as Array, int(g["sig"]), track_blocks)
		if built.is_empty():
			failed = true
			break
		var mesh := ArrayMesh.new()
		var flags: int = (TINT_FORMAT << Mesh.ARRAY_FORMAT_CUSTOM0_SHIFT) if (built[0] as Array)[Mesh.ARRAY_CUSTOM0] != null else 0
		mesh.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, built[0] as Array, [], {}, flags)
		if mesh.get_surface_count() == 0:
			failed = true
			break
		var sample: MeshInstance3D = g["sample"]
		var out := MeshInstance3D.new()
		out.name = "MergedAttached_%d" % made.size()
		out.mesh = mesh
		if g["material"] != null:
			out.material_override = g["material"] as Material
		out.cast_shadow = sample.cast_shadow
		out.layers = sample.layers
		out.gi_mode = sample.gi_mode
		out.visibility_range_begin = sample.visibility_range_begin
		out.visibility_range_end = sample.visibility_range_end
		out.visibility_range_begin_margin = sample.visibility_range_begin_margin
		out.visibility_range_end_margin = sample.visibility_range_end_margin
		out.visibility_range_fade_mode = sample.visibility_range_fade_mode
		out.set_meta(&"attached_merged", (g["spans"] as Array).size())
		g["out"] = out
		g["built"] = built
		made[key] = out
	if failed:
		# Nothing has been touched yet: the nodes stay, correct, with more draws.
		for key in made:
			(made[key] as Node).free()
		push_warning("[BlockMeshMerger] merge_attached: a surface failed to build under '%s'; nodes kept" % root.name)
		return 0

	for key: String in groups:
		var g: Dictionary = groups[key]
		var out: MeshInstance3D = g["out"]
		root.add_child(out)
		if track_blocks:
			var built: Array = g["built"]
			_register_tracked_mesh(root, out, built[1], built[2], built[3], built[4], true)
		g.erase("built")
	for key: String in groups:
		var parent_key: String = (groups[key] as Dictionary)["parent_key"]
		if not parent_key.is_empty() and made.has(parent_key):
			var out: MeshInstance3D = made[key]
			out.visibility_parent = out.get_path_to(made[parent_key] as Node)

	var merged := 0
	# Unhook every link first: a node freed while another still names it as its
	# visibility parent is an engine error.
	for iid in cands:
		((cands[iid] as Dictionary)["node"] as MeshInstance3D).visibility_parent = NodePath()
	# A node that holds other nodes stays, emptied: freeing it would take them with it
	# (a skin's detail mesh under the skin's, a light, a nested block), and one of them
	# may be a candidate further down this list.
	for iid in cands:
		var mi: MeshInstance3D = (cands[iid] as Dictionary)["node"]
		merged += 1
		if mi.get_child_count() > 0:
			mi.mesh = null
			continue
		var holder: Node = mi.get_parent()
		if holder != null:
			holder.remove_child(mi)
		mi.free()
	return merged


## Which arrays a surface carries, as bits (1 normal, 2 tangent, 4 colour, 8 uv,
## 16 uv2, 32 packed tint), or -1 when merge_attached cannot take it.
static func _attached_signature(arrays: Array) -> int:
	if arrays.size() < Mesh.ARRAY_MAX or arrays[Mesh.ARRAY_VERTEX] == null \
			or not (arrays[Mesh.ARRAY_VERTEX] is PackedVector3Array):
		return -1
	var n: int = (arrays[Mesh.ARRAY_VERTEX] as PackedVector3Array).size()
	if n == 0:
		return -1
	for ai in [Mesh.ARRAY_BONES, Mesh.ARRAY_WEIGHTS, Mesh.ARRAY_CUSTOM1, Mesh.ARRAY_CUSTOM2, Mesh.ARRAY_CUSTOM3]:
		if arrays[ai] != null:
			return -1
	var sig := 0
	if arrays[Mesh.ARRAY_NORMAL] != null:
		if not (arrays[Mesh.ARRAY_NORMAL] is PackedVector3Array) or (arrays[Mesh.ARRAY_NORMAL] as PackedVector3Array).size() != n:
			return -1
		sig |= 1
	if arrays[Mesh.ARRAY_TANGENT] != null:
		if not (arrays[Mesh.ARRAY_TANGENT] is PackedFloat32Array) or (arrays[Mesh.ARRAY_TANGENT] as PackedFloat32Array).size() != n * 4:
			return -1
		sig |= 2
	if arrays[Mesh.ARRAY_COLOR] != null:
		if not (arrays[Mesh.ARRAY_COLOR] is PackedColorArray) or (arrays[Mesh.ARRAY_COLOR] as PackedColorArray).size() != n:
			return -1
		sig |= 4
	if arrays[Mesh.ARRAY_TEX_UV] != null:
		if not (arrays[Mesh.ARRAY_TEX_UV] is PackedVector2Array) or (arrays[Mesh.ARRAY_TEX_UV] as PackedVector2Array).size() != n:
			return -1
		sig |= 8
	if arrays[Mesh.ARRAY_TEX_UV2] != null:
		if not (arrays[Mesh.ARRAY_TEX_UV2] is PackedVector2Array) or (arrays[Mesh.ARRAY_TEX_UV2] as PackedVector2Array).size() != n:
			return -1
		sig |= 16
	if arrays[Mesh.ARRAY_CUSTOM0] != null:
		if not (arrays[Mesh.ARRAY_CUSTOM0] is PackedFloat32Array) or (arrays[Mesh.ARRAY_CUSTOM0] as PackedFloat32Array).size() != n:
			return -1
		sig |= 32
	return sig


## Join the surfaces of one group. Returns [arrays, span block ids, span vertex counts,
## span index counts, span centres], or [] when there is nothing to join. A tracked
## join always carries colour and the packed tint (white, and "no tint"), because a
## scorch writes both.
static func _concat_attached(spans: Array, sig: int, track_blocks: bool) -> Array:
	var has_n: bool = (sig & 1) != 0
	var has_t: bool = (sig & 2) != 0
	var has_c: bool = (sig & 4) != 0
	var has_uv: bool = (sig & 8) != 0
	var has_uv2: bool = (sig & 16) != 0
	var has_c0: bool = (sig & 32) != 0
	var V := PackedVector3Array()
	var N := PackedVector3Array()
	var T := PackedFloat32Array()
	var C := PackedColorArray()
	var UV := PackedVector2Array()
	var UV2 := PackedVector2Array()
	var C0 := PackedFloat32Array()
	var I := PackedInt32Array()
	var ids: Array[String] = []
	var v_counts := PackedInt32Array()
	var i_counts := PackedInt32Array()
	var centers: Array[Vector3] = []
	for span: Array in spans:
		var a: Array = span[0]
		var xf: Transform3D = span[1]
		var src_v: PackedVector3Array = a[Mesh.ARRAY_VERTEX]
		var n: int = src_v.size()
		var base: int = V.size()
		V.append_array(xf * src_v)
		if has_n:
			# Normals turn with the inverse transpose, and must be unit length again
			# when the block is scaled.
			var nb: Basis = xf.basis.inverse().transposed()
			var turned: PackedVector3Array = Transform3D(nb, Vector3.ZERO) * (a[Mesh.ARRAY_NORMAL] as PackedVector3Array)
			if not nb.is_equal_approx(nb.orthonormalized()):
				for k in range(n):
					turned[k] = turned[k].normalized()
			N.append_array(turned)
		if has_t:
			var src_t: PackedFloat32Array = a[Mesh.ARRAY_TANGENT]
			var tb: Basis = xf.basis
			var t_at: int = T.size()
			T.resize(t_at + n * 4)
			for k in range(n):
				var tv: Vector3 = (tb * Vector3(src_t[k * 4], src_t[k * 4 + 1], src_t[k * 4 + 2])).normalized()
				T[t_at + k * 4] = tv.x
				T[t_at + k * 4 + 1] = tv.y
				T[t_at + k * 4 + 2] = tv.z
				T[t_at + k * 4 + 3] = src_t[k * 4 + 3]
		if has_c:
			C.append_array(a[Mesh.ARRAY_COLOR] as PackedColorArray)
		elif track_blocks:
			var white := PackedColorArray()
			white.resize(n)
			white.fill(Color.WHITE)
			C.append_array(white)
		if has_uv:
			UV.append_array(a[Mesh.ARRAY_TEX_UV] as PackedVector2Array)
		if has_uv2:
			UV2.append_array(a[Mesh.ARRAY_TEX_UV2] as PackedVector2Array)
		if has_c0:
			C0.append_array(a[Mesh.ARRAY_CUSTOM0] as PackedFloat32Array)
		elif track_blocks:
			var none := PackedFloat32Array()
			none.resize(n)
			C0.append_array(none)
		var n_idx := 0
		var i_at: int = I.size()
		if a[Mesh.ARRAY_INDEX] != null and not (a[Mesh.ARRAY_INDEX] as PackedInt32Array).is_empty():
			var src_i: PackedInt32Array = a[Mesh.ARRAY_INDEX]
			n_idx = src_i.size()
			I.resize(i_at + n_idx)
			for k in range(n_idx):
				I[i_at + k] = src_i[k] + base
		else:
			n_idx = n - (n % 3)
			I.resize(i_at + n_idx)
			for k in range(n_idx):
				I[i_at + k] = base + k
		ids.append(str(span[2]))
		v_counts.append(n)
		i_counts.append(n_idx)
		centers.append(xf.origin)
	if V.is_empty() or I.is_empty():
		return []
	var out: Array = []
	out.resize(Mesh.ARRAY_MAX)
	out[Mesh.ARRAY_VERTEX] = V
	if has_n:
		out[Mesh.ARRAY_NORMAL] = N
	if has_t:
		out[Mesh.ARRAY_TANGENT] = T
	if not C.is_empty():
		out[Mesh.ARRAY_COLOR] = C
	if has_uv:
		out[Mesh.ARRAY_TEX_UV] = UV
	if has_uv2:
		out[Mesh.ARRAY_TEX_UV2] = UV2
	if not C0.is_empty():
		out[Mesh.ARRAY_CUSTOM0] = C0
	out[Mesh.ARRAY_INDEX] = I
	return [out, ids, v_counts, i_counts, centers]


## Clear any active per-block tint overlay applied by `tint_blocks()`, cleanly
## restoring each block's original vertex colors/CUSTOM0 plus any active scorch
## marks (and keeping hidden blocks hidden). Returns number of blocks cleared.
static func clear_tint_overlay(root: Node) -> int:
	if root == null:
		return 0

	var cleared_ids: Dictionary = {}
	var char_tint := Color(0.10, 0.08, 0.07, 1.0)
	var stack: Array[Node] = [root]
	while not stack.is_empty():
		var n: Node = stack.pop_back()
		if n is MeshInstance3D and n.has_meta(META_DESTRUCT_BUFFERS):
			var mi := n as MeshInstance3D
			var bufs: Array = mi.get_meta(META_DESTRUCT_BUFFERS)
			for s_idx in range(bufs.size()):
				var buf: Dictionary = bufs[s_idx]
				var overlay_map: Dictionary = buf.get("tint_overlay", {})
				if overlay_map.is_empty():
					continue
				if not buf.has("colors"):  # no copy to paint back from (release_copies keeps a tinted one: not expected)
					push_warning("BlockMeshMerger.clear_tint_overlay: %s has no copy to clear its tint from" % mi.name)
					overlay_map.clear()
					continue
				var hidden_map: Dictionary = buf["hidden_blocks"]
				var scorch_map: Dictionary = buf["scorch_levels"]
				var spans_map: Dictionary = buf.get("spans", {})
				var colors: PackedColorArray = buf["colors"]
				var orig_colors: PackedColorArray = buf["orig_colors"]
				var custom0: PackedFloat32Array = buf["custom0"]
				var orig_custom0: PackedFloat32Array = buf["orig_custom0"]

				for bid_var in overlay_map.keys():
					var bid := str(bid_var)
					cleared_ids[bid] = true
					if hidden_map.has(bid):
						continue
					var span_list: Array = spans_map.get(bid, [])
					var has_scorch: bool = scorch_map.has(bid)
					var amt: float = float(scorch_map.get(bid, 0.0))
					for sp: Dictionary in span_list:
						var v_start: int = int(sp["v_start"])
						var v_end: int = mini(v_start + int(sp["v_count"]), colors.size())
						if has_scorch:
							for vi in range(v_start, v_end):
								var oc: Color = orig_colors[vi]
								colors[vi] = Color(
									lerpf(oc.r, 0.06, amt),
									lerpf(oc.g, 0.05, amt),
									lerpf(oc.b, 0.04, amt),
									oc.a
								)
								if vi < custom0.size() and vi < orig_custom0.size():
									var base_t: Color = unpack_tint(orig_custom0[vi])
									custom0[vi] = pack_tint(base_t.lerp(char_tint, amt))
						else:
							for vi in range(v_start, v_end):
								colors[vi] = orig_colors[vi]
								if vi < custom0.size() and vi < orig_custom0.size():
									custom0[vi] = orig_custom0[vi]

				buf["colors"] = colors
				buf["custom0"] = custom0
				overlay_map.clear()
				_commit_surface_buffer(mi, s_idx, buf)
		for child in n.get_children():
			stack.append(child)

	return cleared_ids.size()


## Instantly restore all hidden, scorched, and overlaid blocks across all tracked
## merged meshes under `root` back to their original vertex/index/color/custom0 buffers.
## Returns total number of unique modified blocks restored.
static func restore_all(root: Node) -> int:
	if root == null:
		return 0

	var restored_ids: Dictionary = {}
	var stack: Array[Node] = [root]
	while not stack.is_empty():
		var n: Node = stack.pop_back()
		if n is MeshInstance3D and n.has_meta(META_DESTRUCT_BUFFERS):
			var mi := n as MeshInstance3D
			var bufs: Array = mi.get_meta(META_DESTRUCT_BUFFERS)
			for s_idx in range(bufs.size()):
				var buf: Dictionary = bufs[s_idx]
				var hidden_map: Dictionary = buf["hidden_blocks"]
				var scorch_map: Dictionary = buf["scorch_levels"]
				var overlay_map: Dictionary = buf.get("tint_overlay", {})
				if hidden_map.is_empty() and scorch_map.is_empty() and overlay_map.is_empty():
					continue
				if buf.get("originals_lost", false):
					push_warning("BlockMeshMerger.restore_all: %s lost its originals to release_copies; reload it first" % mi.name)
					continue
				for bid in hidden_map:
					restored_ids[bid] = true
				for bid in scorch_map:
					restored_ids[bid] = true
				for bid in overlay_map:
					restored_ids[bid] = true
				buf.erase("pending_hide")  # they are undone with everything else
				buf["vertices"] = (buf["orig_vertices"] as PackedVector3Array).duplicate()
				buf["indices"] = (buf["orig_indices"] as PackedInt32Array).duplicate()
				buf["colors"] = (buf["orig_colors"] as PackedColorArray).duplicate()
				buf["custom0"] = (buf["orig_custom0"] as PackedFloat32Array).duplicate()
				hidden_map.clear()
				scorch_map.clear()
				overlay_map.clear()
				_commit_surface_buffer(mi, s_idx, buf)
				if buf.get("lazy_origin", false):
					_release_buffer(buf)  # the mesh holds the original again
		for child in n.get_children():
			stack.append(child)

	return restored_ids.size()


## Commit a modified surface buffer back to its ArrayMesh safely across
## Forward+, Mobile, Compatibility, and Headless Dummy renderers.
static func _commit_surface_buffer(mi: MeshInstance3D, surface_idx: int, buf: Dictionary) -> void:
	var am := mi.mesh as ArrayMesh
	if am == null:
		return
	_flush_pending_hides(buf)
	var arrays: Array = buf["arrays"]
	var borrowed: bool = buf.get("normals_on_mesh", false)
	if borrowed and surface_idx < am.get_surface_count():
		var live: Array = am.surface_get_arrays(surface_idx)  # its normals and tangents are still the originals
		arrays[Mesh.ARRAY_NORMAL] = live[Mesh.ARRAY_NORMAL]
		arrays[Mesh.ARRAY_TANGENT] = live[Mesh.ARRAY_TANGENT]
	arrays[Mesh.ARRAY_VERTEX] = buf["vertices"]
	var idxs: PackedInt32Array = buf["indices"]
	if not idxs.is_empty():
		arrays[Mesh.ARRAY_INDEX] = idxs
	var colors: PackedColorArray = buf["colors"]
	if not colors.is_empty():
		arrays[Mesh.ARRAY_COLOR] = colors
	var custom0: PackedFloat32Array = buf["custom0"]
	if not custom0.is_empty():
		arrays[Mesh.ARRAY_CUSTOM0] = custom0

	am.clear_surfaces()
	am.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, arrays, [], {}, int(buf.get("fmt_flags", 0)))
	if borrowed:
		arrays[Mesh.ARRAY_NORMAL] = null
		arrays[Mesh.ARRAY_TANGENT] = null
	buf.erase("layout")  # a new surface: read its format again before editing in place
	var mat: Material = buf.get("material") as Material
	if mat != null and am.get_surface_count() > surface_idx:
		am.surface_set_material(surface_idx, mat)


static func _collect_destruct_indices(root: Node) -> Array[Dictionary]:
	var found: Array[Dictionary] = []
	var stack: Array[Node] = [root]
	while not stack.is_empty():
		var n: Node = stack.pop_back()
		if n.has_meta(META_DESTRUCT_INDEX):
			var idx = n.get_meta(META_DESTRUCT_INDEX)
			if idx is Dictionary:
				found.append(idx as Dictionary)
		for child in n.get_children():
			stack.append(child)
	return found


static func _normalize_block_ids(block_ids) -> Array[String]:
	var out: Array[String] = []
	if block_ids is Dictionary:
		for k in (block_ids as Dictionary):
			var s := str(k)
			if not s.is_empty():
				out.append(s)
	elif block_ids is Array or block_ids is PackedStringArray:
		for item in block_ids:
			var s := str(item)
			if not s.is_empty():
				out.append(s)
	return out
