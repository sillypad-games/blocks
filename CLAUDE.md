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

## Directory Layout

- `core/`: `Block` resource, `BlockCategories`, `BlockValidator`
- `config/`: `BlockLayers` (game-agnostic collision layer registry)
- `io/`: `BlockFile` (JSON <-> `Block` + assembly expansion + `overrides` + `extra_children` + `deleted_children`)
- `building/`: `BlockBuilder`, `BlockVisuals`, `BlockMaterials`, `BlockMeshMerger`, `BlockCollisionMerger`, `BlockShapeGen`
- `registry/`: `BlockRegistry` (spatial hash grid + category buckets + O(N) clear)
- `runtime/`: `BlockBehavior`, `BlockBehaviorRegistry`, `BlockBehaviorRuntime`
- `tests/`: Standalone zero-dep CI runner (`run_standalone_ci.sh`), core/mesh-merger/collision-merger suites

## Running Tests

```bash
# Zero-dependency standalone CI (recommended — runs in an empty Godot project)
./tests/run_standalone_ci.sh
```
