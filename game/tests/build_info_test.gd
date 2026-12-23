extends SceneTree
## BuildInfo (version stamp for the menu / about text):
##   godot --headless --path game -s res://tests/build_info_test.gd
## Runs in the project folder only: packaged builds leave tests/ out of the
## pack (scripts/export_presets.client.cfg), so there it checks the dev stamp.
## BuildInfo inside a packaged build is checked by scripts/test_packaging.sh,
## which starts the build on a small probe scene of its own.

var _fails := 0
var _checks := 0


func _check(ok: bool, what: String) -> void:
	_checks += 1
	if not ok:
		_fails += 1
		print("FAIL  ", what)


func _initialize() -> void:
	var d := BuildInfo.info()
	for key: String in ["version", "commit", "dirty", "date", "flavour", "packaged", "engine"]:
		_check(d.has(key), "info() has " + key)
	_check(d["version"] == str(ProjectSettings.get_setting("application/config/version")) or d["packaged"],
			"dev version comes from project.godot")
	_check(not BuildInfo.version_string().is_empty(), "version_string not empty")
	_check(BuildInfo.version_string().begins_with(d["version"]), "version_string starts with the version")
	_check(BuildInfo.about_text().contains(BuildInfo.version_string()), "about_text contains the version")
	_check(BuildInfo.about_text().contains("Godot"), "about_text names the engine")
	if not d["packaged"]:
		_check(d["flavour"] == "dev", "an unpackaged run is flavour dev")
		_check(BuildInfo.version_string().ends_with("dev)"), "dev run says so: " + BuildInfo.version_string())
	_check(BuildInfo.parse_stamp("not json").is_empty(), "bad stamp is ignored")
	_check(BuildInfo.parse_stamp("[1,2]").is_empty(), "non-object stamp is ignored")
	_check(BuildInfo.parse_stamp('{"version":"9.9.9","commit":"abc1234"}').get("commit") == "abc1234", "stamp parses")
	print("build info: ", BuildInfo.version_string())
	if _fails == 0:
		print("BUILD INFO TEST: PASS (%d checks)" % _checks)
	else:
		print("BUILD INFO TEST: FAIL (%d of %d)" % [_fails, _checks])
	quit(1 if _fails > 0 else 0)
