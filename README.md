<p align="center">
  <img src="logo.png" alt="Blocks" width="300">
</p>

# Blocks for Godot 4

**Blocks** is a zero-dependency declarative world-building library for Godot 4. Author geometry and assemblies in clean JSON, build them into optimized Godot 3D scenes with chunked mesh merging and nodeless `PhysicsServer3D` compound collision, and attach interactive gameplay via composable `BlockBehavior` scripts.

## What's Included

| Module | Files | Purpose |
|---|---|---|
| **Core** | `core/block.gd`, `core/block_categories.gd`, `core/block_validator.gd` | `Block` resource (`params`, `tags`, `audio_material`, collision/visual spec), category/shape/interaction enums, structural validation. |
| **Config** | `config/block_layers.gd` | Game-agnostic collision layer registry (`BlockLayers.register()`, `resolve()`, `to_bit()`, `trigger_mask()`). Zero coupling to game enums. |
| **I/O** | `io/block_file.gd` | JSON <-> `Block` & assembly loader supporting per-placement `child_overrides`, `extra_children`, `deleted_children`, and `params.<key>` overrides. |
| **Building** | `building/block_builder.gd`, `block_visuals.gd`, `block_materials.gd`, `block_mesh_merger.gd`, `block_collision_merger.gd`, `block_shape_gen.gd` | Scene construction, shader-driven material palette, chunked `ArrayMesh` merging (`ARRAY_CUSTOM_R_FLOAT` tint + hidden-face culling), and `PhysicsServer3D` compound collision merging with O(1) `surface_at()` / `placement_at()` / `container_path_at()`, batch `remove_shapes_of()`, and optional `prune_empty_roots`. |
| **Registry** | `registry/block_registry.gd` | Spatial hash grid + category buckets (`TERRAIN` through `TREE_CAT`) + O(N) `clear()` + `unregister_many()` (one compaction pass per touched bucket, same end state as `unregister()` one by one). |
| **Runtime** | `runtime/block_behavior.gd`, `block_behavior_registry.gd`, `block_behavior_runtime.gd` | Allowlisted, decoupled `Node3D` behavior attachment (`attach_to_tree`, `attach`, `detach`, `teardown`, named `find_part()`). |
| **Destruction** | `runtime/block_destruction.gd`, `block_structural_solver.gd`, `block_dynamic_chunk.gd`, `building/block_voxel_slicer.gd` | Blast damage and collapse for merged worlds: `BlockVoxelSlicer` cuts big blocks into bricks, `BlockDestructionSystem` applies blasts (HP falloff, scorch, explosive chains) by editing the merged meshes and collision in place, `BlockStructuralSolver` decides what the remaining structure can no longer hold (a loose-FEA stress graph, progressive fracture waves), and `BlockDynamicChunk` turns a detached island into one tumbling `RigidBody3D`. See "Destruction" below. |

## Quick Start (Any Godot 4 Project)

```gdscript
# 1. Register your game's collision layers (optional — defaults: WORLD=1, PLATFORM=2, TRIGGER=5)
BlockLayers.register({
    "WORLD": 1,
    "PLATFORM": 2,
    "CLIMBABLE": 3,
    "TRIGGER": 5,
})

# 2. Register your material palette
BlockMaterials.register_materials({
    "palette": {
        "stone": Color(0.55, 0.54, 0.50),
        "moss":  Color(0.28, 0.56, 0.24),
    }
})

# 3. Register behaviors (optional)
BlockBehaviorRegistry.register("turret", preload("res://behaviors/turret_behavior.gd"))

# 4. Build, merge visuals & collision
var blocks := BlockFile.file_to_assembly(asm_json, element_resolver)
for b in blocks:
    BlockBuilder.build(b, asm_root)

BlockMeshMerger.merge(asm_root, blocks)
BlockCollisionMerger.merge(asm_root, blocks)  # pass prune_empty_roots=true to prune empty block roots
```

## Skipping Merges & Per-Block Params

Tag any interactive or animated block in JSON (`"tags": ["no_merge", "no_collision_merge"]`) so `BlockMeshMerger` and `BlockCollisionMerger` leave its per-block `MeshInstance3D` and `StaticBody3D` untouched. Pass per-block tuning values in `"properties": { "params": { ... } }` and override per placement via `"params.<key>"`.

## Destruction

```gdscript
# Blocks that should break carry the "destructible" tag (and optional params.hp).
# Merge with tracking so single blocks can be hidden inside a merged mesh. Tracking
# is opt-in: the third argument is the only thing that turns it on. A tag does not,
# so a world that merely contains a "destructible" prop merges as it always did.
BlockMeshMerger.merge(world_root, blocks, true)
BlockCollisionMerger.merge(world_root, blocks)

var destruction := BlockDestructionSystem.new()
destruction.setup(world_root, blocks, {
    "ground_y": 0.0,
    "defer_fracture_waves": true,   # you play the waves; false commits them in the call
    "async_fracture": true,         # solve the waves on a worker thread
})

var hit := destruction.apply_blast(impact_pos, 4.5, 110.0)
# hit.destroyed / hit.collapsed are gone already. With async_fracture the waves are
# still being solved: hit.pending_fracture_id != 0 and hit.fracture_waves is empty.

func _process(_delta: float) -> void:
    for done in destruction.poll_fracture_results():
        for wave in done.fracture_waves:
            # at wave.delay_sec after the blast (done.elapsed_sec has already passed):
            destruction.commit_fracture_wave(wave)
```

What to know before using it:

- **How tough a block is.** A block has HP: its own `params.hp`, or its material's (`"material_hp"`: your table of material id to HP, read before the small built-in one; `"default_hp"` for the rest). A blast does all of its damage at its centre and `"edge_damage"` of it at its rim (default 0.3), in a straight line between; damage adds up over blasts, and a block that was hurt and still stands is in `hit.damaged` and gets a char mark as deep as its wounds. With `"hp_by_thickness": true` the material's HP is scaled by how thick the block is: `structural_thickness(size)` over `"thickness_ref"` (default 0.25 m), so a pillar outlasts the planks hung from it without a single `hp` written by hand. Every result entry carries `thickness` and `max_hp`.
- **How far a loose piece is thrown.** `BlockDynamicChunk.create_from_island(island, {"blast_origin": pos, "blast_force": f})` shoves the piece away from the blast by `f` over its mass, fading out at `"blast_reach"`: a few planks fly, a length of pillar only topples. Leave `blast_force` out and a piece just overturns under gravity, as before.
- **What a blast costs the main thread.** `apply_blast()` removes what the blast destroyed and whatever lost its support outright. The progressive fracture waves (what cracks off next, up to 6 waves 0.14 s apart) are the expensive part: with `"async_fracture": true` they are solved on `WorkerThreadPool` and handed back by `poll_fracture_results()`. Leave it off and the same waves are solved inside the call. The result is the same either way.
- **A later blast on the same building supersedes a pending solve.** The first blast's unsolved waves are dropped and one cascade is solved from the building as both blasts left it. Buildings are independent: a blast on one never touches a solve, or an in-flight prediction, for another.
- **Predicting a rocket.** `begin_predictive_blast(key, predicted_pos, radius, damage)` at launch solves the whole blast on a worker while the rocket flies; pass `{"prediction_key": key}` to `apply_blast()` and it is adopted if the impact landed where predicted and nothing changed that building in between.
- **The world is looked up once.** The system remembers the merged meshes' block index and which merged collision body holds each block's shape, so a blast does not walk the scene tree. It notices a merged mesh or body that was freed. It does NOT notice a brand-new merged root added under `world_root` after `setup()`: call `refresh_world_cache()` after merging new geometry there (or run `setup()` again).
- **Editing merged meshes directly.** `BlockMeshMerger.apply_batch_updates(root, hide_ids, scorch_map, tint_map, indices)` hides, scorches and tints in one pass. On a real renderer it overwrites only the bytes that changed (a hide is an upload of zeros over the block's vertices, a paint is one upload per block); under the headless renderer, or for a surface format it does not know, it rebuilds each touched surface once. `BlockMeshMerger.last_batch_profile` says what the last call cost and how much it touched. Collect `indices` once with `collect_destruct_indices(root)` when you edit the same world repeatedly. `hide_blocks()`, `scorch_blocks()` and `tint_blocks()` are the single-purpose forms of the same code.
- **A world of tens of thousands of blocks.** Three things keep a blast's cost tied to what it hit instead of to the world. (1) A building of `regional_min_nodes` blocks or more (default 1500) is solved from the state the last solve left, only where the removal changes it. (2) `BlockCollisionMerger.merge(root, blocks, {}, false, chunk_cell)` cuts each merged body into cubes of `chunk_cell` metres: the physics server re-files every shape of a body when one is removed, so one body for the whole world makes each removal cost the world. (3) A block's skin (a GLB, a carved cap, a sign face parented to it) is not a block mesh, so `merge()` leaves it one draw each and standing when its block goes: pass `[MeshInstance3D, block_id]` pairs to `BlockMeshMerger.merge_attached(root, items, true)` and it is merged, tracked and removed with its block.
- **Where a blast's time went.** `get_last_blast_profile()` splits the main thread's share of the last blast into damage, solve, mesh, collision, nodes and registry milliseconds; `get_structural_solver().get_last_solve_stats()` says whether the solve was regional and how many blocks it recomputed.
- **Stress Vision.** `apply_stress_overlay(true)` tints every block by its structural stress; `get_stress_map()` is the data behind it.

## Running the Zero-Dependency Test Suite

```bash
./tests/run_standalone_ci.sh
```

The standalone runner boots an isolated empty Godot 4 project with zero game files and executes all 6 suites (standalone smoke, core blocks, collision merger, mesh merger, destruction engine, and structural FEA & dynamic chunks). See `tests/README.md` for details.
