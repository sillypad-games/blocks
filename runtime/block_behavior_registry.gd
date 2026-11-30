class_name BlockBehaviorRegistry
## Game-agnostic allowlist of block behaviors keyed by id.
##
## Level JSON names a behavior id (`properties.behavior.id`) and never points at
## an arbitrary script path. Games register their behavior classes at boot via
## `BlockBehaviorRegistry.register()` or `BlockBehaviorRegistry.register_many()`.

static var _scripts: Dictionary = {}


## Register a single behavior script under `id`.
static func register(id: String, script: Script) -> void:
	if id.is_empty() or script == null:
		return
	_scripts[id] = script


## Register a map of `{id: Script}` pairs.
static func register_many(map: Dictionary) -> void:
	for id: String in map:
		register(id, map[id])


## Remove a behavior registration.
static func unregister(id: String) -> void:
	_scripts.erase(id)


## Clear all registered behaviors (primarily for unit tests).
static func clear() -> void:
	_scripts.clear()


## True if a behavior with this id is registered.
static func has_behavior(id: String) -> bool:
	return _scripts.has(id)


## Instantiate a registered behavior by id. Returns null with a warning if
## unknown or if the script does not extend BlockBehavior.
static func create(id: String) -> BlockBehavior:
	if not _scripts.has(id):
		push_warning("[BlockBehaviorRegistry] Unknown behavior id '%s' — ignoring." % id)
		return null
	var script: Script = _scripts[id]
	var inst = script.new()
	if inst is BlockBehavior:
		return inst
	push_warning("[BlockBehaviorRegistry] Behavior '%s' does not extend BlockBehavior." % id)
	return null


## All registered behavior ids.
static func ids() -> Array:
	return _scripts.keys()
