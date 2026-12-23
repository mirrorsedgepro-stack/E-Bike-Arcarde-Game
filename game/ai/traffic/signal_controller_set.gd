class_name SignalControllerSet
extends RefCounted
## Fixed-time traffic signals for every controller of a RoadGraph.
##
## Stateless: the aspect is a pure function of (controller, phase group, world
## time), so the server, an agent worker and every client agree without any
## replication as long as they share the world clock (seconds).
##
## Cycle of a controller with G groups: for each group in turn
##   green (green_s) -> amber (amber_s) -> all red (all_red_s).
## Each controller gets a deterministic offset from its id so the city is not
## synchronised. Pedestrian crossings "walk" during the green of the group
## stored for them (the cross street's group), minus a clearance interval.

const SIG_GREEN := 0
const SIG_AMBER := 1
const SIG_RED := 2
const GROUP_UNSIGNALISED := 255

var green_s := 18.0
var amber_s := 3.5
var all_red_s := 2.0
var ped_clearance_s := 7.0      ## flashing don't-walk at the end of the green

var _graph: RoadGraph
var _offset := PackedFloat32Array()
var _groups := PackedByteArray()


func _init(graph: RoadGraph = null) -> void:
	if graph != null:
		set_graph(graph)


func set_graph(graph: RoadGraph) -> void:
	_graph = graph
	var n := graph.signal_count()
	_offset.resize(n)
	_groups.resize(n)
	for c: int in n:
		_groups[c] = maxi(1, graph.signal_group_count[c])
		# cheap integer hash -> offset in [0, cycle)
		var h := (c * 2654435761 + 12345) & 0x7fffffff
		_offset[c] = float(h % 1000) * 0.001 * cycle_length(c)


func controller_count() -> int:
	return _offset.size()


func slot_length() -> float:
	return green_s + amber_s + all_red_s


func cycle_length(controller: int) -> float:
	return slot_length() * _groups[controller]


## Aspect shown to phase group `group` of `controller` at world time `t` (s).
func group_state(controller: int, group: int, t: float) -> int:
	var slot := green_s + amber_s + all_red_s
	var ph := fposmod(t + _offset[controller], slot * _groups[controller])
	var idx := int(ph / slot)
	if idx != group:
		return SIG_RED
	var w := ph - idx * slot
	if w < green_s:
		return SIG_GREEN
	if w < green_s + amber_s:
		return SIG_AMBER
	return SIG_RED


## Aspect for vehicles on approach lane `approach_edge` (the lane ENDING at the
## stop line). Unknown lanes are GREEN (not controlled).
func state(controller: int, approach_edge: int, t: float) -> int:
	if controller < 0 or controller >= _offset.size():
		return SIG_GREEN
	var g := _graph.signal_group_of(approach_edge)
	if g < 0 or g == GROUP_UNSIGNALISED:
		return SIG_GREEN
	return group_state(controller, g, t)


## Pedestrian aspect of a crossing edge: GREEN = walk, AMBER = finish crossing
## but do not start, RED = don't walk. Unsignalised crossings are always GREEN
## (zebra: pedestrians have priority, traffic yields).
func crossing_state(crossing_edge: int, t: float) -> int:
	var c := _graph.edge_signal(crossing_edge)
	if c < 0:
		return SIG_GREEN
	var g := _graph.signal_group_of(crossing_edge)
	if g < 0 or g == GROUP_UNSIGNALISED:
		return SIG_GREEN
	var slot := green_s + amber_s + all_red_s
	var ph := fposmod(t + _offset[c], slot * _groups[c])
	var idx := int(ph / slot)
	if idx != g:
		return SIG_RED
	var w := ph - idx * slot
	if w < green_s - ped_clearance_s:
		return SIG_GREEN
	if w < green_s:
		return SIG_AMBER
	return SIG_RED


## Seconds until the aspect of `group` next changes.
func time_to_change(controller: int, group: int, t: float) -> float:
	var slot := green_s + amber_s + all_red_s
	var cyc := slot * _groups[controller]
	var ph := fposmod(t + _offset[controller], cyc)
	var start := group * slot
	var rel := fposmod(ph - start, cyc)
	if rel < green_s:
		return green_s - rel
	if rel < green_s + amber_s:
		return green_s + amber_s - rel
	return cyc - rel
