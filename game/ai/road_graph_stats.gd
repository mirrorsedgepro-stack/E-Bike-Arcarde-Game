class_name RoadGraphStats
extends RefCounted
## Sanity metrics for a RoadGraph (loader validation, docs, tests).

## Returns counts and connectivity figures:
##   nodes, edges, by_kind[6], car_lanes, connectors, car_lane_km,
##   avg_car_lane_m, short_car_lanes (< 8 m), sinks (car lanes with no way
##   out), sources (no way in), uturn_dead_ends, scc_count,
##   largest_scc_share (by lane count), largest_scc_share_len (by length),
##   signals, roundabout_lanes, ped_edge_km, conflicts
## With `mark`, car edges of the largest strongly connected component get
## RoadGraph.EF_MAIN_NET (traffic spawns and prefers to stay there).
static func analyse(g: RoadGraph, mark: bool = false) -> Dictionary:
	var ne := g.edge_count()
	var by_kind: Array[int] = [0, 0, 0, 0, 0, 0]
	var car := PackedByteArray()
	car.resize(ne)
	var car_lanes := 0
	var connectors := 0
	var car_len := 0.0
	var ped_len := 0.0
	var short := 0
	var sinks := 0
	var sources := 0
	var uturns := 0
	var ring := 0
	var conflicts := 0
	for e: int in ne:
		by_kind[g.edge_kind(e)] += 1
		var f := g.edge_flags(e)
		if f & RoadGraph.EF_CAR_OK:
			car[e] = 1
			if f & RoadGraph.EF_JUNCTION:
				connectors += 1
				conflicts += g.conflict_end(e) - g.conflict_begin(e)
				if f & RoadGraph.EF_DEAD_END:
					uturns += 1
			else:
				car_lanes += 1
				car_len += g.edge_length(e)
				if g.edge_length(e) < 8.0:
					short += 1
				if f & RoadGraph.EF_ROUNDABOUT:
					ring += 1
		elif f & RoadGraph.EF_PED_OK:
			ped_len += g.edge_length(e)
	for e: int in ne:
		if car[e] == 0 or (g.edge_flags(e) & RoadGraph.EF_JUNCTION):
			continue
		var has_out := false
		for o: int in g.out_edges(g.edge_to(e)):
			if car[o]:
				has_out = true
				break
		if not has_out:
			sinks += 1
		var has_in := false
		for i: int in g.in_edges(g.edge_from(e)):
			if car[i]:
				has_in = true
				break
		if not has_in:
			sources += 1
	# strongly connected components over car edges (Kosaraju, iterative);
	# lane changes count as links
	var order := PackedInt32Array()
	var seen := PackedByteArray()
	seen.resize(ne)
	var stack := PackedInt32Array()
	var it := PackedInt32Array()
	for start: int in ne:
		if car[start] == 0 or seen[start]:
			continue
		stack.append(start)
		it.append(0)
		seen[start] = 1
		while not stack.is_empty():
			var e := stack[stack.size() - 1]
			var k := it[it.size() - 1]
			var outs := g.out_edges(g.edge_to(e))
			var nxt := -1
			while nxt < 0:
				var cand := -1
				if k < outs.size():
					cand = outs[k]
				elif k == outs.size():
					cand = g.edge_left_neighbour(e)
				elif k == outs.size() + 1:
					cand = g.edge_right_neighbour(e)
				else:
					break
				k += 1
				if cand >= 0 and car[cand] and not seen[cand]:
					nxt = cand
			it[it.size() - 1] = k
			if nxt >= 0:
				seen[nxt] = 1
				stack.append(nxt)
				it.append(0)
			else:
				order.append(e)
				stack.resize(stack.size() - 1)
				it.resize(it.size() - 1)
	# reverse graph pass
	var comp := PackedInt32Array()
	comp.resize(ne)
	comp.fill(-1)
	# reverse lane-change links: who has e as a neighbour
	var rev_nb: Array = []
	rev_nb.resize(ne)
	for e: int in ne:
		if car[e] == 0:
			continue
		for nb: int in [g.edge_left_neighbour(e), g.edge_right_neighbour(e)]:
			if nb >= 0 and car[nb]:
				if rev_nb[nb] == null:
					rev_nb[nb] = []
				(rev_nb[nb] as Array).append(e)
	var scc_count := 0
	var best_n := 0
	var best_len := 0.0
	var lanes_total := 0
	for idx: int in range(order.size() - 1, -1, -1):
		var root := order[idx]
		if comp[root] >= 0:
			continue
		var n := 0
		var l := 0.0
		stack.append(root)
		comp[root] = scc_count
		while not stack.is_empty():
			var e := stack[stack.size() - 1]
			stack.resize(stack.size() - 1)
			if not (g.edge_flags(e) & RoadGraph.EF_JUNCTION):
				n += 1
				l += g.edge_length(e)
			for i: int in g.in_edges(g.edge_from(e)):
				if car[i] and comp[i] < 0:
					comp[i] = scc_count
					stack.append(i)
			if rev_nb[e] != null:
				for i: int in (rev_nb[e] as Array):
					if comp[i] < 0:
						comp[i] = scc_count
						stack.append(i)
		lanes_total += n
		if n > best_n:
			best_n = n
			best_len = l
		scc_count += 1
	if mark:
		var best_comp := -1
		var counts: Dictionary = {}
		for e: int in ne:
			if comp[e] >= 0 and not (g.edge_flags(e) & RoadGraph.EF_JUNCTION):
				counts[comp[e]] = int(counts.get(comp[e], 0)) + 1
		var bn := 0
		for c: int in counts:
			if counts[c] > bn:
				bn = counts[c]
				best_comp = c
		for e: int in ne:
			var f := g.edge_flags(e)
			if comp[e] == best_comp and best_comp >= 0:
				g.set_edge_flags(e, f | RoadGraph.EF_MAIN_NET)
			else:
				g.set_edge_flags(e, f & ~RoadGraph.EF_MAIN_NET)
		g.meta["main_net"] = true
	return {
		"nodes": g.node_count(), "edges": ne, "by_kind": by_kind, "car_lanes": car_lanes, "connectors": connectors,
		"car_lane_km": car_len / 1000.0, "avg_car_lane_m": car_len / maxf(car_lanes, 1.0), "short_car_lanes": short,
		"sinks": sinks, "sources": sources, "uturn_dead_ends": uturns, "scc_count": scc_count,
		"largest_scc_share": float(best_n) / maxf(car_lanes, 1.0), "largest_scc_share_len": best_len / maxf(car_len, 1.0),
		"signals": g.signal_count(), "roundabout_lanes": ring, "ped_edge_km": ped_len / 2000.0, "conflicts": conflicts,
	}
