class_name TimingGates
extends RefCounted
## Timing-gate registry for the pump track / race circuit / MX venues and the
## server-side validation of lap times.
##
## Authority split: the CLIENT detects the crossing (it has the 120 Hz
## trajectory and interpolates the exact instant between two physics ticks)
## and reports (venue, gate, time on the server clock). The SERVER decides
## whether to believe it:
##   * the gate must be the next one in sequence for that player (gate 0
##     starts / finishes a lap);
##   * the reported time must be close to the server's clock (not in the
##     future, not older than `max_report_age_ms`);
##   * the player's last validated position must be within reach of the gate
##     segment (`reach_m` + speed * age);
##   * a sector cannot be faster than the straight line between the two
##     gates at `max_speed`.
## A failed check invalidates the lap in progress (RACE_INVALID).

enum Kind { PUMP_TRACK, RACE_CIRCUIT, MX_TRACK }
enum Result { IGNORED, START, SECTOR, LAP, INVALID }

const REASON_NONE := 0
const REASON_UNKNOWN_GATE := 1
const REASON_ORDER := 2
const REASON_TIME := 3
const REASON_POSITION := 4
const REASON_TOO_FAST := 5

var max_report_age_ms := 1500
var future_tolerance_ms := 150
var reach_m := 25.0
var max_speed := 120.0             ## m/s


class Venue:
	extends RefCounted
	var id := 0
	var name := ""
	var kind := Kind.RACE_CIRCUIT
	var gate_a := PackedVector3Array()     ## global coordinates, gate i spans a[i]..b[i]
	var gate_b := PackedVector3Array()

	func gate_count() -> int:
		return gate_a.size()

	func gate_center(i: int) -> Vector3:
		return (gate_a[i] + gate_b[i]) * 0.5


class Run:
	extends RefCounted
	var venue := -1
	var next_gate := 0
	var lap := 0
	var lap_start_ms := 0
	var last_gate_ms := 0
	var active := false


var venues: Dictionary = {}            ## id -> Venue
var best_lap_ms: Dictionary = {}       ## "venue:name" -> ms (persisted by Leaderboards)
var _runs: Dictionary = {}             ## player id -> Run

# Filled by report_crossing().
var out_time_ms := 0
var out_lap := 0
var out_reason := REASON_NONE


func add_venue(id: int, name: String, kind: Kind, gates: Array) -> Venue:
	var v := Venue.new()
	v.id = id
	v.name = name
	v.kind = kind
	for g: Variant in gates:
		v.gate_a.append(g[0])
		v.gate_b.append(g[1])
	venues[id] = v
	return v


## Loads venues from a JSON file: [{ "id", "name", "kind", "gates": [[[x,y,z],[x,y,z]], ...] }].
func load_json(path: String) -> int:
	if not FileAccess.file_exists(path):
		return 0
	var data: Variant = JSON.parse_string(FileAccess.get_file_as_string(path))
	if typeof(data) != TYPE_ARRAY:
		return 0
	var n := 0
	for e: Variant in data:
		if typeof(e) != TYPE_DICTIONARY or typeof(e.get("gates")) != TYPE_ARRAY:
			continue
		var gates: Array = []
		for g: Variant in e.gates:
			gates.append([Vector3(g[0][0], g[0][1], g[0][2]), Vector3(g[1][0], g[1][1], g[1][2])])
		add_venue(int(e.get("id", n)), str(e.get("name", "venue")), int(e.get("kind", 1)) as Kind, gates)
		n += 1
	return n


func remove_player(player_id: int) -> void:
	_runs.erase(player_id)


func get_run(player_id: int) -> Run:
	return _runs.get(player_id)


## Validates one crossing report. `pos` / `speed` = the player's last
## validated state on the server, `pos_age_ms` its age, `now_ms` the server
## clock. Outputs in out_time_ms (sector or lap duration), out_lap, out_reason.
func report_crossing(player_id: int, venue_id: int, gate: int, time_ms: int, now_ms: int,
		pos: Vector3, speed: float, pos_age_ms: int) -> Result:
	out_time_ms = 0
	out_lap = 0
	out_reason = REASON_NONE
	var v: Venue = venues.get(venue_id)
	if v == null or gate < 0 or gate >= v.gate_count():
		out_reason = REASON_UNKNOWN_GATE
		return Result.IGNORED
	var run: Run = _runs.get(player_id)
	if run == null:
		run = Run.new()
		_runs[player_id] = run
	out_lap = run.lap
	var age := NetCodec.time_diff(now_ms, time_ms)
	if age < -future_tolerance_ms or age > max_report_age_ms:
		return _invalid(run, REASON_TIME)
	var reach := reach_m + minf(speed, max_speed) * (pos_age_ms + maxi(age, 0)) * 0.001
	if _distance_to_segment(pos, v.gate_a[gate], v.gate_b[gate]) > reach:
		return _invalid(run, REASON_POSITION)

	if not run.active or run.venue != venue_id:
		if gate != 0:
			out_reason = REASON_ORDER
			return Result.IGNORED          # joined mid-lap: wait for the start gate
		_start(run, venue_id, time_ms, v)
		return Result.START
	if gate != run.next_gate:
		if gate == 0:
			# Crossed start/finish again without the sectors: restart cleanly.
			_start(run, venue_id, time_ms, v)
			out_reason = REASON_ORDER
			return Result.START
		return _invalid(run, REASON_ORDER)
	var prev_gate := (gate - 1 + v.gate_count()) % v.gate_count()
	var sector_ms := NetCodec.time_diff(time_ms, run.last_gate_ms)
	var min_ms := v.gate_center(prev_gate).distance_to(v.gate_center(gate)) / max_speed * 1000.0
	if sector_ms <= 0 or (v.gate_count() > 1 and sector_ms < min_ms):
		return _invalid(run, REASON_TOO_FAST)
	run.last_gate_ms = time_ms
	run.next_gate = (gate + 1) % v.gate_count()
	if gate == 0:
		out_time_ms = NetCodec.time_diff(time_ms, run.lap_start_ms)
		run.lap += 1
		out_lap = run.lap
		run.lap_start_ms = time_ms
		return Result.LAP
	out_time_ms = sector_ms
	return Result.SECTOR


func _start(run: Run, venue_id: int, time_ms: int, v: Venue) -> void:
	run.venue = venue_id
	run.active = true
	run.lap_start_ms = time_ms
	run.last_gate_ms = time_ms
	run.next_gate = 1 % v.gate_count()


func _invalid(run: Run, reason: int) -> Result:
	out_reason = reason
	if not run.active:
		return Result.IGNORED
	run.active = false
	return Result.INVALID


static func _distance_to_segment(p: Vector3, a: Vector3, b: Vector3) -> float:
	var ab := b - a
	var l2 := ab.length_squared()
	if l2 < 0.000001:
		return p.distance_to(a)
	var t := clampf((p - a).dot(ab) / l2, 0.0, 1.0)
	return p.distance_to(a + ab * t)
