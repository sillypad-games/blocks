# Blocks Test Suite

All tests run headlessly via Godot 4 with **zero game dependencies**.

## Recommended: Standalone Zero-Dep CI

```bash
./tests/run_standalone_ci.sh
```

`run_standalone_ci.sh` copies `addons/blocks` into a temporary empty Godot 4 project (`tests/standalone_project/`), runs `--import`, and executes all six suites in order:

| # | Suite | Runner | Covers |
|---|---|---|---|
| 1 | Standalone Smoke | `standalone_project/run_standalone.gd` | `BlockLayers`, `BlockMaterials`, `BlockRegistry` (all category buckets + O(N) `clear()` + `get_block_at_position`), `BlockCollisionMerger` (`surface_at`, `placement_at`, `container_path_at`, `remove_block`, `prune_empty_roots`), `Block.params` / `params.<key>` overrides / `has_tag`, and `BlockBehavior` / `BlockBehaviorRegistry` / `BlockBehaviorRuntime`. |
| 2 | Core Blocks | `tests/run_tests.gd` | `Block` creation, `BlockFile` JSON/assembly loading, `BlockValidator`, `BlockBuilder` shapes & collision, `BlockRegistry` queries, `BlockVisuals`. |
| 3 | Collision Merger | `tests/run_collision_merger_tests.gd` | Grouping by `(layer, mask, stair_walkable)`, nodeless `PhysicsServer3D` compound shapes, `no_collision_merge` / Area3D trigger skips, runtime `remove_block()` compaction. |
| 4 | Mesh Merger | `tests/run_mesh_merger_tests.gd` | Merge floor, 40 m / 16 m chunking, internal-face culling, material grouping, `ARRAY_CUSTOM_R_FLOAT` tint, placement-invariant `ARRAY_COLOR` seed, `no_merge` skips. |
| 5 | Destruction Engine | `tests/run_destruction_tests.gd` | `BlockVoxelSlicer`, tracked merges (`hide_blocks`, `scorch_blocks`, `tint_blocks`, the batched `apply_batch_updates`, a block with two spans in one surface, `restore_all`), `BlockDestructionSystem` (HP falloff, immunity, collision removal, tower collapse, explosive chains, `BlockRegistry` sync, the cached world lookup and `refresh_world_cache()`, `reset_all()`). |
| 6 | Structural FEA & Dynamic Chunks | `tests/run_structural_fea_tests.gd` | `BlockStructuralSolver` (equilibrium, tension snapping, overturning, fracture waves, the split `begin_removal` / `continue_fracture` solve, per-building versions), predictive and async blasts, `BlockDynamicChunk`. |

## Running Individual Suites Inside a Host Project

```bash
godot --headless --path <project_dir> --script res://addons/blocks/tests/run_tests.gd
godot --headless --path <project_dir> --script res://addons/blocks/tests/run_collision_merger_tests.gd
godot --headless --path <project_dir> --script res://addons/blocks/tests/run_mesh_merger_tests.gd
godot --headless --path <project_dir> --script res://addons/blocks/tests/run_destruction_tests.gd
godot --headless --path <project_dir> --script res://addons/blocks/tests/run_structural_fea_tests.gd
```

Every runner exits `0` when all assertions pass and `1` on any failure.
