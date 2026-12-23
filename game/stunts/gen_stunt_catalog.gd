extends SceneTree
## Regenerates the stunt catalog resources from StuntSource:
##
##   godot --headless --path game -s res://stunts/gen_stunt_catalog.gd            # write
##   godot --headless --path game -s res://stunts/gen_stunt_catalog.gd -- --check # compare only
##
## Writes res://data/stunts/<id>.tres for every row of StuntSource.STUNTS and
## res://data/stunts/stunt_tuning.tres (tuning + support stunts), and removes
## .tres files of stunts that are no longer in the table. With --check nothing
## is written; the exit code is 1 when a file is missing, stale or orphaned.

const DEF_PROPS: PackedStringArray = [
	"id", "display_name", "order", "tier", "category", "difficulty", "base_xp", "base_cash",
	"per_second", "event_ids", "counts_for_combo", "max_seconds", "requirement", "params",
]


func _initialize() -> void:
	var check := OS.get_cmdline_user_args().has("--check")
	var problems := run(check)
	for line in problems:
		print("  " + line)
	if check:
		print("STUNT CATALOG CHECK: %s" % ("UP TO DATE" if problems.is_empty() else "STALE (%d)" % problems.size()))
		quit(0 if problems.is_empty() else 1)
	else:
		print("STUNT CATALOG: wrote %d stunts + tuning to %s" % [StuntSource.STUNTS.size(), StuntCatalog.DIR])
		quit(0)


## Returns what differs (check) or what was written / removed.
static func run(check: bool) -> PackedStringArray:
	var out := PackedStringArray()
	var source := StuntCatalog.from_source()
	var wanted := {StuntCatalog.TUNING_FILE: true}
	DirAccess.make_dir_recursive_absolute(StuntCatalog.DIR)
	for def in source.stunts:
		var file := "%s.tres" % def.id
		wanted[file] = true
		var path := StuntCatalog.DIR.path_join(file)
		if check:
			var disk: Resource = ResourceLoader.load(path, "", ResourceLoader.CACHE_MODE_IGNORE) if ResourceLoader.exists(path) else null
			if not (disk is StuntDefinition):
				out.append("missing: " + file)
			else:
				out.append_array(diff_definition(disk, def, file))
		else:
			def.take_over_path(path)
			if ResourceSaver.save(def, path) != OK:
				out.append("could not write " + path)
	var tuning_path := StuntCatalog.DIR.path_join(StuntCatalog.TUNING_FILE)
	if check:
		var disk: Resource = ResourceLoader.load(tuning_path, "", ResourceLoader.CACHE_MODE_IGNORE) if ResourceLoader.exists(tuning_path) else null
		if not (disk is StuntTuning):
			out.append("missing: " + StuntCatalog.TUNING_FILE)
		else:
			out.append_array(diff_tuning(disk, source.tuning))
	else:
		source.tuning.take_over_path(tuning_path)
		if ResourceSaver.save(source.tuning, tuning_path) != OK:
			out.append("could not write " + tuning_path)
	var d := DirAccess.open(StuntCatalog.DIR)
	if d != null:
		for f in d.get_files():
			if f.ends_with(".tres") and not wanted.has(f):
				if check:
					out.append("orphan: " + f)
				else:
					d.remove(f)
					out.append("removed " + f)
	return out


static func diff_definition(a: StuntDefinition, b: StuntDefinition, label: String) -> PackedStringArray:
	var out := PackedStringArray()
	for prop in DEF_PROPS:
		if not same(a.get(prop), b.get(prop)):
			out.append("%s: %s is %s, source says %s" % [label, prop, a.get(prop), b.get(prop)])
	return out


static func diff_tuning(a: StuntTuning, b: StuntTuning) -> PackedStringArray:
	var out := PackedStringArray()
	for key: String in StuntSource.TUNING:
		if not same(a.get(key), b.get(key)):
			out.append("stunt_tuning.tres: %s is %s, source says %s" % [key, a.get(key), b.get(key)])
	if a.support.size() != b.support.size():
		out.append("stunt_tuning.tres: %d support stunts, source has %d" % [a.support.size(), b.support.size()])
	else:
		for i in a.support.size():
			out.append_array(diff_definition(a.support[i], b.support[i], "support[%d]" % i))
	return out


## Value equality that survives a save / load round trip (float32 arrays,
## typed arrays, StringName vs String keys).
static func same(x: Variant, y: Variant) -> bool:
	if x is Dictionary and y is Dictionary:
		if (x as Dictionary).size() != (y as Dictionary).size():
			return false
		for key: Variant in x:
			if not (y as Dictionary).has(key) or not same(x[key], y[key]):
				return false
		return true
	if (x is Array or x is PackedFloat32Array) and (y is Array or y is PackedFloat32Array):
		if x.size() != y.size():
			return false
		for i: int in x.size():
			if not same(x[i], y[i]):
				return false
		return true
	if (x is float or x is int) and (y is float or y is int):
		return is_equal_approx(float(x), float(y))
	if (x is String or x is StringName) and (y is String or y is StringName):
		return str(x) == str(y)
	return x == y
