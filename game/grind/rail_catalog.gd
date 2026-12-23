class_name RailCatalog
extends RefCounted
## Rail DATA without nodes: what the chunk rail JSON holds, and the table of
## named spots (hero rails with a `spot_id`). Used by ChunkRailLoader on the
## client and by the headless server (record validation), so it must not touch
## the scene tree, the RenderingServer or the physics server.
##
## A rail record (Dictionary):
##   rail_id: StringName, spot_id: StringName (&"" = none), material: StringName,
##   kind: StringName, tier: int, points: PackedVector3Array (global), length: float
##
## A spot (Dictionary): spot_id, rail_id, length_m, material, kind, tier,
##   mid: Vector3, chunk: Vector2i (or (-1, -1) on maps without chunks)

const RAILS_DIR := "chunks/rails"
const SCHEMA := 1
const MAX_POINTS := 4096

var map_id := ""
var map_dir := ""
## spot_id (StringName) -> spot Dictionary
var spots := {}
## From index.json: "XX_YY" -> {rails, tris, col_tris, json_bytes}; empty on other maps.
var chunk_stats := {}
var totals := {}
## chunk id -> Array of rail records (only what load_chunk() was asked for).
var _chunks := {}


static func chunk_json_path(p_map_dir: String, cx: int, cz: int) -> String:
	return "%s/%s/chunk_%02d_%02d_rails.json" % [p_map_dir, RAILS_DIR, cx, cz]


static func chunk_glb_path(p_map_dir: String, cx: int, cz: int) -> String:
	return "%s/%s/chunk_%02d_%02d_rails.glb" % [p_map_dir, RAILS_DIR, cx, cz]


static func chunk_col_path(p_map_dir: String, cx: int, cz: int) -> String:
	return "%s/%s/col/chunk_%02d_%02d_rails_col.glb" % [p_map_dir, RAILS_DIR, cx, cz]


static func polyline_length(points: PackedVector3Array) -> float:
	var total := 0.0
	for i in range(1, points.size()):
		total += points[i - 1].distance_to(points[i])
	return total


static func make_record(rail_id: StringName, material: StringName, kind: StringName, tier: int,
		points: PackedVector3Array, spot_id: StringName = &"") -> Dictionary:
	return {
		"rail_id": rail_id, "spot_id": spot_id,
		"material": material if GrindMaterials.is_material(material) else GrindMaterials.STAINLESS,
		"kind": kind if GrindMaterials.KINDS.has(kind) else GrindMaterials.KIND_FLAT,
		"tier": clampi(tier, 1, 5), "points": points, "length": polyline_length(points),
	}


## Parses the text of one chunk_XX_YY_rails.json. Malformed rails are skipped
## (never an error): the file comes from disk, not from the network, but the
## server reads it too. Thread-safe (no shared state).
static func parse_chunk_text(text: String) -> Array:
	var out: Array = []
	var doc: Variant = JSON.parse_string(text)
	if typeof(doc) != TYPE_DICTIONARY:
		return out
	var rails: Variant = (doc as Dictionary).get("rails")
	if typeof(rails) != TYPE_ARRAY:
		return out
	for r: Variant in rails:
		var rec := record_from_json(r)
		if not rec.is_empty():
			out.append(rec)
	return out


static func record_from_json(r: Variant) -> Dictionary:
	if typeof(r) != TYPE_DICTIONARY:
		return {}
	var d: Dictionary = r
	var raw: Variant = d.get("curve_points")
	if typeof(raw) != TYPE_ARRAY or (raw as Array).size() < 2 or (raw as Array).size() > MAX_POINTS:
		return {}
	var pts := PackedVector3Array()
	pts.resize((raw as Array).size())
	var i := 0
	for p: Variant in raw:
		if typeof(p) != TYPE_ARRAY or (p as Array).size() != 3:
			return {}
		var v := Vector3(float(p[0]), float(p[1]), float(p[2]))
		if not v.is_finite():
			return {}
		pts[i] = v
		i += 1
	var id := str(d.get("rail_id", ""))
	if id.is_empty():
		return {}
	return make_record(StringName(id), StringName(str(d.get("material_type", "stainless"))),
			StringName(str(d.get("kind", "flat"))), int(d.get("difficulty_tier", 1)), pts,
			StringName(str(d.get("spot_id", ""))))


static func record_to_json(rec: Dictionary) -> Dictionary:
	var pts: Array = []
	for p: Vector3 in rec["points"]:
		pts.append([snappedf(p.x, 0.01), snappedf(p.y, 0.01), snappedf(p.z, 0.01)])
	var out := {
		"rail_id": String(rec["rail_id"]), "material_type": String(rec["material"]),
		"difficulty_tier": int(rec["tier"]), "kind": String(rec["kind"]), "curve_points": pts,
	}
	if rec.get("spot_id", &"") != &"":
		out["spot_id"] = String(rec["spot_id"])
	return out


## The catalog of a map: Oran Park reads chunks/rails/index.json under
## `p_map_dir`; every other map gets the built-in rails of StaticRails.
static func for_map(p_map_id: String, p_map_dir := "res://assets/map_data") -> RailCatalog:
	var c := RailCatalog.new()
	c.map_id = p_map_id
	if p_map_id == "oran_park":
		c.map_dir = p_map_dir
		c.load_index()
	for rec: Dictionary in StaticRails.records_for(p_map_id):
		c.add_spot_from_record(rec, Vector2i(-1, -1))
	return c


## Reads the spot table of chunks/rails/index.json. False when it is missing.
func load_index() -> bool:
	var path := "%s/%s/index.json" % [map_dir, RAILS_DIR]
	if not FileAccess.file_exists(path):
		return false
	var doc: Variant = JSON.parse_string(FileAccess.get_file_as_string(path))
	if typeof(doc) != TYPE_DICTIONARY:
		return false
	var d: Dictionary = doc
	if typeof(d.get("chunks")) == TYPE_DICTIONARY:
		chunk_stats = d["chunks"]
	if typeof(d.get("totals")) == TYPE_DICTIONARY:
		totals = d["totals"]
	var list: Variant = d.get("spots")
	if typeof(list) == TYPE_ARRAY:
		for s: Variant in list:
			if typeof(s) != TYPE_DICTIONARY or str(s.get("spot_id", "")).is_empty():
				continue
			var mid := Vector3.ZERO
			var m: Variant = s.get("mid")
			if typeof(m) == TYPE_ARRAY and (m as Array).size() == 3:
				mid = Vector3(float(m[0]), float(m[1]), float(m[2]))
			var ch := Vector2i(-1, -1)
			var cc: Variant = s.get("chunk")
			if typeof(cc) == TYPE_ARRAY and (cc as Array).size() == 2:
				ch = Vector2i(int(cc[0]), int(cc[1]))
			spots[StringName(str(s["spot_id"]))] = {
				"spot_id": StringName(str(s["spot_id"])), "rail_id": StringName(str(s.get("rail_id", ""))),
				"length_m": float(s.get("length_m", 0.0)), "material": StringName(str(s.get("material_type", "stainless"))),
				"kind": StringName(str(s.get("kind", "flat"))), "tier": int(s.get("difficulty_tier", 1)),
				"mid": mid, "chunk": ch,
			}
	return true


func add_spot_from_record(rec: Dictionary, chunk: Vector2i) -> void:
	var sid: StringName = rec.get("spot_id", &"")
	if sid == &"":
		return
	var pts: PackedVector3Array = rec["points"]
	spots[sid] = {
		"spot_id": sid, "rail_id": rec["rail_id"], "length_m": float(rec["length"]), "material": rec["material"],
		"kind": rec["kind"], "tier": int(rec["tier"]), "mid": point_at(pts, float(rec["length"]) * 0.5), "chunk": chunk,
	}


func has_spot(spot_id: StringName) -> bool:
	return spots.has(spot_id)


## {} when the spot is unknown on this map.
func spot_info(spot_id: StringName) -> Dictionary:
	return spots.get(spot_id, {})


func spot_ids() -> Array:
	return spots.keys()


## Rail records of one chunk (cached). Empty when the file is missing.
func load_chunk(cx: int, cz: int) -> Array:
	var id := cz * 16 + cx
	if _chunks.has(id):
		return _chunks[id]
	var path := chunk_json_path(map_dir, cx, cz)
	var recs: Array = []
	if not map_dir.is_empty() and FileAccess.file_exists(path):
		recs = parse_chunk_text(FileAccess.get_file_as_string(path))
	_chunks[id] = recs
	return recs


func drop_chunk(cx: int, cz: int) -> void:
	_chunks.erase(cz * 16 + cx)


func loaded_chunk_count() -> int:
	return _chunks.size()


## Point at arc length `s` on a polyline.
static func point_at(points: PackedVector3Array, s: float) -> Vector3:
	if points.is_empty():
		return Vector3.ZERO
	var left := maxf(s, 0.0)
	for i in range(1, points.size()):
		var seg := points[i - 1].distance_to(points[i])
		if left <= seg and seg > 0.0:
			return points[i - 1].lerp(points[i], left / seg)
		left -= seg
	return points[points.size() - 1]
