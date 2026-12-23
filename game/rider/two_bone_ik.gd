class_name TwoBoneIK
extends RefCounted
## Analytic two-bone IK (shoulder-elbow-wrist, hip-knee-ankle).
##
## Deterministic, closed form, no iteration and no allocation: solve() writes
## its result into the member fields below, so one instance can be reused for
## every limb (read the fields before the next solve()).
##
##   var ik := TwoBoneIK.new()
##   ik.solve(hip, ankle_target, knee_pole_dir, thigh_len, shin_len)
##   ik.mid   # knee position
##   ik.end   # ankle position (== target when reachable)
##
## The pole is a DIRECTION (not a position): the middle joint bends toward the
## component of `pole` that is perpendicular to the root->target line.

## Middle joint (elbow / knee).
var mid := Vector3.ZERO
## End effector actually reached (the target, or the closest reachable point).
var end := Vector3.ZERO
## Unit vector from the root->end line toward the middle joint.
var bend := Vector3.ZERO
## False when the target had to be clamped (too far or too close).
var reached := true
## 0 = folded, 1 = fully straight.
var extension := 0.0


## root, target: positions in any common space. len_a / len_b: bone lengths.
## `max_stretch` (0..1] caps the chain at that fraction of its full length so
## a limb never snaps dead straight (1.0 = allow fully straight).
func solve(root: Vector3, target: Vector3, pole: Vector3, len_a: float, len_b: float,
		max_stretch: float = 1.0) -> void:
	var la := maxf(len_a, 1e-5)
	var lb := maxf(len_b, 1e-5)
	var max_len := (la + lb) * clampf(max_stretch, 0.05, 1.0)
	var min_len := absf(la - lb) + 1e-5
	if max_len < min_len:
		max_len = min_len

	var to := target - root
	var dist := to.length()
	var dir: Vector3
	if dist > 1e-6 and is_finite(dist):
		dir = to / dist
	else:
		# Target on top of the root (or garbage in): fold along -pole.
		dist = 0.0
		dir = -pole
		var dl := dir.length()
		dir = dir / dl if dl > 1e-6 and is_finite(dl) else Vector3.DOWN
	reached = dist <= max_len and dist >= min_len
	var d := clampf(dist, min_len, max_len)

	# Bend direction: pole with the component along `dir` removed.
	var b := pole - dir * pole.dot(dir)
	var bl := b.length()
	if bl > 1e-5 and is_finite(bl):
		b /= bl
	else:
		# Pole parallel to the limb (or zero): any stable perpendicular.
		b = dir.cross(Vector3.RIGHT)
		if b.length_squared() < 1e-4:
			b = dir.cross(Vector3.UP)
		b = b.normalized()

	# Law of cosines: distance of the middle joint along the line, and off it.
	var along := (la * la - lb * lb + d * d) / (2.0 * d)
	var off_sq := la * la - along * along
	var off := sqrt(off_sq) if off_sq > 0.0 else 0.0

	bend = b
	mid = root + dir * along + b * off
	end = root + dir * d
	extension = clampf((d - min_len) / maxf(la + lb - min_len, 1e-5), 0.0, 1.0)
