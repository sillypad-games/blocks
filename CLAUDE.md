# Blocks (`addons/blocks`)

Standalone, zero-dependency Godot 4.6+ declarative world-building library.

## Hard Invariants (Never Violate)

1. **Zero game dependencies.** `addons/blocks` MUST NOT reference any game-specific autoloads, `CollisionLayers`, `GameState`, or game paths. Games inject collision layer names via `BlockLayers.register()`, materials via `BlockMaterials.register_materials()`, and behaviors via `BlockBehaviorRegistry.register_many()`.
2. **Standalone CI gate.** Every change MUST pass `addons/blocks/tests/run_standalone_ci.sh`, which runs all unit suites inside an isolated empty Godot project containing zero game files.
3. **Rendering & merging invariants:**
   - Per-block tint rides in `ARRAY_CUSTOM_R_FLOAT` (`CUSTOM0`), keeping shared `ShaderMaterial`s intact across merged meshes.
   - Placement-invariant per-block visual seed rides in `ARRAY_COLOR`.
   - `BlockBuilder` uses `add_to_group(..., true)` for groups that must survive `PackedScene` serialization (e.g. `"stair_walkable"`).
   - Box primitives use explicit `subdivide_width/height/depth = 0`; round shapes use explicit `24x12` tessellation.
   - `BlockMeshMerger` skips blocks tagged `"no_merge"`; `BlockCollisionMerger` skips blocks tagged `"no_collision_merge"`, tracks container paths via `META_SHAPE_CONTAINERS` (`container_path_at()`), only resolves placement IDs from `assembly_placement_id` / `cc_assembly_placement_id` (never runtime `world_node_id`), and protects `cc_behavior_host` subtrees from empty-root pruning.

## Destruction (`BlockDestructionSystem` + `BlockStructuralSolver`)

What the code does not say on its face:

- **The solver is dense arrays, and one solver is cloned to worker threads.** A clone shares every packed array until it writes (`_take_clone_arrays`). Never hand a worker the live solver; never read a clone a worker still owns. `cancel_all_predictions()` is the only place that waits for every task.
- **A solve is split in two.** `begin_removal()` (main thread: the removal and what falls at once) and `continue_fracture()` (the waves, on a clone). `adopt_component_state()` copies a finished clone's state back for the buildings it solved and nothing else, so two buildings can be solved at once. `solve_after_removal()` is both halves in one call and must keep giving the same answer: `_test_split_solve_and_component_versions` compares the two, block for block.
- **A building of `regional_min_nodes` blocks or more is solved regionally** (default 1500): from the state the last solve left, only where a removal changes it. What comes loose must be exactly what the whole-building solve drops (`_test_regional_solve_matches_whole_solve`); loads are passed on as differences and stop under `regional_tolerance`, so stress values may differ in the last digits. Unfinished work stays on the building's `_comp_dirty` list for its next solve.
- **Versions are per building component** (`get_component_versions`, `components_unchanged`). A prediction or a pending solve is thrown away only when ITS building changed. Do not add a global "graph version" back.
- **A later blast on a building supersedes that building's pending solve.** The async path therefore gives one combined cascade where the inline path gives two in a row. That difference is intended and tested (`_test_async_fracture_waves`).
- **Sorting is by packed int64 key** (Y bucket, cantilever distance, node index) with the engine's `sort()`. Keep the key under 63 bits: `>>` sign-extends.
- **The destruction system caches the world lookup** (`_world_mesh_indices`, `_shape_bodies`). It revalidates owners on every use and falls back to a tree walk when a body was freed; a NEW merged root needs `refresh_world_cache()`.
- **Mesh tracking is opt-in: `BlockMeshMerger.merge(root, blocks, true)`, and nothing else.** A tracked merge keeps every internal face and a second copy of every surface's arrays in memory. A `"destructible"` or `"explosive"` tag must never turn it on by itself: a game merges its whole world through `merge(root, blocks)`, and one tagged prop would then change that world's geometry and memory (it did, to a shop in FrogMog's hub, before this rule). `_test_mesh_merger_tracking_is_opt_in` pins it.
- **`BlockMeshMerger._apply_batch` is the one mesh-edit implementation.** It reads a surface's arrays into locals once per buffer. A packed array read out of a Dictionary per block copies the whole chunk per block; do not reintroduce that.
- **On a real renderer an edit overwrites bytes in place** (`_region_layout_of`, `_hide_in_place`, `_upload_span_attributes`); the headless renderer ignores a region update, so there the surface is rebuilt. A hide in place is an upload of zeros over the block's vertices and leaves the tracked vertex array stale on purpose: `pending_hide` holds the spans, and anything that rebuilds or reads positions must call `_flush_pending_hides` first. Do not keep a byte copy of a chunk to splice hides into: that copy was three whole-chunk copies per blast. `_test_mesh_merger_in_place_edits` replays the uploads and compares them with a rebuild, byte for byte.
- **A tracked surface can be lazy** (`_register_tracked_mesh(..., lazy = true)`): no CPU copy until an edit first touches it (`_ensure_buffer`, from `_batch_work_for`, reads it back before anything is written), none of its normals or tangents ever (no edit changes them; a rebuild reads them back from the mesh), and the copy is dropped again when `restore_all` has put the original back. For a big world a blast touches a few chunks of at a time; `_test_mesh_merger_lazy_buffers` checks it edits exactly as an eager one does.
- **`release_copies(keep)` caps lazy copies** (every tracked world in the process; the most recently edited stay). Dropping an edited surface's copy drops its originals (`originals_lost`): the next edit reads the edits back and carries on exactly as before, but `restore_all` skips that surface, so the caller reloads those meshes itself first (`originals_lost(root)`). Off unless called; `_test_mesh_merger_release_copies` pins it.
- **A block's skin is merged by `merge_attached`, never by `merge`.** Its records carry `"attached"` in the same per-block index, so a hide takes the skin with the block. A span over `attached_paint_max_verts` is hidden but never scorched or tinted (painting a carved mesh per vertex costs more than the blast).
- **`BlockCollisionMerger.merge(..., chunk_cell)` is for worlds that lose shapes while they run.** One body per cube; 0 keeps one body per group. A lookup by shape (`block_id_at`) is per body either way.
- **Deferred char marks can be painted under a time budget (`"scorch_budget_usec"`, default 0: all at once).** Then `apply_deferred_scorch()` paints one surface buffer's blocks after another (`BlockMeshMerger.group_blocks_by_buffer`), buffers with a CPU copy first and at most one that must be read back from the GPU per call, and the rest keeps waiting. On a phone's GL driver that read back is what made a big blast's marks a 30-80 ms frame. `_test_destruction_scorch_budget` pins it.
- **Damage has one formula, `_damage_at()`, and two callers.** `_execute_blast` and `begin_predictive_blast` must agree on which blocks a blast destroys, or every prediction misses (the direct ids are compared one for one). Change the falloff there and nowhere else.
- **HP by thickness is opt-in (`"hp_by_thickness"`), and `params.hp` always wins.** Off, a block's HP is what it was before the option existed; `_test_destruction_hp_by_thickness` pins both. `structural_thickness()` and `block_dims()` are static and public because a game sorts its blocks with them before `setup()` runs (tags are read at `setup()`).
- **`BlockRegistry` category buckets are Dictionaries used as ordered sets** (Block -> true), so a block leaves in constant time. `get_blocks_by_category()` returns a fresh Array each call.

## Directory Layout

- `core/`: `Block` resource, `BlockCategories`, `BlockValidator`
- `config/`: `BlockLayers` (game-agnostic collision layer registry)
- `io/`: `BlockFile` (JSON <-> `Block` + assembly expansion + `overrides` + `extra_children` + `deleted_children`)
- `building/`: `BlockBuilder`, `BlockVisuals`, `BlockMaterials`, `BlockMeshMerger`, `BlockCollisionMerger`, `BlockShapeGen`
- `building/` also holds `BlockVoxelSlicer` (cuts a big destructible block into bricks)
- `registry/`: `BlockRegistry` (spatial hash grid + category buckets + O(N) clear + `unregister_many`)
- `runtime/`: `BlockBehavior`, `BlockBehaviorRegistry`, `BlockBehaviorRuntime`; destruction: `BlockDestructionSystem`, `BlockStructuralSolver`, `BlockDynamicChunk`
- `tests/`: Standalone zero-dep CI runner (`run_standalone_ci.sh`): smoke, core, collision merger, mesh merger, destruction engine, structural FEA

## Running Tests

```bash
# Zero-dependency standalone CI (recommended — runs in an empty Godot project)
./tests/run_standalone_ci.sh
```
