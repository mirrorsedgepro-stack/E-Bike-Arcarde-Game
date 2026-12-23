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
