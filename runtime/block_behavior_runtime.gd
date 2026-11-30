class_name BlockBehaviorRuntime
extends RefCounted
## Attaches registered BlockBehaviors to built block/assembly containers.
##
## A behavior is declared in JSON (`properties.behavior`) and stamped onto the
## container Node3D as a `world_behavior` meta (`{"id": ..., "params": {...}}`).
## `attach_to_tree()` walks any built subtree and attaches all declared behaviors;
## `attach()` / `detach()` support live runtime attachment and clean teardown.

const _ATTACHED_FLAG := "_world_behavior_attached"

var _world_root: Node3D = null


func set_world_root(world_root: Node3D) -> void:
	_world_root = world_root


## Walk a built subtree and attach any declared-but-unattached behaviors.
## Idempotent: containers already marked with `_ATTACHED_FLAG` are skipped.
func attach_to_tree(root: Node, studio_mode: bool = false) -> int:
	if root == null or not is_instance_valid(root):
		return 0
	var count := 0
	if root is Node3D and root.has_meta("world_behavior") and not root.get_meta(_ATTACHED_FLAG, false):
		var decl: Dictionary = root.get_meta("world_behavior")
		if attach(root, str(decl.get("id", "")), decl.get("params", {}), studio_mode) != null:
			count += 1
	for child in root.get_children():
		count += attach_to_tree(child, studio_mode)
	return count


## Hook for subclasses (e.g. game-level registries) to instantiate a behavior.
func _create_behavior(behavior_id: String) -> BlockBehavior:
	return BlockBehaviorRegistry.create(behavior_id)


## Attach a behavior to an already-built container. Idempotent — a container
## only ever gets one behavior instance until `detach()` is called.
func attach(container: Node3D, behavior_id: String, params: Dictionary = {},
		studio_mode: bool = false) -> BlockBehavior:
	if container == null or not is_instance_valid(container):
		return null
	if container.get_meta(_ATTACHED_FLAG, false):
		return null
	if behavior_id.is_empty():
		return null
	var behavior := _create_behavior(behavior_id)
	if behavior == null:
		return null
	if studio_mode and not behavior.is_studio_safe():
		behavior.free()
		return null

	var parts := _gather_parts(container)
	container.set_meta(_ATTACHED_FLAG, true)
	container.add_child(behavior)
	var wr: Node3D = _world_root if (_world_root != null and is_instance_valid(_world_root)) else null
	behavior.setup(container, parts, params, wr)
	return behavior


## Remove any behavior previously attached to this container (calls `teardown()`,
## frees the node, and clears the attached flag so `attach()` can run again).
func detach(container: Node3D) -> void:
	if container == null or not is_instance_valid(container):
		return
	if container.has_meta(_ATTACHED_FLAG):
		container.remove_meta(_ATTACHED_FLAG)
	for child in container.get_children():
		if child is BlockBehavior:
			(child as BlockBehavior).teardown()
			child.queue_free()


## Map authored part name -> Node3D for an assembly container.
func _gather_parts(container: Node3D) -> Dictionary:
	var out: Dictionary = {}
	_collect_named_node3d(container, out)
	return out


func _collect_named_node3d(node: Node, out: Dictionary) -> void:
	for child in node.get_children():
		if child is Node3D:
			var nm: String = child.name
			if not nm.is_empty() and not out.has(nm):
				out[nm] = child
		_collect_named_node3d(child, out)
