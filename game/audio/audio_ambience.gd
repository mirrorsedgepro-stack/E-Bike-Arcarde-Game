class_name AudioAmbience
extends RefCounted
## Ambient beds by place, with slow cross-fades. Pure logic like
## AudioRideModel: step() writes the sound id and linear gain of four layers.
##
##   BED_A / BED_B  the continuous bed; A/B cross-fade when the place changes
##   DETAIL_1 / 2   sparse detail loops (birds, cicadas, far city events);
##                  they fade out, swap, fade in, and drift slowly in level so
##                  the loop length is hard to hear
##
## Places: city (dense urban), suburb (birds, trees, cicadas), open (a quiet
## breeze: test tracks and unknown maps), none.

const L_BED_A := 0
const L_BED_B := 1
const L_DETAIL_1 := 2
const L_DETAIL_2 := 3
const LAYER_COUNT := 4

const NONE := &"none"
const CITY := &"city"
const SUBURB := &"suburb"
const OPEN := &"open"

## place -> [bed id, bed gain, detail 1 id, gain, detail 2 id, gain]
const PLACES := {
	CITY: [&"amb_city_bed", 0.50, &"amb_city_detail", 0.40, &"", 0.0],
	SUBURB: [&"amb_suburb_bed", 0.36, &"amb_birds", 0.30, &"amb_cicadas", 0.07],
	OPEN: [&"amb_suburb_bed", 0.26, &"", 0.0, &"", 0.0],
	NONE: [&"", 0.0, &"", 0.0, &"", 0.0],
}
## Map id -> place (anything else: OPEN).
const MAP_PLACES := {
	&"tokyo": CITY,
	&"tokyo_centre": CITY,
	&"oran_park": SUBURB,
}

## Seconds for a full bed cross-fade.
var fade_time := 3.0
## Scales everything (the pause menu ducks the ambience).
var duck := 1.0

var place: StringName = NONE
var ids: Array[StringName] = []
var gains := PackedFloat32Array()

var _bed_active := L_BED_A
var _bed_level := PackedFloat32Array([0.0, 0.0])
var _detail_want: Array[StringName] = [&"", &""]
var _detail_gain := PackedFloat32Array([0.0, 0.0])
var _detail_level := PackedFloat32Array([0.0, 0.0])
var _detail_amp := PackedFloat32Array([0.0, 0.0])
var _bed_amp := PackedFloat32Array([0.0, 0.0])
var _clock := 0.0


func _init() -> void:
	ids.resize(LAYER_COUNT)
	gains.resize(LAYER_COUNT)
	for i: int in LAYER_COUNT:
		ids[i] = &""


static func place_for_map(map_id: StringName) -> StringName:
	return MAP_PLACES.get(map_id, OPEN)


func set_place(p: StringName) -> void:
	if not PLACES.has(p):
		p = NONE
	if p == place:
		return
	place = p
	var row: Array = PLACES[p]
	var bed: StringName = row[0]
	if bed != ids[_bed_active]:
		_bed_active = L_BED_B if _bed_active == L_BED_A else L_BED_A
		ids[_bed_active] = bed
	_detail_want[0] = row[2]
	_detail_want[1] = row[4]
	_detail_gain[0] = row[3]
	_detail_gain[1] = row[5]


## Ids this place will need (prebuild them).
func wanted_ids() -> Array[StringName]:
	var out: Array[StringName] = []
	var row: Array = PLACES[place]
	for k: int in [0, 2, 4]:
		if row[k] != &"":
			out.append(row[k])
	return out


func step(dt: float) -> void:
	_clock += dt
	var row: Array = PLACES[place]
	var rate := dt / maxf(fade_time, 0.05)
	for b: int in 2:
		var is_active := b == _bed_active and ids[b] != &""
		_bed_level[b] = move_toward(_bed_level[b], 1.0 if is_active else 0.0, rate)
		if is_active:
			# Same bed, different place: the level glides instead of jumping.
			_bed_amp[b] = float(row[1]) if _bed_level[b] <= rate else move_toward(_bed_amp[b], float(row[1]), rate * 0.5)
		# equal-power cross-fade
		gains[b] = sin(_bed_level[b] * PI * 0.5) * _bed_amp[b] * duck
	for d: int in 2:
		var layer := L_DETAIL_1 + d
		if ids[layer] != _detail_want[d]:
			# Fade out, swap, fade in.
			_detail_level[d] = move_toward(_detail_level[d], 0.0, rate * 2.0)
			if _detail_level[d] <= 0.0:
				ids[layer] = _detail_want[d]
				_detail_amp[d] = _detail_gain[d]
		else:
			_detail_level[d] = move_toward(_detail_level[d], 1.0 if ids[layer] != &"" else 0.0, rate)
			_detail_amp[d] = move_toward(_detail_amp[d], _detail_gain[d], rate * 0.5)
		# +-25 % drift over ~40 / ~27 s hides the loop length
		var drift := 1.0 + 0.25 * sin(_clock * (0.157 if d == 0 else 0.233) + d * 2.0)
		gains[layer] = _detail_level[d] * _detail_amp[d] * drift * duck
