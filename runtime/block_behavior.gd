class_name BlockBehavior
extends Node3D
## Base class for a shareable block/assembly behavior — the "brain" that rides
## along with geometry. Attached as a child of the container Node3D so it
## inherits _process / _unhandled_input from the scene tree and is freed
## automatically when the container is unloaded.
##
## Extends Node3D (not Node) so visual children parented under the behavior
## inherit the host's world transform.
##
## Behaviors are referenced by registered name from JSON (`properties.behavior.id`)
## and resolved through BlockBehaviorRegistry. Subclasses override `_on_attach()`
## and `teardown()`, using `find_part(name)` to grab named child blocks cleanly
## (degrading gracefully when a host lacks a part).

## The container Node3D this behavior is attached to.
var host: Node3D = null

## Semantic part name -> Node3D gathered from the host assembly's named children.
var parts: Dictionary = {}

## Behavior params from `properties.behavior.params` (or runtime attach call).
var params: Dictionary = {}

## World root where projectiles, VFX, and loose nodes may be spawned.
var world_root: Node3D = null


## Called by BlockBehaviorRuntime right after adding the behavior to the tree.
func setup(p_host: Node3D, p_parts: Dictionary, p_params: Dictionary, p_world_root: Node3D) -> void:
	host = p_host
	parts = p_parts
	params = p_params
	world_root = p_world_root
	_on_attach()


## Override in subclasses to build the runtime rig and read params.
func _on_attach() -> void:
	pass


## Look up a named part's Node3D. Returns null if absent or freed.
func find_part(part_name: String) -> Node3D:
	var n = parts.get(part_name, null)
	if n != null and is_instance_valid(n):
		return n
	return null


## Read a param with a typed default.
func param(key: String, default_value: Variant) -> Variant:
	return params.get(key, default_value)


## Decorative behaviors that take no input can override this to return true so
## they keep running inside an editor/studio preview.
func is_studio_safe() -> bool:
	return false


## Whether this behavior builds and owns its own visual nodes (true) rather than
## reparenting/animating the host's authored geometry (false).
func owns_geometry() -> bool:
	return false


## Advisory rig kind for editors: "none", "pivot_declared", or "pivot_runtime".
func rig_kind() -> String:
	return "none"


## True inverse of `_on_attach()`. Called by BlockBehaviorRuntime.detach() before
## freeing the behavior so a re-attach starts from a clean host.
func teardown() -> void:
	pass
