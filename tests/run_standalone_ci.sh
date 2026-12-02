#!/usr/bin/env bash
set -euo pipefail

# Proves addons/blocks parses and passes ALL test suites in a completely empty
# Godot 4 project with ZERO FrogMog files present.
GODOT="${GODOT:-/Applications/Godot.app/Contents/MacOS/Godot}"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
BLOCKS_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
TMP_PROJ="$(mktemp -d /tmp/blocks_standalone_XXXXXX)"
trap 'rm -rf "$TMP_PROJ"' EXIT

mkdir -p "$TMP_PROJ/addons/blocks" "$TMP_PROJ/assets/shaders" "$TMP_PROJ/assets/meshes/organic"
cp "$SCRIPT_DIR/standalone_project/project.godot" "$TMP_PROJ/project.godot"
cp "$SCRIPT_DIR/standalone_project/run_standalone.gd" "$TMP_PROJ/run_standalone.gd"
cp "$SCRIPT_DIR/standalone_project/assets/shaders/"*.gdshader "$TMP_PROJ/assets/shaders/"

rsync -a \
  --exclude '.git' \
  --exclude 'tests/standalone_project' \
  --exclude '*.uid' \
  "$BLOCKS_DIR/" "$TMP_PROJ/addons/blocks/"

"$GODOT" --headless --path "$TMP_PROJ" --import --quit >/dev/null 2>&1 || true

echo "=== 1/6: Standalone Zero-Dep Smoke ==="
"$GODOT" --headless --path "$TMP_PROJ" --script res://run_standalone.gd
echo "=== 2/6: Core Blocks Suite ==="
"$GODOT" --headless --path "$TMP_PROJ" --script res://addons/blocks/tests/run_tests.gd
echo "=== 3/6: Collision Merger Suite ==="
"$GODOT" --headless --path "$TMP_PROJ" --script res://addons/blocks/tests/run_collision_merger_tests.gd
echo "=== 4/6: Mesh Merger Suite ==="
"$GODOT" --headless --path "$TMP_PROJ" --script res://addons/blocks/tests/run_mesh_merger_tests.gd
echo "=== 5/6: Destruction Engine Suite ==="
"$GODOT" --headless --path "$TMP_PROJ" --script res://addons/blocks/tests/run_destruction_tests.gd
echo "=== 6/6: Structural FEA & Dynamic Chunks Suite ==="
"$GODOT" --headless --path "$TMP_PROJ" --script res://addons/blocks/tests/run_structural_fea_tests.gd
