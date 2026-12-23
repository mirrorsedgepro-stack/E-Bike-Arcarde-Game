class_name EventDef
extends Resource
## One playable event: a thing to do with a start and an end. Pure data
## (res://data/events/*.tres); EventCatalog loads them, EventDirector runs
## them, EventRun holds the rules. docs/EVENTS.md describes every field.
##
## Positions are world metres on the ground of `map_id`. An event that names a
## venue (`venue_id`) takes its start pose and its gates from that venue's
## layout as it was built in the map, so it follows the venue wherever the map
## puts it.

enum Type { TIME_TRIAL, STUNT_SESSION, GRIND, DELIVERY }
enum Medal { NONE, BRONZE, SILVER, GOLD }

const TYPE_IDS: PackedStringArray = ["time_trial", "stunt_session", "grind", "delivery"]
const TYPE_TITLES: PackedStringArray = ["Time trial", "Stunt session", "Grind challenge", "Delivery"]
const MEDAL_NAMES: PackedStringArray = ["", "BRONZE", "SILVER", "GOLD"]
const GRIND_DISTANCE := &"distance"
const GRIND_COMBO := &"combo"

@export var id: StringName = &""
@export var title := ""
@export_multiline var description := ""
@export var map_id: StringName = &""
@export var type: Type = Type.TIME_TRIAL
## Position in menus (ascending), ties by id.
@export var order := 0
## Rider level needed to start it (RiderProgression.level).
@export var min_level := 1

@export_group("Start")
## The ring the rider rides into. With `venue_id` and `marker_from_spawn` it
## is that offset in the frame of the venue layout's spawn instead
## (+x = right of the riding direction, +z = behind).
@export var marker_position := Vector3.ZERO
@export var marker_from_spawn := Vector3.ZERO
@export var marker_radius := 3.0
## Where the bike is put for the countdown (on the ground) and where it looks.
## Ignored with `venue_id`: the layout's spawn is used.
@export var start_position := Vector3.ZERO
@export var start_yaw_deg := 0.0
@export var countdown_s := 3.0

@export_group("Course")
## Venue layout that supplies the gates (time trial) or just the start pose.
@export var venue_id: StringName = &""
@export var layout_id: StringName = &""
@export var laps := 1
## Street course: a ground polyline from the start to the finish. Gates are
## placed on it every `checkpoint_spacing` metres and at its end. A delivery
## uses only the last point (the drop-off); the rest is the reference line the
## scripted rider follows and the ride map may draw.
@export var route := PackedVector3Array()
@export var checkpoint_spacing := 150.0
@export var gate_width := 16.0
## Delivery: radius of the drop-off ring.
@export var finish_radius := 6.0
## The run is abandoned after this long. 0 = 3 x the bronze target (timed
## events) or never (score events end at `duration_s`).
@export var time_limit_s := 0.0

@export_group("Score events")
## Stunt session / grind challenge: length of the session.
@export var duration_s := 60.0
## Leaving this radius around the start for more than 5 s ends a session
## early with the score so far (0 = anywhere).
@export var area_radius := 0.0
## Stunt session: a catch in a foam pit scores the flight (at the sketchy
## landing multiplier) instead of dropping it.
@export var foam_counts := true
## Grind challenge: the named spot (RailCatalog spot id) and what is measured:
## &"distance" = longest single grind in metres, &"combo" = best XP of a banked
## combo that contains a grind on the spot.
@export var spot_id: StringName = &""
@export var grind_metric: StringName = GRIND_DISTANCE

@export_group("Delivery")
## Seconds added to the result per second ridden, per police star (0.1: at two
## stars the clock effectively runs 20 % fast).
@export var heat_penalty_per_star_s := 0.1
## Seconds added per crash (the parcel takes it badly).
@export var crash_penalty_s := 5.0

@export_group("Medals and rewards")
## [gold, silver, bronze]. Seconds for timed events (lower is better), XP or
## metres for score events (higher is better).
@export var medals := PackedFloat32Array()
## Bike tier (1..4) -> [gold, silver, bronze]; wins over `medals` for that
## tier. Timed events and stunt sessions have one row per tier (a 1 kW bike and
## a 60 kW bike are not asked for the same lap), grind challenges only `medals`.
@export var medals_by_tier := {}
## [gold, silver, bronze] paid the first time that medal is reached (the
## difference to what an earlier medal already paid); `repeat_share` of it
## for a medal that is not an improvement.
@export var cash := PackedInt32Array([600, 250, 100])
@export var xp := PackedInt32Array([900, 400, 150])
@export var repeat_share := 0.1
## RiderProgression discipline the XP also counts for (empty = none).
@export var discipline: StringName = &""

@export_group("Reference")
## What the scripted rider measured (events/tools/event_measure.gd), kept so
## the medal targets can be traced: {"t2": 41.3, ..., "note": "..."}.
@export var reference := {}


func is_timed() -> bool:
	return type == Type.TIME_TRIAL or type == Type.DELIVERY


func lower_is_better() -> bool:
	return is_timed()


func type_id() -> String:
	return TYPE_IDS[type]


func type_title() -> String:
	return TYPE_TITLES[type]


## [gold, silver, bronze] for a bike tier (empty when none are set).
func medal_targets(tier: int = 0) -> PackedFloat32Array:
	if tier > 0 and not medals_by_tier.is_empty():
		# A tier without a row of its own is judged on the nearest weaker
		# tier that has one (4 -> 3 -> 2 -> 1), then on `medals`.
		var have := {}
		for key: Variant in medals_by_tier:
			have[int(key)] = key
		for t: int in range(tier, 0, -1):
			if have.has(t):
				return PackedFloat32Array(medals_by_tier[have[t]])
		if medals.size() < 3:
			for t: int in range(tier + 1, 5):
				if have.has(t):
					return PackedFloat32Array(medals_by_tier[have[t]])
	return medals


func medal_for(value: float, tier: int = 0) -> int:
	var t := medal_targets(tier)
	if t.size() < 3 or value <= 0.0:
		return Medal.NONE
	if lower_is_better():
		return Medal.GOLD if value <= t[0] else (Medal.SILVER if value <= t[1] else (Medal.BRONZE if value <= t[2] else Medal.NONE))
	return Medal.GOLD if value >= t[0] else (Medal.SILVER if value >= t[1] else (Medal.BRONZE if value >= t[2] else Medal.NONE))


## True when `a` beats `b` (b <= 0 = nothing yet).
func is_better(a: float, b: float) -> bool:
	if a <= 0.0:
		return false
	if b <= 0.0:
		return true
	return a < b if lower_is_better() else a > b


func time_limit(tier: int = 0) -> float:
	if time_limit_s > 0.0:
		return time_limit_s
	var t := medal_targets(tier)
	if is_timed() and t.size() >= 3:
		return t[2] * 3.0
	return 0.0


func cash_for(medal: int) -> int:
	return int(cash[3 - medal]) if medal >= Medal.BRONZE and cash.size() >= 3 else 0


func xp_for(medal: int) -> int:
	return int(xp[3 - medal]) if medal >= Medal.BRONZE and xp.size() >= 3 else 0


## "1:23.45" for timed events, "12 400 XP" / "31.5 m" for score events.
func format_value(value: float) -> String:
	if value <= 0.0:
		return "--"
	if is_timed():
		return format_time(value)
	if type == Type.GRIND and grind_metric == GRIND_DISTANCE:
		return "%.1f m" % value
	return "%d XP" % roundi(value)


static func format_time(seconds: float) -> String:
	var s := maxf(seconds, 0.0)
	var whole := int(s / 60.0)
	return "%d:%05.2f" % [whole, s - whole * 60.0]


## Problems that would stop the event from running ("" = fine).
func validate() -> String:
	if id == &"" or title.is_empty() or map_id == &"":
		return "id, title and map_id are required"
	if medals.size() != 3 and medals_by_tier.is_empty():
		return "no medal targets"
	for row: PackedFloat32Array in _all_targets():
		if row.size() != 3:
			return "medal targets need [gold, silver, bronze]"
		var ok := row[0] < row[1] and row[1] < row[2] if lower_is_better() else row[0] > row[1] and row[1] > row[2]
		if not ok or row[0] <= 0.0 or row[2] <= 0.0:
			return "medal targets out of order: %s" % [row]
	if cash.size() != 3 or xp.size() != 3:
		return "cash and xp need [gold, silver, bronze]"
	match type:
		Type.TIME_TRIAL:
			if venue_id == &"" and route.size() < 2:
				return "a time trial needs a venue layout or a route"
		Type.DELIVERY:
			if route.size() < 1:
				return "a delivery needs a route ending at the drop-off"
		Type.GRIND:
			if spot_id == &"":
				return "a grind challenge needs a spot_id"
			if duration_s <= 0.0:
				return "duration_s must be positive"
		Type.STUNT_SESSION:
			if duration_s <= 0.0:
				return "duration_s must be positive"
	return ""


func _all_targets() -> Array:
	var out: Array = []
	if medals.size() > 0:
		out.append(medals)
	for key: Variant in medals_by_tier:
		out.append(PackedFloat32Array(medals_by_tier[key]))
	return out
