class_name HeroSpots
extends RefCounted
## The curated grind zones of the Oran Park world: where they are
## (hero_sites.json, written by tools/propose_oran_park_hero_sites.py from the
## OSM data), the graded pads they stand on and their placement.
##
##   HeroSpots.plan(world_data)            # before any chunk loads: one WorldPad per site
##   HeroSpots.place_all(world, places)    # the six HeroSpot prefabs + teleport places "spot_<id>"
##
## tools: godot --headless --path game -s res://world/hero_spots/export_hero_rails.gd
## writes hero_rails.json (global rail records) for tools/extract_oran_park_rails.py,
## which merges them into the chunk rail JSON the server reads.

const SITES_PATH := "res://world/hero_spots/hero_sites.json"
const RAILS_PATH := "res://world/hero_spots/hero_rails.json"
const PAD_MARGIN := 8.0
const VISUAL_RANGE := 900.0

static var _sites: Array = []
static var _read := false


static func sites() -> Array:
	if not _read:
		_read = true
		if FileAccess.file_exists(SITES_PATH):
			var doc: Variant = JSON.parse_string(FileAccess.get_file_as_string(SITES_PATH))
			if typeof(doc) == TYPE_DICTIONARY and typeof(doc.get("sites")) == TYPE_ARRAY:
				for s: Variant in doc["sites"]:
					if typeof(s) == TYPE_DICTIONARY and HeroSpot.SIZES.has(StringName(str(s.get("id", "")))):
						_sites.append(s)
	return _sites


static func site_transform(site: Dictionary) -> Transform3D:
	var o: Array = site["origin"]
	return Transform3D(Basis(Vector3.UP, deg_to_rad(float(site.get("yaw_deg", 0.0)))),
			Vector3(float(o[0]), float(site.get("natural_y", 0.0)), float(o[1])))


## Footprint of the rotated zone as a global x / z rectangle.
static func site_rect(site: Dictionary) -> Rect2:
	var xf := site_transform(site)
	var size: Vector2 = HeroSpot.SIZES[StringName(str(site["id"]))]
	var r := Rect2()
	var first := true
	for sx: float in [-0.5, 0.5]:
		for sz: float in [-0.5, 0.5]:
			var p := xf * Vector3(size.x * sx, 0.0, size.y * sz)
			if first:
				r = Rect2(p.x, p.z, 0.0, 0.0)
				first = false
			else:
				r = r.expand(Vector2(p.x, p.z))
	return r


static func pads() -> Array[WorldPad]:
	var out: Array[WorldPad] = []
	for site: Dictionary in sites():
		var pad := WorldPad.make(StringName("hero_" + str(site["id"])), site_rect(site), float(site.get("natural_y", 0.0)), PAD_MARGIN)
		out.append(pad)
	return out


static func plan(world_data: WorldData) -> void:
	for pad in pads():
		world_data.add_pad(pad)


## Instantiates every zone under `parent` (global coordinates). `places`
## (optional) receives a ground transform "spot_<id>" at the edge of each zone.
static func place_all(parent: Node3D, places: Variant = null) -> Array[HeroSpot]:
	var out: Array[HeroSpot] = []
	for site: Dictionary in sites():
		var spot := HeroSpot.new()
		spot.zone_id = StringName(str(site["id"]))
		spot.name = "Hero_" + str(site["id"])
		spot.visual_range = VISUAL_RANGE
		spot.transform = site_transform(site)
		parent.add_child(spot)
		out.append(spot)
		if places is Dictionary:
			var size: Vector2 = HeroSpot.SIZES[spot.zone_id]
			# West end of the zone, looking along its +x axis (the direction the lines are ridden).
			var at := spot.transform * Vector3(-size.x * 0.5 + 1.5, 0.0, 0.0)
			var fwd := spot.transform.basis.x
			places[StringName("spot_" + str(site["id"]))] = Transform3D(Basis.looking_at(fwd, Vector3.UP), at)
	return out


## Global rail records of all zones (no scene needed).
static func records() -> Array:
	var out: Array = []
	for site: Dictionary in sites():
		out.append_array(HeroSpot.records_at(StringName(str(site["id"])), site_transform(site)))
	return out
