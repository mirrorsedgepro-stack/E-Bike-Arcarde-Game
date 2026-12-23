class_name StuntCatalog
extends RefCounted
## The stunt catalog at run time: every StuntDefinition under
## res://data/stunts/ plus the StuntTuning resource, indexed by stunt id and
## by detector event id. Pure data access - no scene, no save, usable on the
## dedicated server.

const DIR := "res://data/stunts"
const TUNING_FILE := "stunt_tuning.tres"

static var _shared: StuntCatalog

var tuning: StuntTuning
## Catalog rows in table order (support stunts are not in here).
var stunts: Array[StuntDefinition] = []
var by_id: Dictionary = {}        # StringName -> StuntDefinition (catalog + support)
var by_event: Dictionary = {}     # detector event id -> StuntDefinition
var load_errors: PackedStringArray = []


## The catalog loaded from res://data/stunts (once per process).
static func shared() -> StuntCatalog:
	if _shared == null:
		_shared = load_from_disk()
	return _shared


## Drops the cached catalog (tests that regenerate the files).
static func reload_shared() -> StuntCatalog:
	_shared = null
	return shared()


static func load_from_disk(dir: String = DIR) -> StuntCatalog:
	var c := StuntCatalog.new()
	var names := PackedStringArray()
	var d := DirAccess.open(dir)
	if d != null:
		for f in d.get_files():
			# Exported builds list "<name>.tres.remap".
			var file := f.trim_suffix(".remap")
			if file.ends_with(".tres") and not names.has(file):
				names.append(file)
	names.sort()
	for file in names:
		var res: Resource = ResourceLoader.load(dir.path_join(file))
		if res is StuntTuning:
			c.tuning = res
		elif res is StuntDefinition:
			c.stunts.append(res)
		else:
			c.load_errors.append("%s is neither a StuntDefinition nor a StuntTuning" % file)
	if c.stunts.is_empty() or c.tuning == null:
		# A build without the generated files still has to score: fall back to
		# the source table (and say so).
		c.load_errors.append("res://data/stunts is incomplete - using StuntSource directly")
		return from_source()
	c._index()
	return c


## The catalog built straight from StuntSource (what the generator writes).
static func from_source() -> StuntCatalog:
	var c := StuntCatalog.new()
	c.tuning = tuning_from_source()
	var order := 0
	for row: Dictionary in StuntSource.STUNTS:
		c.stunts.append(definition_from_row(row, order))
		order += 1
	c._index()
	return c


static func definition_from_row(row: Dictionary, order: int) -> StuntDefinition:
	var def := StuntDefinition.new()
	def.id = row.id
	def.display_name = row.get("name", String(row.id).capitalize())
	def.order = order
	def.tier = int(row.get("tier", 0))
	def.category = row.get("category", StuntDefinition.CAT_BALANCE)
	def.difficulty = int(row.get("difficulty", 0))
	def.base_xp = float(row.get("xp", 0.0))
	def.base_cash = float(row.get("cash", 0.0))
	def.per_second = bool(row.get("per_second", false))
	def.event_ids.assign(row.get("events", []))
	def.counts_for_combo = def.tier > 0
	def.max_seconds = float(row.get("max_seconds", 0.0))
	def.requirement = row.get("requirement", "")
	def.params = (row.get("params", {}) as Dictionary).duplicate(true)
	return def


static func tuning_from_source() -> StuntTuning:
	var t := StuntTuning.new()
	for key: String in StuntSource.TUNING:
		var value: Variant = StuntSource.TUNING[key]
		if not (key in t):
			push_error("StuntSource.TUNING: StuntTuning has no property '%s'" % key)
			continue
		match key:
			"freshness_steps":
				t.freshness_steps = PackedFloat32Array(value)
			"titles":
				t.titles.assign((value as Array).duplicate(true))
			_:
				t.set(key, (value as Dictionary).duplicate(true) if value is Dictionary else value)
	var order := 0
	for row: Dictionary in StuntSource.SUPPORT:
		t.support.append(definition_from_row(row, order))
		order += 1
	return t


func _index() -> void:
	stunts.sort_custom(func(a: StuntDefinition, b: StuntDefinition) -> bool: return a.order < b.order)
	by_id.clear()
	by_event.clear()
	var all: Array[StuntDefinition] = stunts.duplicate()
	all.append_array(tuning.support)
	for def in all:
		if by_id.has(def.id):
			load_errors.append("duplicate stunt id '%s'" % def.id)
		by_id[def.id] = def
		for ev in def.events():
			if by_event.has(ev):
				load_errors.append("event '%s' pays as two stunts" % ev)
			by_event[ev] = def


func has(id: StringName) -> bool:
	return by_id.has(id)


func get_def(id: StringName) -> StuntDefinition:
	return by_id.get(id)


## The stunt a detector event pays as (null = not scored).
func def_for_event(event_id: StringName) -> StuntDefinition:
	return by_event.get(event_id)


func ids() -> Array[StringName]:
	var out: Array[StringName] = []
	for def in stunts:
		out.append(def.id)
	return out


## Writes the catalog's detection thresholds into a StuntDetector, so the
## .tres files (not the detector's defaults) decide what counts.
func configure_detector(d: StuntDetector) -> void:
	var def := get_def(StuntTable.WHEELIE)
	if def != null:
		d.wheelie_pay_min_pitch = deg_to_rad(def.param("pitch_min_deg", 25.0))
		d.wheelie_band_max = deg_to_rad(def.param("pitch_max_deg", 55.0))
		d.wheelie_pay_min_speed = def.param("min_speed_kmh", 10.0) / 3.6
	def = get_def(StuntTable.MANUAL)
	if def != null:
		d.manual_throttle = def.param("throttle_max", 0.02)
		d.manual_fraction = def.param("coast_fraction", 0.8)
	def = get_def(StuntTable.STOPPIE)
	if def != null:
		d.stoppie_pay_min_pitch = deg_to_rad(def.param("pitch_min_deg", 25.0))
	def = get_def(StuntTable.TWELVE_OCLOCK)
	if def != null:
		d.twelve_min = deg_to_rad(def.param("pitch_min_deg", 72.0))
		d.twelve_brake_fraction = def.param("brake_fraction", 0.1)
		d.scrape_min_speed = def.param("min_scrape_kmh", 10.0) / 3.6
	def = get_def(StuntTable.LEG_OUT_DRIFT)
	if def != null:
		d.drift_pay_min_angle = deg_to_rad(def.param("slip_min_deg", 18.0))
		d.leg_out_min = def.param("leg_out_min", 0.5)
	def = get_def(StuntTable.WHIP)
	if def != null:
		d.whip_min_angle = deg_to_rad(def.param("throw_min_deg", 55.0))
		d.whip_return_angle = deg_to_rad(def.param("return_max_deg", 15.0))
	def = get_def(StuntTable.SCRUB)
	if def != null:
		d.scrub_min_roll = deg_to_rad(def.param("roll_min_deg", 55.0))
		d.scrub_window = def.param("window_s", 0.25)
		d.scrub_return_roll = deg_to_rad(def.param("return_max_deg", 15.0))
		d.scrub_apex_ratio_max = def.param("apex_ratio_max", 0.8)
		d.scrub_exit_ratio_min = def.param("exit_speed_ratio_min", 0.85)
		d.scrub_min_speed = def.param("min_speed_kmh", 21.6) / 3.6
	def = get_def(StuntTable.SPIN_360)
	if def != null:
		d.spin360_min = deg_to_rad(def.param("yaw_min_deg", 340.0))
		d.spin360_landing_tolerance = deg_to_rad(def.param("landing_tolerance_deg", 20.0))
	def = get_def(StuntTable.BACKFLIP)
	if def != null:
		d.flip_tolerance = deg_to_rad(360.0 - def.param("rotation_min_deg", 330.0))
		d.flip_landing_tolerance = deg_to_rad(def.param("landing_slope_tolerance_deg", 30.0))
	def = get_def(StuntTable.GRIND_5050)
	if def != null:
		d.grind_min_time = def.param("min_time_s", 0.25)
		d.grind_flat_roll_error = def.param("max_roll_error_deg", 15.0)
	def = get_def(StuntTable.GRIND_FEEBLE)
	if def != null:
		d.grind_feeble_roll_error = def.param("max_roll_error_deg", 20.0)
	def = get_def(StuntTable.RAIL_TRANSFER)
	if def != null:
		d.transfer_confirm = def.param("confirm_s", 0.15)
		d.transfer_gap = def.param("gap_max_s", 0.6)
	d.stomp_tolerance = deg_to_rad(tuning.stomp_slope_tolerance_deg)
	d.late_feet_margin = tuning.late_feet_margin_s
	d.near_miss_min_speed = tuning.near_miss_min_speed_kmh / 3.6
	d.near_miss_max_distance = tuning.near_miss_max_distance
