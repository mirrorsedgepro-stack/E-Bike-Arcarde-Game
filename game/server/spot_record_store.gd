class_name SpotRecordStore
extends RefCounted
## "King of the rail": the records of the named rail spots (RailCatalog spots)
## and the plausibility check of a client's SPOT_RESULT.
##
## Per map, per spot and per handling mode there are two boards, each with ONE
## holder (best-only, a tie keeps the first holder):
##   distance   longest grind on the spot, in cm
##   xp         highest XP of a combo that contained a grind on the spot
## so every spot has four values: (realistic, arcade) x (distance, xp). The
## conceptual board key is "spot:<map>:<mode>:<dist|xp>:<spot_id>" (key()).
##
## It is owned by Leaderboards (`Leaderboards.spots`) and saved in the same
## JSON file by the same code path, under "spots":
##   { "<map>": { "<spot_id>": { "realistic": { "dist_cm", "dist_by", "xp", "xp_by" }, "arcade": {...} } } }
## It is not a set of Leaderboards boards because those are top-N lists keyed
## by player name that are all sent to every joiner as LEADERBOARD messages
## (4 boards per spot would be hundreds of messages) and their names are
## limited to 32 bytes; a spot record is a single holder and travels in the
## paged SPOT_RECORDS message.
##
## Authority: the client measures the grind (it has the rail contact at the
## physics rate), the server decides whether to believe it (validate()).

const BOARD_DISTANCE := &"dist"
const BOARD_XP := &"xp"

const OK := 0
const REASON_UNKNOWN_SPOT := 1     ## no rail catalog for the map, or the spot is not in it
const REASON_DISTANCE := 2         ## shorter than min_distance_m or longer than the rail allows
const REASON_DURATION := 3         ## zero, longer than max_duration_s, or too short for the distance
const REASON_SPEED := 4            ## average, entry or peak speed above max_speed
const REASON_XP := 5               ## XP above the cap for that distance
const REASON_POSITION := 6         ## the player's last validated position is not near the spot
const REASON_COMBO := 7            ## an XP claim without a recent validated combo that listed a grind and paid at least that much (ServerCore)
const REASON_NAMES: PackedStringArray = ["ok", "unknown_spot", "distance", "duration", "speed", "xp", "position", "combo_not_validated"]

var min_distance_m := 1.0          ## a shorter slide is not a record attempt
var length_factor := 1.05          ## distance <= spot length x this + length_slack_m
var length_slack_m := 0.5
var max_speed := 60.0              ## m/s along a rail (216 km/h)
var max_duration_s := 60.0
var xp_base := 5000                ## XP <= xp_base + xp_per_m x distance (and <= xp_max)
var xp_per_m := 2500.0
var xp_max := 2_000_000            ## same bound as Leaderboards.max_combo_score
var reach_m := 150.0               ## player within spot length + this of the spot's mid (horizontal)

var dirty := false
var rejected := 0                  ## results refused by validate() since start
var _maps: Dictionary = {}         ## map id -> { spot id (String) -> [rec realistic, rec arcade] }
								   ## rec = { dist_cm, dist_by, xp, xp_by }


static func key(map_id: String, spot_id: String, mode: int, board: StringName) -> String:
	return "spot:%s:%s:%s:%s" % [map_id, NetProtocol.MODE_NAMES[clampi(mode, 0, NetProtocol.MODE_COUNT - 1)], board, spot_id]


## XP a grind of `distance_m` may claim at most.
func xp_cap(distance_m: float) -> int:
	return mini(xp_base + int(xp_per_m * maxf(distance_m, 0.0)), xp_max)


## Checks a decoded SPOT_RESULT (NetMessages.decode_spot_result) against the
## spot (`info`: RailCatalog.spot_info(), {} = unknown) and the player's last
## validated bike position (`has_pos` false = the server has none: refused,
## a rider who never uploaded a snapshot cannot have ground a rail).
## Returns OK or a REASON_*.
func validate(info: Dictionary, d: Dictionary, has_pos: bool, pos: Vector3) -> int:
	if info.is_empty():
		return REASON_UNKNOWN_SPOT
	var length := float(info.get("length_m", 0.0))
	var dist := float(d.get("distance_m", 0.0))
	if dist < min_distance_m or dist > length * length_factor + length_slack_m:
		return REASON_DISTANCE
	var dur := float(d.get("duration_ms", 0)) * 0.001
	if dur <= 0.0 or dur > max_duration_s or dur < dist / max_speed:
		return REASON_DURATION
	var entry := float(d.get("entry_speed", 0.0))
	var peak := float(d.get("peak_speed", 0.0))
	# The average cannot beat the peak (10 % + 1 m/s for quantisation and the
	# client's sampling of the peak).
	if entry > max_speed or peak > max_speed or dist / dur > max_speed or dist / dur > peak * 1.1 + 1.0:
		return REASON_SPEED
	if int(d.get("xp", 0)) > xp_cap(dist):
		return REASON_XP
	if not has_pos:
		return REASON_POSITION
	var mid: Vector3 = info.get("mid", Vector3.ZERO)
	var dx := pos.x - mid.x
	var dz := pos.z - mid.z
	var reach := length + reach_m
	if dx * dx + dz * dz > reach * reach:
		return REASON_POSITION
	return OK


## Records an accepted result (best-only on both boards). Returns the boards
## that changed: [] | [BOARD_DISTANCE] | [BOARD_XP] | both.
func submit(map_id: String, spot_id: String, mode: int, name: String, distance_cm: int, xp: int) -> Array[StringName]:
	var changed: Array[StringName] = []
	if map_id.is_empty() or spot_id.is_empty() or name.is_empty() or mode < 0 or mode >= NetProtocol.MODE_COUNT:
		return changed
	var rec := _rec(map_id, spot_id, mode, true)
	if distance_cm > int(rec.dist_cm):
		rec.dist_cm = distance_cm
		rec.dist_by = name
		changed.append(BOARD_DISTANCE)
	if xp > int(rec.xp):
		rec.xp = xp
		rec.xp_by = name
		changed.append(BOARD_XP)
	if not changed.is_empty():
		dirty = true
	return changed


## { spot, mode, distance_cm, distance_holder, xp, xp_holder } - the shape
## NetMessages.encode_spot_records takes. All zero / "" when nothing is set.
func get_record(map_id: String, spot_id: String, mode: int) -> Dictionary:
	var rec := _rec(map_id, spot_id, mode, false)
	return {"spot": spot_id, "mode": mode, "distance_cm": int(rec.get("dist_cm", 0)), "distance_holder": str(rec.get("dist_by", "")),
		"xp": int(rec.get("xp", 0)), "xp_holder": str(rec.get("xp_by", ""))}


## Every record of a map that has a holder, optionally only for spots that
## pass `keep` (Callable(spot_id: String) -> bool), sorted by spot id and mode.
func table(map_id: String, keep: Callable = Callable()) -> Array:
	var out: Array = []
	var spots: Dictionary = _maps.get(map_id, {})
	var ids := spots.keys()
	ids.sort()
	for spot: String in ids:
		if keep.is_valid() and not keep.call(spot):
			continue
		for mode: int in NetProtocol.MODE_COUNT:
			var rec: Dictionary = spots[spot][mode]
			if int(rec.dist_cm) > 0 or int(rec.xp) > 0:
				out.append(get_record(map_id, spot, mode))
	return out


func record_count() -> int:
	var n := 0
	for map: String in _maps:
		n += table(map).size()
	return n


func _rec(map_id: String, spot_id: String, mode: int, create: bool) -> Dictionary:
	var spots: Dictionary = _maps.get(map_id, {})
	if not spots.has(spot_id):
		if not create:
			return {}
		_maps[map_id] = spots
		spots[spot_id] = [_empty(), _empty()]
	return spots[spot_id][clampi(mode, 0, NetProtocol.MODE_COUNT - 1)]


static func _empty() -> Dictionary:
	return {"dist_cm": 0, "dist_by": "", "xp": 0, "xp_by": ""}


## JSON-compatible copy for the leaderboard file.
func to_json() -> Dictionary:
	var out: Dictionary = {}
	for map: String in _maps:
		var spots: Dictionary = {}
		for spot: String in _maps[map]:
			var modes: Dictionary = {}
			for mode: int in NetProtocol.MODE_COUNT:
				var rec: Dictionary = _maps[map][spot][mode]
				if int(rec.dist_cm) > 0 or int(rec.xp) > 0:
					modes[NetProtocol.MODE_NAMES[mode]] = rec.duplicate()
			if not modes.is_empty():
				spots[spot] = modes
		if not spots.is_empty():
			out[map] = spots
	return out


## Replaces everything with the "spots" section of the file. The file is the
## server's own, but it is still read defensively: wrong types, bad spot ids
## and unknown modes are skipped, names and values are clamped.
func from_json(data: Variant) -> void:
	_maps.clear()
	dirty = false
	if typeof(data) != TYPE_DICTIONARY:
		return
	for map: Variant in data:
		if typeof(data[map]) != TYPE_DICTIONARY:
			continue
		for spot: Variant in data[map]:
			var modes: Variant = data[map][spot]
			if typeof(modes) != TYPE_DICTIONARY or not NetMessages.spot_id_ok(str(spot)):
				continue
			for mode: int in NetProtocol.MODE_COUNT:
				var src: Variant = modes.get(NetProtocol.MODE_NAMES[mode])
				if typeof(src) != TYPE_DICTIONARY:
					continue
				var rec := _rec(str(map), str(spot), mode, true)
				rec.dist_cm = clampi(int(src.get("dist_cm", 0)), 0, NetProtocol.MAX_SPOT_DISTANCE_CM)
				rec.dist_by = str(src.get("dist_by", "")).substr(0, NetProtocol.MAX_NAME_BYTES) if int(rec.dist_cm) > 0 else ""
				rec.xp = clampi(int(src.get("xp", 0)), 0, xp_max)
				rec.xp_by = str(src.get("xp_by", "")).substr(0, NetProtocol.MAX_NAME_BYTES) if int(rec.xp) > 0 else ""
