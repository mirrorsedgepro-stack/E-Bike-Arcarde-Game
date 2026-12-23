class_name InputHub
extends RefCounted
## Safe access to the InputDeviceManager autoload from class scripts (scripts
## run with `godot -s` have no autoloads; everything here then answers with
## the defaults).

static func manager() -> Node:
	var loop := Engine.get_main_loop() as SceneTree
	return loop.root.get_node_or_null(^"InputDeviceManager") if loop != null and loop.root != null else null


static func bindings() -> InputBindings:
	var m := manager()
	return m.get(&"bindings") as InputBindings if m != null else null


static func setting(key: String) -> Variant:
	var b := bindings()
	return b.settings.get(key, InputBindings.SETTING_DEFAULTS.get(key)) if b != null else InputBindings.SETTING_DEFAULTS.get(key)


static func is_kbm() -> bool:
	var m := manager()
	return m == null or int(m.get(&"device")) == 0


static func label(action: StringName) -> String:
	var m := manager()
	if m != null:
		return str(m.call(&"label", action))
	for a: Dictionary in InputBindings.ACTIONS:
		if a.id == action and not (a.keys as Array).is_empty():
			return InputBindings.spec_label(str(a.keys[0]))
	return "-"
