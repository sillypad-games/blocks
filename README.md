# Blocks v2 for Godot 4

**Blocks** is a zero-dependency declarative world-building library for Godot 4. Author geometry and assemblies in clean JSON, build them into optimized Godot 3D scenes with chunked mesh merging and nodeless `PhysicsServer3D` compound collision, and attach interactive gameplay via composable `BlockBehavior` scripts.

## What's in Blocks v2

| Module | Files | Purpose |
|---|---|---|
| **Core** | `core/block.gd`, `core/block_categories.gd`, `core/block_validator.gd` | Slim `Block` resource (`params`, `tags`, `audio_material`, collision/visual spec), category/shape/interaction enums, structural validation. |
| **Config** | `config/block_layers.gd` | Game-agnostic collision layer registry (`BlockLayers.register()`, `resolve()`, `to_bit()`, `trigger_mask()`). Zero coupling to game enums. |
| **I/O** | `io/block_file.gd` | JSON <-> `Block` & assembly loader supporting per-placement `child_overrides`, `extra_children`, `deleted_children`, and `params.<key>` overrides. |
| **Building** | `building/block_builder.gd`, `block_visuals.gd`, `block_materials.gd`, `block_mesh_merger.gd`, `block_collision_merger.gd`, `block_shape_gen.gd` | Scene construction, shader-driven material palette, chunked `ArrayMesh` merging (`ARRAY_CUSTOM_R_FLOAT` tint + hidden-face culling), and `PhysicsServer3D` compound collision merging with O(1) `surface_at()` / `placement_at()`, batch `remove_shapes_of()`, and optional `prune_empty_roots`. |
| **Registry** | `registry/block_registry.gd` | Spatial hash grid + category buckets (`TERRAIN` through `TREE_CAT`) + O(N) `clear()`. |
| **Runtime** | `runtime/block_behavior.gd`, `block_behavior_registry.gd`, `block_behavior_runtime.gd` | Allowlisted, decoupled `Node3D` behavior attachment (`attach_to_tree`, `attach`, `detach`, `teardown`, named `find_part()`). |

Optional companion addon: **`addons/blocks_sdf/`** (`BlockSdfBlender` smooth-union SDF blending for organic meshes).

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
BlockCollisionMerger.merge(asm_root, blocks, {}, true)  # prune_empty_roots=true
```

## Skipping Merges Per Block

Tag any interactive or animated block in JSON (`"tags": ["no_merge", "no_collision_merge"]`) so `BlockMeshMerger` and `BlockCollisionMerger` leave its per-block `MeshInstance3D` and `StaticBody3D` untouched. Pass per-block tuning values in `"properties": { "params": { ... } }` and override per placement via `"params.<key>"`.

## Running the Zero-Dependency Test Suite

```bash
./tests/run_standalone_ci.sh
```

The standalone runner boots an isolated empty Godot project with zero game files and executes:
1. Standalone smoke & v2 API tests (`BlockLayers`, `BlockRegistry`, `BlockCollisionMerger`, `Block.params`, `BlockBehaviorRuntime`)
2. Core Blocks suite (`test_blocks.gd`)
3. Collision Merger suite (`test_collision_merger.gd`)
4. Mesh Merger suite (`test_mesh_merger.gd`)
