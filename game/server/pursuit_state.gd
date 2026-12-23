class_name PursuitState
extends RefCounted
## Shared police heat: data model + the API the Phase 3 police AI drives.
## No AI here. Rules (docs/NETWORK.md 9):
##   * Heat 0..5 is per player. A wanted player (heat > 0) belongs to exactly
##     one pursuit GROUP; police units are assigned to groups, not players.
##   * Two wanted players within `merge_radius_m` share a group (their groups
##     merge): the same units chase both, group heat = max member heat.
##   * A player with heat 0 near a pursuit is a WITNESS: the units replicate
##     to them through ordinary interest management, but they are not a
##     target until an offence is reported for them (blocking / ramming a unit
##     is an offence -> they join the group: "distracting cops for friends").
##   * A member further than `split_radius_m` from every other member for
##     `split_time_s` leaves into a group of their own, taking no units.
##   * Units pick targets inside their group via pick_target(): the member
##     with the best visibility-weighted proximity, so one rider can draw the
##     units off another.
##   * Groups escape together: when the group loses all sight for the search
##     time the AI calls decay_group() and every member drops a level.

enum GroupState { PURSUIT, SEARCH, COOLDOWN }

const MAX_HEAT := 5

signal heat_changed(player_id: int)        ## heat or group membership changed
signal group_changed(group_id: int)        ## members, units or state changed
signal group_closed(group_id: int)

var merge_radius_m := 300.0
var split_radius_m := 900.0
var split_time_s := 20.0


class Group:
	extends RefCounted
	var id := 0
	var members := PackedInt32Array()
	var units := PackedInt32Array()        ## NPC ids of assigned police units
	var state := GroupState.PURSUIT
	var last_seen := Vector3.ZERO          ## global x, y, z of the last sighting
	var last_seen_ms := 0
	var search_s := 0.0

	func heat(owner: PursuitState) -> int:
		var h := 0
		for m: int in members:
			h = maxi(h, owner.get_heat(m))
		return h


var _heat: Dictionary = {}             ## player id -> int
var _group_of: Dictionary = {}         ## player id -> group id
var _groups: Dictionary = {}           ## group id -> Group
var _pos: Dictionary = {}              ## player id -> Vector3 (global)
var _alone_s: Dictionary = {}          ## player id -> seconds isolated from the group
var _next_group := 1


func get_heat(player_id: int) -> int:
	return _heat.get(player_id, 0)


func get_group_id(player_id: int) -> int:
	return _group_of.get(player_id, 0)


func get_group(group_id: int) -> Group:
	return _groups.get(group_id)


func get_groups() -> Array:
	return _groups.values()


func group_count() -> int:
	return _groups.size()


## Police AI / game rules: an offence by `player_id`. Raises heat to at least
## `min_level` (or by one level when min_level <= current), opens a group.
func report_offence(player_id: int, min_level: int = 1, _reason: StringName = &"") -> void:
	var h := get_heat(player_id)
	set_heat(player_id, clampi(maxi(h + 1, min_level) if min_level <= h else min_level, 0, MAX_HEAT))


func set_heat(player_id: int, level: int) -> void:
	level = clampi(level, 0, MAX_HEAT)
	var old := get_heat(player_id)
	if level == old:
		return
	_heat[player_id] = level
	if level > 0 and not _group_of.has(player_id):
		_join(player_id, _find_group_near(player_id))
	elif level == 0:
		_leave(player_id)
	heat_changed.emit(player_id)
	var g := get_group_id(player_id)
	if g != 0:
		group_changed.emit(g)


## Every member of the group drops one heat level (search expired).
func decay_group(group_id: int) -> void:
	var g: Group = _groups.get(group_id)
	if g == null:
		return
	for m: int in g.members.duplicate():
		set_heat(m, get_heat(m) - 1)


func assign_unit(group_id: int, npc_id: int) -> void:
	var g: Group = _groups.get(group_id)
	if g != null and not g.units.has(npc_id):
		g.units.append(npc_id)
		group_changed.emit(group_id)


func release_unit(group_id: int, npc_id: int) -> void:
	var g: Group = _groups.get(group_id)
	if g != null:
		var i := g.units.find(npc_id)
		if i >= 0:
			g.units.remove_at(i)
			group_changed.emit(group_id)


func set_group_state(group_id: int, state: GroupState) -> void:
	var g: Group = _groups.get(group_id)
	if g != null and g.state != state:
		g.state = state
		group_changed.emit(group_id)


func report_sighting(group_id: int, pos: Vector3, now_ms: int) -> void:
	var g: Group = _groups.get(group_id)
	if g != null:
		g.last_seen = pos
		g.last_seen_ms = now_ms


## Target choice for one unit at `unit_pos`: the nearest member, with
## `visible` (player id -> bool, from the AI's line-of-sight tests) members
## preferred 3:1. 0 when the group is empty.
func pick_target(group_id: int, unit_pos: Vector3, visible: Dictionary = {}) -> int:
	var g: Group = _groups.get(group_id)
	if g == null:
		return 0
	var best := 0
	var best_score := INF
	for m: int in g.members:
		var p: Vector3 = _pos.get(m, Vector3.ZERO)
		var d := Vector2(p.x - unit_pos.x, p.z - unit_pos.z).length()
		var score := d * (1.0 if visible.get(m, true) else 3.0) / float(maxi(get_heat(m), 1))
		if score < best_score:
			best_score = score
			best = m
	return best


func remove_player(player_id: int) -> void:
	if _heat.has(player_id):
		_heat.erase(player_id)
		_leave(player_id)
	_pos.erase(player_id)
	_alone_s.erase(player_id)


## Feeds positions (global) and applies the merge / split rules.
func update(dt: float, positions: Dictionary) -> void:
	_pos = positions
	# Merge: wanted players of different groups that are close.
	var wanted: Array = _group_of.keys()
	for i: int in wanted.size():
		for j: int in range(i + 1, wanted.size()):
			var a: int = wanted[i]
			var b: int = wanted[j]
			var ga: int = _group_of.get(a, 0)
			var gb: int = _group_of.get(b, 0)
			if ga == 0 or gb == 0 or ga == gb:
				continue
			if _dist(a, b) <= merge_radius_m:
				_merge(ga, gb)
	# Split: a member far from all the others for long enough.
	for pid: int in _group_of.keys():
		var g: Group = _groups.get(_group_of[pid])
		if g == null or g.members.size() < 2:
			_alone_s.erase(pid)
			continue
		var near := false
		for m: int in g.members:
			if m != pid and _dist(pid, m) <= split_radius_m:
				near = true
				break
		if near:
			_alone_s.erase(pid)
			continue
		var t: float = float(_alone_s.get(pid, 0.0)) + dt
		_alone_s[pid] = t
		if t >= split_time_s:
			_alone_s.erase(pid)
			_leave(pid)
			_join(pid, 0)
			heat_changed.emit(pid)


func _dist(a: int, b: int) -> float:
	var pa: Vector3 = _pos.get(a, Vector3.ZERO)
	var pb: Vector3 = _pos.get(b, Vector3.ZERO)
	return Vector2(pa.x - pb.x, pa.z - pb.z).length()


func _find_group_near(player_id: int) -> int:
	for other: int in _group_of:
		if other != player_id and _pos.has(other) and _pos.has(player_id) \
				and _dist(player_id, other) <= merge_radius_m:
			return _group_of[other]
	return 0


func _join(player_id: int, group_id: int) -> void:
	var g: Group = _groups.get(group_id)
	if g == null:
		g = Group.new()
		g.id = _next_group
		_next_group = _next_group % 65535 + 1
		_groups[g.id] = g
	g.members.append(player_id)
	_group_of[player_id] = g.id
	group_changed.emit(g.id)


func _leave(player_id: int) -> void:
	var gid: int = _group_of.get(player_id, 0)
	if gid == 0:
		return
	_group_of.erase(player_id)
	var g: Group = _groups.get(gid)
	if g == null:
		return
	var i := g.members.find(player_id)
	if i >= 0:
		g.members.remove_at(i)
	if g.members.is_empty():
		_groups.erase(gid)
		group_closed.emit(gid)
	else:
		group_changed.emit(gid)


func _merge(keep: int, drop: int) -> void:
	var a: Group = _groups.get(keep)
	var b: Group = _groups.get(drop)
	if a == null or b == null:
		return
	for m: int in b.members:
		a.members.append(m)
		_group_of[m] = keep
	for u: int in b.units:
		if not a.units.has(u):
			a.units.append(u)
	_groups.erase(drop)
	group_closed.emit(drop)
	group_changed.emit(keep)
	for m: int in b.members:
		heat_changed.emit(m)
