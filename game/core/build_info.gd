class_name BuildInfo
extends RefCounted
## Version stamp of the running build, for the main menu / about text.
##
##     label.text = BuildInfo.version_string()      # "0.3.0 (af475dc)" / "0.3.0 (af475dc+, dev)"
##     about.text = BuildInfo.about_text()          # several lines: version, date, engine, assets
##
## A packaged build (scripts/package.sh) carries res://build_info.json, written
## from git at packaging time. A run from the project folder has no such file:
## the version comes from project.godot and the commit is read from ../.git if
## it is there (no git process is started).

const STAMP_PATH := "res://build_info.json"

static var _cache: Dictionary = {}


## Everything known about the build:
## `version` (project.godot), `commit` (short hash or ""), `dirty` (uncommitted
## changes at packaging time), `date` (UTC, ISO 8601, "" for a dev run),
## `flavour` ("release" | "private" = contains the owner's local assets |
## "dev"), `packaged` (bool), `engine` (Godot version).
static func info() -> Dictionary:
	if not _cache.is_empty():
		return _cache
	var d := {
		"version": str(ProjectSettings.get_setting("application/config/version", "0.0.0")),
		"commit": "",
		"dirty": false,
		"date": "",
		"flavour": "dev",
		"packaged": false,
		"engine": str(Engine.get_version_info().get("string", "")),
	}
	var stamp := _read_stamp()
	if not stamp.is_empty():
		for key: String in ["version", "commit", "date", "flavour"]:
			if stamp.get(key) is String and not (stamp[key] as String).is_empty():
				d[key] = stamp[key]
		d["dirty"] = stamp.get("dirty", false) == true
		d["packaged"] = true
	else:
		d["commit"] = _commit_from_git_dir()
	_cache = d
	return d


## One line: "0.3.0 (af475dc)", "0.3.0 (af475dc+)" when built from a modified
## tree, with ", dev" when run from the project folder and ", private" for a
## build that contains the owner's local assets.
static func version_string() -> String:
	var d := info()
	var bits: PackedStringArray = []
	if not (d["commit"] as String).is_empty():
		bits.append((d["commit"] as String) + ("+" if d["dirty"] else ""))
	if d["flavour"] != "release":
		bits.append(d["flavour"] as String)
	if bits.is_empty():
		return d["version"]
	return "%s (%s)" % [d["version"], ", ".join(bits)]


## Multi-line text for an about box.
static func about_text() -> String:
	var d := info()
	var lines: PackedStringArray = []
	lines.append("%s %s" % [ProjectSettings.get_setting("application/config/name", "Game"), version_string()])
	if not (d["date"] as String).is_empty():
		lines.append("Built %s" % d["date"])
	lines.append("Godot %s" % d["engine"])
	if d["flavour"] == "private":
		lines.append("Private build: contains locally supplied models and map data. Do not share.")
	lines.append("Third-party credits: ATTRIBUTION.md")
	return "\n".join(lines)


## Forget the cached answer (tests).
static func reset_cache() -> void:
	_cache = {}


## Parses stamp text; {} when it is not a JSON object. Exposed for tests.
static func parse_stamp(text: String) -> Dictionary:
	var json := JSON.new()          # not JSON.parse_string(): that prints an engine error on bad input
	if json.parse(text) != OK:
		return {}
	return json.data if json.data is Dictionary else {}


static func _read_stamp() -> Dictionary:
	if not FileAccess.file_exists(STAMP_PATH):
		return {}
	return parse_stamp(FileAccess.get_file_as_string(STAMP_PATH))


static func _commit_from_git_dir() -> String:
	if OS.has_feature("template"):
		return ""          # exported build without a stamp: nothing to read
	var git_dir := ProjectSettings.globalize_path("res://").path_join("../.git").simplify_path()
	var head := FileAccess.get_file_as_string(git_dir.path_join("HEAD")).strip_edges()
	if head.is_empty():
		return ""
	if not head.begins_with("ref: "):
		return head.substr(0, 7)       # detached HEAD
	var ref := head.substr(5)
	var hash_text := FileAccess.get_file_as_string(git_dir.path_join(ref)).strip_edges()
	if hash_text.is_empty():
		for line in FileAccess.get_file_as_string(git_dir.path_join("packed-refs")).split("\n"):
			if line.ends_with(" " + ref):
				hash_text = line.get_slice(" ", 0)
				break
	return hash_text.substr(0, 7)
