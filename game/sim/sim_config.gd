class_name SimConfig
extends RefCounted
## Per-map tuning of the living world (WorldSim): how the 32 NPC ids of a
## chunk are split, plus the few director knobs a map may want to move.
## Plain data: built from MapDef.sim (a Dictionary with the same keys), from a
## sim bundle on the dedicated server, or by hand in tests.
##
## Slot ranges follow the registration order traffic -> pedestrians -> police
## (docs/TRAFFIC.md): cars, vans, buses, pedestrians are chunk-seeded slots,
## the remaining `police` slots are the ids roaming police units draw from.

## Default split of docs/TRAFFIC.md (suburban maps).
var cars := 9
var vans := 2
var buses := 1
var pedestrians := 14
var police := 6
## Awake agents across all chunks (dormant slots count). 9 chunks x 28 = 252.
var global_cap := 320
## TrafficTuning.density / midday_density / night_density (< 0 = keep default).
var traffic_density := -1.0
var traffic_midday_density := -1.0
var traffic_night_density := -1.0
## PedDirector.density_scale.
var ped_density := 1.0
## PoliceTuning.difficulty and ambient patrol cars around each rider.
var police_difficulty := 1.0
var police_ambient := -1
## Player-centred population (0 = off, NPCs stay spread over their chunks):
## traffic further than this from every rider is moved onto a lane between
## 2/3 of it and it from one (outside drawing range at both ends), likewise
## pedestrians. Keeps a map larger than its NPC budget alive where it is seen.
var traffic_focus_m := 0.0
var ped_focus_m := 0.0
## Vehicle / rider contact and near-miss detection inside the sim (dedicated
## server). Single-player hosts leave it off: the client reports contacts
## from what the player actually sees (NpcContactSensor).
var detect_contacts := false


func chunk_slots() -> int:
	return cars + vans + buses + pedestrians


func total_slots() -> int:
	return chunk_slots() + police


## Clamps the split into the protocol's 32 ids per chunk (police keep >= 2).
func normalise() -> void:
	cars = maxi(cars, 0)
	vans = maxi(vans, 0)
	buses = maxi(buses, 0)
	pedestrians = maxi(pedestrians, 0)
	police = clampi(police, 2, 12)
	var room := NetProtocol.NPC_SLOTS_PER_CHUNK - police
	while chunk_slots() > room:
		if pedestrians > 0 and pedestrians >= cars:
			pedestrians -= 1
		elif cars > 0:
			cars -= 1
		elif vans > 0:
			vans -= 1
		else:
			buses -= 1


func to_dict() -> Dictionary:
	return {"cars": cars, "vans": vans, "buses": buses, "pedestrians": pedestrians, "police": police,
		"global_cap": global_cap, "traffic_density": traffic_density,
		"traffic_midday_density": traffic_midday_density, "traffic_night_density": traffic_night_density,
		"ped_density": ped_density, "police_difficulty": police_difficulty, "police_ambient": police_ambient,
		"traffic_focus_m": traffic_focus_m, "ped_focus_m": ped_focus_m}


static func from_dict(d: Dictionary) -> SimConfig:
	var c := SimConfig.new()
	for key: String in c.to_dict():
		if d.has(key):
			c.set(key, d[key])
	c.normalise()
	return c


## The split the traffic stream suggested for dense scene maps (Tokyo).
static func busy_city() -> SimConfig:
	var c := SimConfig.new()
	c.cars = 14
	c.vans = 3
	c.buses = 1
	c.pedestrians = 10
	c.police = 4
	c.traffic_midday_density = 1.0
	c.traffic_focus_m = 420.0
	c.ped_focus_m = 200.0
	return c
