class_name NetTestUtil
extends RefCounted
## Tiny assertion helper shared by the net_* SceneTree tests.

var passed := 0
var failed := 0
var _case := ""
var _case_ok := true
var _detail := ""


func begin(name: String) -> void:
	end()
	_case = name
	_case_ok = true
	_detail = ""


func end() -> void:
	if _case.is_empty():
		return
	if _case_ok:
		passed += 1
		print("PASS  %s%s" % [_case, ("  [" + _detail + "]") if not _detail.is_empty() else ""])
	else:
		failed += 1
		print("FAIL  %s  -> %s" % [_case, _detail])
	_case = ""


func note(text: String) -> void:
	if _case_ok:
		_detail = text


func check(cond: bool, what: String) -> bool:
	if not cond and _case_ok:
		_case_ok = false
		_detail = what
	return cond


func eq(a: Variant, b: Variant, what: String) -> bool:
	return check(a == b, "%s: got %s, want %s" % [what, a, b])


func near(a: float, b: float, tol: float, what: String) -> bool:
	return check(absf(a - b) <= tol, "%s: got %.6f, want %.6f +-%.6f" % [what, a, b, tol])


func finish(tree: SceneTree, title: String) -> void:
	end()
	print("%s: %d passed, %d failed" % [title, passed, failed])
	tree.quit(1 if failed > 0 else 0)


## Ground stunts only: a server that never saw the rider in the air (mock
## transports, bots on rails) still accepts such a list.
const GROUND_STUNTS: Array[StringName] = [&"wheelie", &"stoppie", &"drift", &"burnout", &"grind_5050", &"grind_feeble", &"rail_transfer"]

## A stunt list ComboBankValidator accepts for `xp` (and `cash`) in
## `duration_s` on the least generous terms (tier 1 bike, heat 0, dry, no air
## seen): GROUND_STUNTS plus as many rail transfers as the claim needs. Too
## much XP for the time gives a list the server will refuse - on purpose.
static func stunts_for(xp: int, duration_s: float, cash: int = 0, mode: int = 0) -> Array:
	var v := ComboBankValidator.new()
	var ids: Array = GROUND_STUNTS.duplicate()
	var ctx := {"heat": 0, "bike_tier": 1, "wet_possible": false, "max_air_s": 0.0, "air_total_s": 0.0}
	while ids.size() < 96 and not v.validate(ids, duration_s, mode, xp, cash, ctx).ok:
		ids.append(&"rail_transfer")
	return ids


## COMBO_BANKED of a believable combo worth `xp`.
static func combo(xp: int, cash: int, duration_s: float, mode: int = 0) -> PackedByteArray:
	return NetMessages.encode_combo_banked(xp, cash, duration_s, mode, stunts_for(xp, duration_s, cash, mode))
