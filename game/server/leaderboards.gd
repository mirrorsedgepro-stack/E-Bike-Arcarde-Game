class_name Leaderboards
extends RefCounted
## Live stunt / lap leaderboards, persisted to a small JSON file on the server.
## Keyed by player NAME (a LAN game has no accounts). Boards:
##   "best_combo"   highest single banked combo score      (higher is better)
##   "total_score"  sum of banked combo scores, all time    (higher is better)
##   "lap:<venue>"  best valid lap in ms                    (lower is better)
## The named rail-spot records (`spots`, SpotRecordStore) live in the same
## file under "spots" and are saved by the same save_file() call.

const VERSION := 1
const MAX_ROWS := 50

var max_combo_score := 2_000_000   ## sanity cap per banked combo
var max_multiplier := 25.0
var path := ""
var dirty := false:
	get:
		return dirty or spots.dirty
var spots := SpotRecordStore.new()   ## "king of the rail" records (one holder per spot / mode / board)
var _boards: Dictionary = {}       ## board -> { name: value }


static func lower_is_better(board: String) -> bool:
	return board.begins_with("lap:")


## Validates a client's "combo banked" report. Returns the accepted score or
## -1 when it is implausible.
func validate_combo(score: int, multiplier: float, stunts: int) -> int:
	if score <= 0 or score > max_combo_score:
		return -1
	if multiplier < 1.0 or multiplier > max_multiplier or stunts < 1:
		return -1
	return score


## Records a result. Returns true when the board's top-N view may have changed.
func submit(board: String, name: String, value: int) -> bool:
	if name.is_empty() or value <= 0:
		return false
	var b: Dictionary = _boards.get(board, {})
	_boards[board] = b
	var old: int = b.get(name, 0)
	var better := old == 0 or (value < old if lower_is_better(board) else value > old)
	if not better:
		return false
	b[name] = value
	if b.size() > MAX_ROWS:
		var rows := top(board, MAX_ROWS)
		b.clear()
		for r: Dictionary in rows:
			b[r.name] = r.value
	dirty = true
	return true


func add(board: String, name: String, delta: int) -> void:
	if name.is_empty() or delta <= 0:
		return
	var b: Dictionary = _boards.get(board, {})
	_boards[board] = b
	b[name] = mini(int(b.get(name, 0)) + delta, 0xFFFFFFFF)
	dirty = true


func get_value(board: String, name: String) -> int:
	return (_boards.get(board, {}) as Dictionary).get(name, 0)


## Top `n` rows: [{ "name", "value" }], best first.
func top(board: String, n: int = 10) -> Array:
	var b: Dictionary = _boards.get(board, {})
	var rows: Array = []
	for name: String in b:
		rows.append({"name": name, "value": int(b[name])})
	var asc := lower_is_better(board)
	rows.sort_custom(func(x: Dictionary, y: Dictionary) -> bool:
		if x.value != y.value:
			return x.value < y.value if asc else x.value > y.value
		return x.name < y.name)
	return rows.slice(0, n)


func board_names() -> Array:
	return _boards.keys()


func load_file(p_path: String) -> bool:
	path = p_path
	if not FileAccess.file_exists(path):
		return false
	var data: Variant = JSON.parse_string(FileAccess.get_file_as_string(path))
	if typeof(data) != TYPE_DICTIONARY or typeof(data.get("boards")) != TYPE_DICTIONARY:
		return false
	_boards.clear()
	spots.from_json(data.get("spots"))
	for board: Variant in data.boards:
		if typeof(data.boards[board]) != TYPE_DICTIONARY:
			continue
		var b: Dictionary = {}
		for name: Variant in data.boards[board]:
			b[str(name).substr(0, NetProtocol.MAX_NAME_BYTES)] = int(data.boards[board][name])
		_boards[str(board)] = b
	dirty = false
	return true


## Writes atomically (temp file + rename). False on I/O error.
func save_file() -> bool:
	if path.is_empty():
		return false
	var tmp := path + ".tmp"
	var f := FileAccess.open(tmp, FileAccess.WRITE)
	if f == null:
		return false
	f.store_string(JSON.stringify({"version": VERSION, "boards": _boards, "spots": spots.to_json()}, "\t"))
	f.close()
	if DirAccess.rename_absolute(tmp, path) != OK:
		return false
	dirty = false
	spots.dirty = false
	return true
