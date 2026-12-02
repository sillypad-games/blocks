extends SceneTree
## Test runner for the Destructible Blocks Engine test suite.
## Usage: godot --headless --path <project> --script res://addons/blocks/tests/run_destruction_tests.gd

func _init() -> void:
	var test_script := load("res://addons/blocks/tests/test_destruction.gd")
	if test_script == null:
		print("ERROR: Could not load test_destruction.gd")
		quit(1)
		return

	var instance: Node = test_script.new()
	root.add_child(instance)
