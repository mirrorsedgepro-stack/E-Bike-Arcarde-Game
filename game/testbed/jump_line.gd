class_name JumpLine
extends RefCounted
## The testbed's JUMP LINE: designs and world positions of the five jumps
## (built by Testbed._build_jump_line with JumpKit). Pure data + JumpKit, no
## scene or native dependencies, so tests can read it without a Testbed.
##
##   var j: Dictionary = JumpLine.table()["medium"]     # same object as Testbed.JUMPS
##   bike.reset_bike(Transform3D(Basis.IDENTITY, j.run_start + Vector3.UP * (com_height + 0.03)))
##
## Every jump is a JumpKit spec; `fit` = [mismatch deg, straight share, hit
## fraction] for JumpKit.fit_landing (which sets gap, landing angle and run-out
## radius from the take-off and design_speed). All lanes head -Z.
const FOOT_Z := -20.0       # foot of every take-off
const RUNUP := 70.0         # flat, straight run-up before the foot (m)
const ORDER: PackedStringArray = ["small", "medium", "large", "flip", "foam"]
const DESIGNS := {
	"small": {"x": -190.0, "title": "SMALL", "kind": "tabletop", "fit": [12.0, 0.5, 0.65],
		"spec": {"lip_height": 2.0, "lip_angle_deg": 25.0, "radius": 7.0, "design_speed": 9.0, "knuckle_radius": 6.0, "width": 5.0}},
	"medium": {"x": -204.0, "title": "MEDIUM", "kind": "tabletop", "fit": [10.0, 0.5, 0.55],
		"spec": {"lip_height": 3.5, "lip_angle_deg": 29.0, "radius": 14.0, "design_speed": 12.0, "knuckle_radius": 10.0, "width": 6.0}},
	"large": {"x": -220.0, "title": "LARGE", "kind": "tabletop", "fit": [10.0, 0.5, 0.55],
		"spec": {"lip_height": 6.0, "lip_angle_deg": 35.0, "radius": 20.0, "design_speed": 15.0, "knuckle_radius": 20.0, "width": 7.0, "landing_width": 9.0}},
	"flip": {"x": -240.0, "title": "FLIP RAMP", "kind": "flip", "fit": [12.0, 0.5, 0.5],
		"spec": {"lip_height": 2.6, "lip_angle_deg": 58.0, "radius": 5.5, "design_speed": 11.0, "landing_height": 4.0, "knuckle_radius": 3.0,
			"deck_length": 2.0, "back_angle_deg": 75.0, "width": 4.0, "landing_width": 8.0}},
	"foam": {"x": -258.0, "title": "FOAM PIT", "kind": "foam",
		"spec": {"lip_height": 2.6, "lip_angle_deg": 58.0, "radius": 5.5, "design_speed": 11.0, "landing_height": 0.0, "table_height": 0.0,
			"back_angle_deg": 80.0, "width": 4.0}},
}
const FOAM_PIT_LENGTH := 16.0    # m behind the lip
const FOAM_PIT_WIDTH := 9.0
const FOAM_PIT_HEIGHT := 2.5     # top of the foam (just under the lip)


static var _table := {}


## Jump table for tests and signs, by name ("small", "medium", "large", "flip", "foam"):
##   run_start  Vector3  on the ground RUNUP m before the foot (spawn here, + com height)
##   foot, lip, knuckle, landing_mid, end   Vector3 on the surface
##   heading    Vector3 unit riding direction (-Z);  yaw  rad (0)
##   design_speed m/s at the lip;  approach_speed m/s on the flat (coasting up the face leaves design_speed)
##   air_time, distance, apex_height  predicted at design speed
##   lip_height, lip_angle_deg, launch_deg, radius, landing_angle_deg, landing_height, width
##   impact_angle_to_slope_deg, normal_speed  predicted at design speed
##   kind "tabletop" / "flip" / "foam";  spec  the fitted JumpKit spec
##   foam only: pit  AABB of the catch volume (world)
static func table() -> Dictionary:
	if not _table.is_empty():
		return _table
	var out := _table
	for key: String in ORDER:
		var d: Dictionary = DESIGNS[key]
		var sp: Dictionary = JumpKit.spec(d.spec)
		sp["surface"] = 4            # EBikeBody3D.SURFACE_HARDPACK (the native class is not loaded in static init)
		if d.has("fit"):
			var f: Array = d.fit
			sp = JumpKit.fit_landing(sp, f[0], f[1], f[2])
		var xf := Transform3D(Basis.IDENTITY, Vector3(float(d.x), 0.0, FOOT_Z))
		var row := JumpKit.anchors(xf, sp, RUNUP)
		var pr := JumpKit.profile(sp)
		var hit := JumpKit.predict(sp, float(sp.design_speed))
		row.merge({"kind": d.kind, "title": d.title, "spec": sp, "transform": xf, "design_speed": float(sp.design_speed),
				"approach_speed": sqrt(pow(float(sp.design_speed), 2.0) + 2.0 * 9.81 * float(pr.lip_h)),
				"air_time": hit.air_time, "distance": hit.distance, "apex_height": hit.apex_height, "launch_deg": hit.launch_deg,
				"lip_height": float(pr.lip_h), "lip_angle_deg": float(pr.lip_angle_deg), "radius": float(pr.radius),
				"landing_angle_deg": float(pr.landing_angle_deg), "landing_height": float(pr.landing_h),
				"impact_angle_to_slope_deg": hit.impact_angle_to_slope_deg, "normal_speed": hit.normal_speed, "width": float(sp.width)})
		if d.kind == "foam":
			var lip: Vector3 = row.lip
			row["pit"] = AABB(Vector3(lip.x - FOAM_PIT_WIDTH * 0.5, 0.0, lip.z - 0.15 - FOAM_PIT_LENGTH), Vector3(FOAM_PIT_WIDTH, FOAM_PIT_HEIGHT, FOAM_PIT_LENGTH))
			row["landing_mid"] = (row.pit as AABB).get_center()
		out[key] = row
	return out


