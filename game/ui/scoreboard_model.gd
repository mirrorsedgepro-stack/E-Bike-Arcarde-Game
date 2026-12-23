class_name ScoreboardModel
extends RefCounted
## Data behind the top-right scoreboard: every player's best single banked
## combo of the current map session, best first. No nodes (tests/scoreboard_test.gd).
##
## Online the rows come from the server (MSG_SCOREBOARD); offline there is one
## row, the local player, fed by report_local(). `personal_best` is the
## player's all-time best on this map (SaveGame section "scores").

const MAX_ROWS := 8

var rows: Array = []               ## [{ id, name, mode, best }] sorted
var local_id := 0
var online := false
var personal_best := 0
## Bumped on every change the view has to redraw for.
var revision := 0


## Replaces the board (server data). Sorted here too: never trust the order.
func set_rows(p_rows: Array, p_local_id: int) -> void:
	rows = []
	for r: Dictionary in p_rows:
		rows.append({"id": int(r.get("id", 0)), "name": str(r.get("name", "?")),
				"mode": clampi(int(r.get("mode", 0)), 0, HandlingMode.COUNT - 1), "best": maxi(int(r.get("best", 0)), 0)})
	rows.sort_custom(_before)
	local_id = p_local_id
	online = true
	revision += 1


## Offline: a single local row (best kept across calls unless `reset`).
func set_offline(name: String, mode: int, reset: bool = false) -> void:
	var best := 0
	if not reset and not online and not rows.is_empty():
		best = int(rows[0].best)
	online = false
	local_id = 1
	rows = [{"id": 1, "name": name, "mode": clampi(mode, 0, HandlingMode.COUNT - 1), "best": best}]
	revision += 1


## A locally banked combo. Updates the personal best always and the local row
## when offline (online the server answers with a new board). True when
## something visible changed.
func report_local(score: int) -> bool:
	var changed := false
	if score > personal_best:
		personal_best = score
		changed = true
	if not online:
		for r: Dictionary in rows:
			if int(r.id) == local_id and score > int(r.best):
				r.best = score
				changed = true
	if changed:
		revision += 1
	return changed


func set_local_mode(mode: int) -> void:
	for r: Dictionary in rows:
		if int(r.id) == local_id and int(r.mode) != mode:
			r.mode = clampi(mode, 0, HandlingMode.COUNT - 1)
			revision += 1


func local_best() -> int:
	for r: Dictionary in rows:
		if int(r.id) == local_id:
			return int(r.best)
	return 0


## What the panel draws: at most `max_rows` of
##   { rank, id, name, tag ("R" / "A"), best, local }
## The top rows, and - when the local player is further down - the top
## max_rows - 1 plus the local player's row with its real rank.
func display_rows(max_rows: int = MAX_ROWS) -> Array:
	var out: Array = []
	var local_index := -1
	for i: int in rows.size():
		if int(rows[i].id) == local_id:
			local_index = i
	var n := mini(rows.size(), max_rows)
	var top := n
	if local_index >= max_rows:
		top = max_rows - 1
	for i: int in top:
		out.append(_display(i))
	if local_index >= max_rows:
		out.append(_display(local_index))
	return out


func _display(i: int) -> Dictionary:
	var r: Dictionary = rows[i]
	return {"rank": i + 1, "id": r.id, "name": r.name, "tag": HandlingMode.tag(int(r.mode)), "best": r.best,
			"local": int(r.id) == local_id}


static func _before(a: Dictionary, b: Dictionary) -> bool:
	return a.best > b.best if a.best != b.best else a.id < b.id


## "12,345"
static func format_score(value: int) -> String:
	var s := str(absi(value))
	var out := ""
	while s.length() > 3:
		out = "," + s.right(3) + out
		s = s.left(s.length() - 3)
	return ("-" if value < 0 else "") + s + out
