extends SceneTree
## Test runner for the Structural FEA & Dynamic Chunks test suite (Suite 6/6).
## Usage: godot --headless --path <project> --script res://addons/blocks/tests/run_structural_fea_tests.gd

func _init() -> void:
	var test_script := load("res://addons/blocks/tests/test_structural_fea.gd")
	if test_script == null:
		print("ERROR: Could not load test_structural_fea.gd")
		quit(1)
		return

	var instance: Node = test_script.new()
	root.add_child(instance)
