extends SceneTree
## Writes the licence text of the Godot engine and of every third-party
## component built into it to the file named after "--" (scripts/package.sh).
##   godot --headless --path game -s scripts/dump_engine_licenses.gd -- /abs/out.txt


func _initialize() -> void:
	var args := OS.get_cmdline_user_args()
	if args.is_empty():
		printerr("usage: -s dump_engine_licenses.gd -- /abs/out.txt")
		quit(2)
		return
	var out: PackedStringArray = []
	out.append("Godot Engine %s" % Engine.get_version_info().get("string", ""))
	out.append("https://godotengine.org")
	out.append("")
	out.append(Engine.get_license_text())
	out.append("")
	out.append("=".repeat(78))
	out.append("Third-party components built into the engine")
	out.append("=".repeat(78))
	for component: Dictionary in Engine.get_copyright_info():
		out.append("")
		out.append("%s" % component.get("name", ""))
		for part: Dictionary in component.get("parts", []):
			for line: String in part.get("copyright", []):
				out.append("    (c) %s" % line)
			out.append("    License: %s" % part.get("license", ""))
	var licenses: Dictionary = Engine.get_license_info()
	var names: Array = licenses.keys()
	names.sort()
	for license_name: String in names:
		out.append("")
		out.append("=".repeat(78))
		out.append(license_name)
		out.append("=".repeat(78))
		out.append(str(licenses[license_name]))
	var f := FileAccess.open(args[0], FileAccess.WRITE)
	if f == null:
		printerr("cannot write ", args[0])
		quit(1)
		return
	f.store_string("\n".join(out) + "\n")
	f.close()
	quit(0)
