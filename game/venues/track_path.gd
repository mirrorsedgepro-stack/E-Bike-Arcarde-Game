class_name TrackPath
extends RefCounted
## Centre-line of a track: a rounded polygon (straights + fillet arcs),
## optionally low-pass filtered into easing transitions, resampled to uniform
## stations. All coordinates are venue-local metres; the tangent / right
## vectors are horizontal (x, z). Riding direction is increasing station.
##
##   right  = tangent rotated clockwise seen from above (forward -Z -> right +X)
##   curv   > 0 = right-hand turn (the inside is at u > 0)
##   u      = lateral offset along `right`

var closed := true
var ds := 0.5
var n := 0                       # station count (closed: station n == station 0)
var length := 0.0
var pos := PackedVector3Array()  # y = base elevation (see set_elevation)
var tan := PackedVector2Array()
var right := PackedVector2Array()
var curv := PackedFloat32Array()
## Per polygon vertex: arc start / middle / end as arc length (m) and the
## signed turn angle (rad, + = right). Open paths: first / last vertex are 0-turn.
var corner_s0 := PackedFloat32Array()
var corner_mid := PackedFloat32Array()
var corner_s1 := PackedFloat32Array()
var corner_turn := PackedFloat32Array()


## Dense rounded polyline through `pts` with a fillet of `radii[k]` at vertex k.
## Returns the points; if `marks` is given it receives, per vertex, the indices
## [arc_start, arc_mid, arc_end] into the returned array.
static func rounded_polyline(pts: PackedVector2Array, radii: PackedFloat32Array, is_closed: bool, step: float, marks: Array = []) -> PackedVector2Array:
	var out := PackedVector2Array()
	var m := pts.size()
	var entry: Array[Vector2] = []
	var exit: Array[Vector2] = []
	var centre: Array[Vector2] = []
	var sweep: PackedFloat32Array = []
	var rad: PackedFloat32Array = []
	for k in m:
		var b := pts[k]
		if not is_closed and (k == 0 or k == m - 1):
			entry.append(b); exit.append(b); centre.append(b); sweep.append(0.0); rad.append(0.0)
			continue
		var a := pts[(k - 1 + m) % m]
		var c := pts[(k + 1) % m]
		var d1 := (b - a).normalized()
		var d2 := (c - b).normalized()
		var turn := d1.angle_to(d2)          # + = clockwise seen from above (x right, z down) = right turn
		var r := radii[k] if k < radii.size() else 0.0
		if absf(turn) < 0.002 or r <= 0.0:
			entry.append(b); exit.append(b); centre.append(b); sweep.append(0.0); rad.append(0.0)
			continue
		var t := r * tan(absf(turn) * 0.5)
		var room := minf((b - a).length(), (c - b).length()) * 0.499
		if t > room:
			t = room
			r = t / tan(absf(turn) * 0.5)
		var e := b - d1 * t
		var side := Vector2(-d1.y, d1.x) * signf(turn)   # towards the arc centre
		entry.append(e); exit.append(b + d2 * t); centre.append(e + side * r); sweep.append(turn); rad.append(r)
	marks.clear()
	for k in m:
		var i_start := out.size()
		if rad[k] <= 0.0:
			out.append(entry[k])
			marks.append([i_start, i_start, i_start])
		else:
			var steps := maxi(2, int(ceil(absf(sweep[k]) * rad[k] / step)))
			var v0 := entry[k] - centre[k]
			for j in steps + 1:
				out.append(centre[k] + v0.rotated(sweep[k] * j / steps))
			marks.append([i_start, i_start + steps / 2, out.size() - 1])
		# straight to the next vertex's arc entry
		if k < m - 1 or is_closed:
			var from := exit[k]
			var to := entry[(k + 1) % m]
			var seg := (to - from).length()
			var steps2 := int(floor(seg / step))
			for j in range(1, steps2 + 1):
				var p := from.lerp(to, float(j) * step / seg)
				if (p - to).length() > step * 0.25:
					out.append(p)
	return out


## Build from polygon corners (x, z) and fillet radii. `start` (closed paths)
## moves station 0 to the point of the line nearest to it. `smooth_m` is the
## half-width of the low-pass window that turns straight/arc joints into
## transitions (0 = exact arcs).
static func from_polygon(pts: PackedVector2Array, radii: PackedFloat32Array, is_closed: bool, station: float, smooth_m := 0.0, start := Vector2.INF) -> TrackPath:
	var marks: Array = []
	var dense := rounded_polyline(pts, radii, is_closed, minf(0.1, station * 0.25), marks)
	var mark_pts: Array = []
	for mk: Array in marks:
		mark_pts.append([dense[mk[0]], dense[mk[1]], dense[mk[2]]])
	var line := _resample(dense, is_closed, station)
	if smooth_m > 0.0:
		var half := maxi(1, int(round(smooth_m / station)))
		for pass_i in 2:
			line = _box_filter(line, half, is_closed)
		line = _resample(line, is_closed, station)
	if is_closed and start != Vector2.INF:
		var best := 0
		var best_d := INF
		for i in line.size():
			var d := line[i].distance_squared_to(start)
			if d < best_d:
				best_d = d
				best = i
		var rot := PackedVector2Array()
		for i in line.size():
			rot.append(line[(best + i) % line.size()])
		line = rot
	var path := TrackPath.new()
	path.closed = is_closed
	path._adopt(line)
	for k in pts.size():
		var mp: Array = mark_pts[k]
		path.corner_s0.append(path.nearest_xz(mp[0]).x * path.ds)
		path.corner_mid.append(path.nearest_xz(mp[1]).x * path.ds)
		path.corner_s1.append(path.nearest_xz(mp[2]).x * path.ds)
		var a := pts[(k - 1 + pts.size()) % pts.size()]
		var c := pts[(k + 1) % pts.size()]
		var turn := 0.0
		if is_closed or (k > 0 and k < pts.size() - 1):
			turn = (pts[k] - a).angle_to(c - pts[k])
		path.corner_turn.append(turn)
	return path


## Build directly from a polyline (already smooth), e.g. an offset of another path.
static func from_polyline(line: PackedVector2Array, is_closed: bool, station: float) -> TrackPath:
	var path := TrackPath.new()
	path.closed = is_closed
	path._adopt(_resample(line, is_closed, station))
	return path


static func _resample(line: PackedVector2Array, is_closed: bool, station: float) -> PackedVector2Array:
	var m := line.size()
	var cum := PackedFloat32Array()
	cum.resize(m + 1)
	cum[0] = 0.0
	var segs := m if is_closed else m - 1
	for i in segs:
		cum[i + 1] = cum[i] + line[i].distance_to(line[(i + 1) % m])
	var total := cum[segs]
	var count := maxi(4, int(round(total / station)))
	var step := total / count
	var out := PackedVector2Array()
	var j := 0
	var points := count if is_closed else count + 1
	for i in points:
		var s := minf(step * i, total)
		while j < segs - 1 and cum[j + 1] < s:
			j += 1
		var seg := cum[j + 1] - cum[j]
		var f := 0.0 if seg <= 0.0 else (s - cum[j]) / seg
		out.append(line[j].lerp(line[(j + 1) % m], clampf(f, 0.0, 1.0)))
	return out


static func _box_filter(line: PackedVector2Array, half: int, is_closed: bool) -> PackedVector2Array:
	var m := line.size()
	var out := PackedVector2Array()
	out.resize(m)
	for i in m:
		var acc := Vector2.ZERO
		var h := half
		if not is_closed:
			h = mini(half, mini(i, m - 1 - i))    # keep the end points fixed
		for k in range(-h, h + 1):
			acc += line[(i + k + m) % m]
		out[i] = acc / float(2 * h + 1)
	return out


func _adopt(line: PackedVector2Array) -> void:
	n = line.size()
	pos.resize(n)
	tan.resize(n)
	right.resize(n)
	curv.resize(n)
	var total := 0.0
	var segs := n if closed else n - 1
	for i in segs:
		total += line[i].distance_to(line[(i + 1) % n])
	length = total
	ds = total / segs
	for i in n:
		pos[i] = Vector3(line[i].x, 0.0, line[i].y)
		var a := line[(i - 1 + n) % n] if (closed or i > 0) else line[i]
		var b := line[(i + 1) % n] if (closed or i < n - 1) else line[i]
		var t := (b - a).normalized()
		tan[i] = t
		right[i] = Vector2(-t.y, t.x)
	var raw := PackedFloat32Array()
	raw.resize(n)
	for i in n:
		if not closed and (i == 0 or i == n - 1):
			raw[i] = 0.0
			continue
		var d0 := line[i] - line[(i - 1 + n) % n]
		var d1 := line[(i + 1) % n] - line[i]
		raw[i] = d0.angle_to(d1) / ds
	for i in n:
		var p := raw[(i - 1 + n) % n] if (closed or i > 0) else raw[i]
		var q := raw[(i + 1) % n] if (closed or i < n - 1) else raw[i]
		curv[i] = (p + 2.0 * raw[i] + q) * 0.25


## pos[i].y = fn.call(x, z) for every station.
func set_elevation(fn: Callable) -> void:
	for i in n:
		pos[i].y = fn.call(pos[i].x, pos[i].z)


func wrap_i(i: int) -> int:
	if closed:
		return posmod(i, n)
	return clampi(i, 0, n - 1)


func wrap_s(s: float) -> float:
	return fposmod(s, length) if closed else clampf(s, 0.0, length)


## Signed shortest distance from s0 to s along the lap (closed: -L/2..L/2).
func delta_s(s: float, s0: float) -> float:
	var d := s - s0
	if closed:
		d = fposmod(d + length * 0.5, length) - length * 0.5
	return d


## 1 inside [s0, s1] (may wrap), 0 outside, smooth over `ramp` metres (the
## ramps lie outside the interval).
func window(s: float, s0: float, s1: float, ramp: float) -> float:
	var span := s1 - s0
	if closed:
		span = fposmod(span, length)
	var d := s - s0
	if closed:
		d = fposmod(d + ramp, length) - ramp     # -ramp .. L-ramp
	if d < -ramp or d > span + ramp:
		return 0.0
	if d < 0.0:
		return smoothstep(-ramp, 0.0, d) if ramp > 0.0 else 0.0
	if d > span:
		return 1.0 - smoothstep(span, span + ramp, d) if ramp > 0.0 else 0.0
	return 1.0


func _lerp_i(sf: float) -> Array:
	var i0 := int(floor(sf))
	var f := sf - i0
	var a := wrap_i(i0)
	var b := wrap_i(i0 + 1)
	return [a, b, f]


## Point at arc length s, lateral offset u (y = base elevation).
func point(s: float, u := 0.0) -> Vector3:
	var l := _lerp_i(wrap_s(s) / ds)
	var p: Vector3 = pos[l[0]].lerp(pos[l[1]], l[2])
	var r: Vector2 = right[l[0]].lerp(right[l[1]], l[2])
	return p + Vector3(r.x, 0.0, r.y) * u


func tangent(s: float) -> Vector3:
	var l := _lerp_i(wrap_s(s) / ds)
	var t: Vector2 = tan[l[0]].lerp(tan[l[1]], l[2]).normalized()
	return Vector3(t.x, 0.0, t.y)


func curvature(s: float) -> float:
	var l := _lerp_i(wrap_s(s) / ds)
	return lerpf(curv[l[0]], curv[l[1]], l[2])


## Frame at s: -Z = riding direction, +X = right, origin on the line (+ u, + lift).
func frame(s: float, u := 0.0, lift := 0.0) -> Transform3D:
	var t := tangent(s)
	var basis := Basis.looking_at(t, Vector3.UP)
	return Transform3D(basis, point(s, u) + Vector3.UP * lift)


## Nearest station to a point (x, z). Returns Vector3(fractional station
## index, lateral offset u (+ right), horizontal distance). With `hint` (a
## station index) only +-window stations around it are searched.
func nearest_xz(p: Vector2, hint := -1, window_n := 80) -> Vector3:
	var best := 0
	var best_d := INF
	if hint >= 0:
		for k in range(-window_n, window_n + 1):
			var i := hint + k
			if closed:
				i = posmod(i, n)
			elif i < 0 or i >= n:
				continue
			var q := pos[i]
			var d := (q.x - p.x) * (q.x - p.x) + (q.z - p.y) * (q.z - p.y)
			if d < best_d:
				best_d = d
				best = i
	else:
		var stride := maxi(1, int(4.0 / ds))
		var i := 0
		while i < n:
			var q := pos[i]
			var d := (q.x - p.x) * (q.x - p.x) + (q.z - p.y) * (q.z - p.y)
			if d < best_d:
				best_d = d
				best = i
			i += stride
		return nearest_xz(p, best, stride + 1)
	# refine along the segment
	var c := pos[best]
	var t := tan[best]
	var rel := Vector2(p.x - c.x, p.y - c.z)
	var along := rel.dot(t)
	var sf := float(best) + along / ds
	if closed:
		sf = fposmod(sf, float(n))
	else:
		sf = clampf(sf, 0.0, float(n - 1))
	var u := rel.dot(right[best])
	return Vector3(sf, u, absf(u) if absf(along) < ds else rel.length())


func nearest(p: Vector3, hint := -1, window_n := 80) -> Vector3:
	return nearest_xz(Vector2(p.x, p.z), hint, window_n)


## Smallest distance between two parts of the line that are more than
## `exclude_m` apart along it (self-intersection / spacing check).
func min_self_distance(exclude_m: float, stride_m := 2.0) -> float:
	var stride := maxi(1, int(stride_m / ds))
	var best := INF
	var i := 0
	while i < n:
		var j := i + stride
		while j < n:
			var along := (j - i) * ds
			if closed:
				along = minf(along, length - along)
			if along > exclude_m:
				var d := Vector2(pos[i].x - pos[j].x, pos[i].z - pos[j].z).length_squared()
				if d < best:
					best = d
			j += stride
		i += stride
	return sqrt(best)


func bounds_xz() -> Rect2:
	var r := Rect2(pos[0].x, pos[0].z, 0.0, 0.0)
	for p in pos:
		r = r.expand(Vector2(p.x, p.z))
	return r


## ASCII sketch (x right, z down), for docs and eyeballing a layout.
func ascii(cols := 100, mark_every_m := 0.0) -> String:
	var r := bounds_xz().grow(2.0)
	var rows := maxi(4, int(cols * r.size.y / r.size.x * 0.5))
	var grid: Array[PackedByteArray] = []
	for y in rows:
		var row := PackedByteArray()
		row.resize(cols)
		row.fill(32)
		grid.append(row)
	for i in n:
		var cx := clampi(int((pos[i].x - r.position.x) / r.size.x * cols), 0, cols - 1)
		var cy := clampi(int((pos[i].z - r.position.y) / r.size.y * rows), 0, rows - 1)
		var ch := 35 if absf(curv[i]) > 0.004 else 46 if grid[cy][cx] == 32 else grid[cy][cx]
		if grid[cy][cx] == 32 or grid[cy][cx] == 46:
			grid[cy][cx] = ch
		if mark_every_m > 0.0:
			var k := int(i * ds / mark_every_m)
			if int((i - 1) * ds / mark_every_m) != k or i == 0:
				grid[cy][cx] = 48 + k % 10 if k < 10 else 65 + (k - 10) % 26
	var text := ""
	for row in grid:
		text += row.get_string_from_ascii().rstrip(" ") + "\n"
	return text
