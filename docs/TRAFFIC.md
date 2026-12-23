# Road graph and ambient traffic

Left-hand traffic for the e-bike simulator: a lane-level road graph, the world
context agents read, and car / van / bus agents that run headlessly inside
`NpcWorld` (dedicated server, agent worker or in-process host).

Code: `game/ai/road_graph*.gd`, `game/ai/world_context.gd`,
`game/ai/spatial_hash.gd`, `game/ai/traffic/`. Tests: `game/tests/traffic_*.gd`.
Contract: `docs/PHASE3_CONTRACTS.md` (this file lists every addition to it).

```
godot --headless --path game --import                      # once, after new class_names
godot --headless --path game -s tests/traffic_graph_test.gd
godot --headless --path game -s tests/traffic_sim_test.gd      # ~2.5 min; "-- --quick", "-- --case=roundabout"
godot --headless --path game -s tests/traffic_host_test.gd
```

## 1. Integration (for the lead)

```gdscript
# once per map -------------------------------------------------------------
var graph: RoadGraph = TrafficDirector.load_or_build("user://cache/%s.rgc" % map_id, func() -> RoadGraph:
    return RoadGraphHints.load_file(map_def.road_hints_path))          # Tokyo
    # return RoadGraphOsm.load_dir("res://assets/map_data/chunks")     # Sydney / Oran Park
var ctx := WorldContext.new(graph)          # ONE context, shared with pedestrians and police
var traffic := TrafficDirector.new(graph, ctx)
npc_world.per_chunk_cap = 32                # default is 14: traffic alone takes 12
traffic.register(npc_world)                 # FIRST: slots 0-11, then pedestrians, then police

# every NPC tick, before npc_world.tick(dt, now_ms) --------------------------
traffic.pre_tick(now_ms)                    # ctx.world_time_s = now_ms / 1000 (signals)
ctx.time_of_day = hours                     # density, headlights
ctx.wetness = wet
for p in players: ctx.set_player(p.id, p.position, p.velocity, p.state_dict)
# on leave: ctx.remove_player(id)
```

- **The binary cache is mandatory on the server.** `load_or_build` reads the
  `.rgc` file if it exists (Oran Park: 0.8 s) and only otherwise runs the
  loader (Oran Park: 6-10 s of JSON parsing and building) and writes it.
  Delete the file when the map data changes; the cache carries a format version
  (`RoadGraph.CACHE_VERSION`) and a stale version is rebuilt automatically.
- `NpcWorld` needs **no `ctx` property for traffic**: agents reach graph and
  context through the director's `TrafficShared`. If the lead adds
  `npc_world.ctx` for other agents, hand it the same `WorldContext`.
- `ctx.sync_agents(npc_world.awake)` is called by traffic once per world tick
  (first traffic agent that ticks). If the host or another director already
  does it every tick, set `traffic.shared.auto_sync_ctx = false`.
- The agent worker process runs the same code; it must feed `set_player` from
  the player states it receives, otherwise every vehicle runs at LOD 2 and
  nobody brakes for riders.
- Police: any awake agent whose `flags` carry `NF_SIREN` is seen by traffic
  (pull over, hold at junctions). Nothing else to wire.
- **Dormant slots.** `NpcWorld` fills every registered slot of every active
  chunk. A slot that should not drive (chunk without car lanes, night density)
  stays alive but DORMANT: `state == 255`, parked at the chunk centre at
  `y = -1000`, not registered on any lane, re-checked every 15 s. Clients must
  not draw traffic records with `state == 255`. Applied by the integration
  (`NpcWorld.due()` / `is_idle_slot()`, the server's send loop and
  `NetWorldView`; idle slots are also ticked only every 8th tick), in this
  form:

  ```gdscript
  func due(a: NpcAgent) -> bool:
      if a.state == 255 and a.changed_tick < tick_count:      # dormant traffic slot: send the change once, then no keyframes
          return false
      return a.changed_tick >= tick_count or ((tick_count + a.id) % keyframe_ticks) == 0
  ```
- `game/server/server_core.gd` still registers `NpcDemoCar` with
  `cfg.i("npc_per_chunk")`; replace that line with `traffic.register(npc_world)`
  and set `per_chunk_cap` to 32.
- Vehicles are kinematic (they follow lanes). Collisions between a rider and
  a vehicle are the physics side's business; traffic only avoids them. It does
  not call `ctx.report_event`.

### Slot budget

32 ids per chunk for all types. Agreed split, registration order
traffic -> pedestrians -> police:

| slots | type | count |
|---|---|---|
| 0-8 | `NPC_CAR` | 9 (`TrafficDirector.cars_per_chunk`) |
| 9-10 | `NPC_VAN` | 2 (`vans_per_chunk`) |
| 11 | `NPC_BUS` | 1 (`buses_per_chunk`) |
| 12-25 | `NPC_PEDESTRIAN` | 14 |
| 26-31 | police | 6 |

12 vehicles per km² works for Oran Park (suburban; a 3 x 3 bubble is up to 108
traffic slots per player, the busiest chunk has 34 lane-km). It is thin for
Tokyo: the whole map is four chunks, so at most 48 vehicles on 95 lane-km
(the 200-vehicle test below runs four times that). If Tokyo should look busy,
give it its own split in the `MapDef` (e.g. traffic 18 = 14 + 3 + 1,
pedestrians 10, police 4); more than that needs a larger
`NPC_SLOTS_PER_CHUNK` in the protocol. The share of slots that actually drive
follows `TrafficTuning.density_at(hour)`: 100 % in the rush hours, 75 % at
midday, 30 % at night.

## 2. Graph data model (`RoadGraph`)

Directed **lane** edges between nodes; every edge is a `PackedVector3Array`
polyline with cumulative lengths. All per-edge data lives in packed arrays;
`sample`, `sample_dir`, `nearest_edge_fast`, `project_on_edge` and the
accessors allocate nothing.

- Car lanes: one edge per lane and direction, offset to the **left** of the
  road centre-line (lane 0 = kerb lane). `edge_left_neighbour` /
  `edge_right_neighbour` link parallel lanes of one direction,
  `edge_opposite` the innermost lanes of the two directions.
- Junctions: one **connector** edge (`EF_JUNCTION`, cubic Bézier) per allowed
  lane-to-lane movement, with `edge_turn` (`TURN_STRAIGHT/LEFT/RIGHT/UTURN`),
  `edge_junction` (junction id) and a conflict list
  (`conflict_begin/_end/_edge/_relation`: `REL_YIELD`, `REL_PRIORITY`,
  `REL_EQUAL`). Near-straight two-arm vertices are plain joins; bends and
  3+ arm vertices are junctions; junctions closer than 14 m merge.
- Priority: signals; else road rank (class) and T-junction stems give way
  (`EF_GIVE_WAY` on the approach lane); right turns yield to oncoming
  straight / left traffic; equal roads give way to the right.
- Roundabouts: ring lanes carry `EF_ROUNDABOUT`, run clockwise, are never
  merged into one junction; every entry yields to the ring; exits are
  `TURN_LEFT`.
- Dead ends get a U-turn connector (`EF_DEAD_END`), so culs-de-sac do not
  strand cars. `EF_MAIN_NET` marks the largest strongly connected car network;
  cars spawn only there and avoid leaving it.
- Pedestrian edges come in pairs (both directions): `KIND_FOOTPATH` along
  roads and as mapped, `KIND_CROSSING` over each arm of a junction and where a
  path meets a road (`EF_SIGNAL` if signal-controlled, else zebra),
  `KIND_STEPS`, `KIND_TRAIL`. `KIND_LANEWAY`: too narrow for cars (no
  `EF_CAR_OK`).
- Signals: `signal_at(node)`, `edge_signal(lane)`, `signal_group_of(lane)`.
  `SignalControllerSet` (owned by `WorldContext`) runs fixed-time plans as a
  pure function of `world_time_s`: per group 18 s green, 3.5 s amber, 2 s
  all-red; offset from the controller id; a crossing walks while the road it
  spans is red, minus 7 s clearance.
- Indexes: 40 m cell hash for `nearest_edge*` (exact grid traversal: a lane is
  in every cell it touches), per-chunk edge lists (`edges_in_chunk`), chunk
  convention of `net_protocol.gd` (east +X, south +Z, `cz * 16 + cx`).
- `find_path` is A* on length with lane changes as zero-cost links;
  `kind_mask` and `require_flags` restrict it (`MASK_CAR` + `EF_CAR_OK` for
  cars, `MASK_PED` for walkers).
- Cache: `save_cache(path)` / `RoadGraph.load_cache(path)`; magic `EBRG`.

Flags: `EF_ONEWAY 1, EF_ARTERIAL 2, EF_BRIDGE 4, EF_TUNNEL 8, EF_CAR_OK 16,
EF_PED_OK 32, EF_BIKE_ONLY 64, EF_JUNCTION 128, EF_SIGNAL 256, EF_GIVE_WAY 512,
EF_DEAD_END 1024, EF_ROUNDABOUT 2048, EF_MAIN_NET 4096`.

### Additions to the contract (stable; other agents rely on them)

```gdscript
# RoadGraph
const EF_SIGNAL, EF_GIVE_WAY, EF_DEAD_END, EF_ROUNDABOUT, EF_MAIN_NET, EF_JUNCTION, EF_CAR_OK, EF_PED_OK, EF_BIKE_ONLY
const MASK_CAR, MASK_PED, MASK_ALL; TURN_*; REL_*
func find_path(from_edge: int, to_edge: int, kind_mask: int, lane_changes := true, require_flags := 0) -> PackedInt32Array
func nearest_edge_fast(pos: Vector3, kind_mask: int, max_dist: float, flat := false) -> bool   # sets near_edge / near_s / near_dist
func project_on_edge(e: int, pos: Vector3) -> float      # signed lateral offset, + = left; sets near_s / near_dist
func edge_turn(e) / edge_road(e) / edge_junction(e) / edge_signal(e) / signal_group_of(e) / is_car_lane(e)
func edge_point_count(e) / edge_point(e, i) / edge_points(e)
func conflict_begin(e) / conflict_end(e) / conflict_edge(i) / conflict_relation(i)
static func chunk_of(x: float, z: float) -> int
func save_cache(path: String) -> Error;  static func load_cache(path: String) -> RoadGraph;  func content_hash() -> int
var meta: Dictionary, bounds_min: Vector3, bounds_max: Vector3
# nearest_edge() returns a REUSED Dictionary ({} when nothing is in range): copy it if you keep it.

# WorldContext
var world_time_s: float; var signals: SignalControllerSet; signal event_reported(kind, pos, data)
const SIG_GREEN = 0, SIG_AMBER = 1, SIG_RED = 2
func set_player(id: int, pos: Vector3, vel: Vector3, state: Dictionary = {}) / remove_player(id) / clear_players()
func player_count() / player_position_at(i) / player_velocity_at(i) / player_state_at(i) / nearest_player_distance(pos)
func sync_agents(agents: Array) / agents_near_into(out: Array, pos: Vector3, radius: float, type_mask: int) -> int
func signal_time_left(controller: int, approach_edge: int) -> float
func crossing_state(crossing_edge: int) -> int           # SIG_GREEN = walk; unsignalised crossings always walk
func add_occluder(rect: Rect2, top_y: float) / clear_occluders()      # line_of_sight() tests these 2.5D boxes
```

## 3. Loaders

All loaders feed `RoadGraphBuilder` (`add_way(points, attrs, ids)`,
`mark_signal(pos, id)`, `mark_signal_near(pos, tol)`, `auto_intersect(tol)`,
`build()`), which makes lanes, connectors, conflicts, footpaths and crossings.

### `RoadGraphHints`: scene maps (Tokyo)

`RoadGraphHints.load_file(path, xform := Transform3D.IDENTITY) -> RoadGraph`.
Two dialects are accepted and may be mixed.

**(a) Map-generated file, as written for Tokyo**
(`game/assets/models/maps/tokyo/tokyo_road_hints.json`, world metres):

```json
{ "format": 1, "left_hand_traffic": true,
  "roads": [ { "id": "ew_0", "kind": "boulevard", "lanes_each_way": 4, "lane_width": 3.221,
               "carriageway_width": 25.77, "footpath_width": 5.2,
               "points": [[-510.2, 0, -597.4], [587.1, 0, -597.4]] } ],
  "intersections": [ { "id": "ix_0_0", "position": [-510.2, 0, -597.4] } ] }
```

- `kind` as a road class: `boulevard` (50 km/h, arterial, rank 5), `avenue`
  (40, arterial, 4), `street` (40, 3), `side_street` (30, 2), `alley` (20, no
  cars). `speed_kmh`, `rank`, `arterial` on the road override the class.
- `carriageway_width` wider than the lanes becomes a median: lanes hug the
  kerbs (Tokyo avenues: 2 + 2 lanes of 3.16 m in 15.8 m).
- Roads only need to cross; shared vertices are inserted (`auto_intersect`).
- No `signals` list: every entry of `intersections` gets signals (set
  `"signals": false` on an entry to leave it give-way). Two-arm corners stay
  unsignalised.
- One footpath width per graph: the mean of the `footpath_width` values.

**(b) Native schema `ebike-road-hints` v1** (hand-authored or traced):

```json
{ "format": "ebike-road-hints", "version": 1,
  "scale": 1.0, "origin": [0, 0, 0], "yaw_deg": 0, "scale_widths": false,
  "auto_intersect": true, "snap": 1.0, "footpath_width": 2.4, "signal_snap": 8.0,
  "defaults": { "kind": "road", "lane_width": 3.2, "speed_kmh": 40, "sidewalks": "both" },
  "roads": [
    { "points": [[-60, 0], [0, 0], [60, 0]], "lanes_fwd": 2, "lanes_back": 2, "arterial": true, "speed_kmh": 50 },
    { "points": [[0, -50], [0, 50]] },
    { "points": [[30, 0], [30, 40]], "oneway": true, "sidewalks": "left" },
    { "points": [[-30, 3, 0], [-30, 3, 30]], "kind": "footpath", "width": 1.5 }
  ],
  "signals": [[0, 0]] }
```

| key | meaning | default |
|---|---|---|
| `points` | `[x, z]` or `[x, y, z]`, in travel direction of `lanes_fwd` | required, >= 2 |
| `kind` | `road`, `laneway`, `footpath`, `steps`, `trail`, `crossing` | `road` |
| `lanes_fwd`, `lanes_back` | lanes along / against the polyline | 1, = `lanes_fwd` |
| `oneway` | no opposite lanes | false |
| `lane_width` / `width` | metres per lane / total (paths: path width) | 3.2 / 2.0 |
| `median` | unused width between the directions | 0 |
| `speed_kmh` | limit | 40 (paths 5) |
| `arterial`, `rank` | priority class (higher rank wins at junctions) | false, 2 (arterial 4) |
| `sidewalks` | `both`, `left`, `right`, `none` | `both` for roads |
| `surface` | `ebike::Surface` id | 0 (paths 3) |
| `car` | cars allowed (lanes narrower than 2.3 m never are) | true for `road` |
| `roundabout` | closed one-way ring, drawn **clockwise** (seen from above, +Z south) | false |
| `bridge`, `tunnel` | flags | false |
| top level `scale`, `origin`, `yaw_deg` | hint -> world transform, applied before `xform` | identity |
| top level `scale_widths` | widths are in hint units too | false |
| top level `signals` | positions snapped to the nearest road vertex within `signal_snap` | none |

Bad roads are skipped and listed in `graph.meta.errors`.

### `RoadGraphOsm`: chunk JSON (Sydney, Oran Park)

`RoadGraphOsm.load_dir(dir, sidewalks_for := [])` reads every `chunk_*.json`
(schema of `docs/ASSETS.md`). Used fields: roads `id, piece, class, points,
nodes, lanes{forward, backward, lane_width_m}, width_m, oneway, maxspeed_kmh,
surface, bridge, tunnel, roundabout | junction == "roundabout", laneway,
access, car_passable`; paths `class, points, nodes, width_m, surface, steps,
foot, bridge, tunnel`; signals from `intersections[].signals` and `points[]`
of kind `traffic_signals` (a signal vertex on an approach within 40 m moves to
its junction).

- Stitching: vertices with an OSM node id are shared by id, cut points
  (id 0) by position (1 cm); duplicate `id:piece` records are dropped.
- Two-way roads mapped with one shared lane become one lane each way (width
  from `width_m`, at least 1.7 m); carriageways under 2.6 m, `laneway`,
  `access` no / private: no cars. `service` roads are `KIND_LANEWAY` with cars.
- Rank from class (motorway 7 ... residential 2, service 1); arterial =
  motorway, trunk, primary, secondary.
- Speed limits are taken as tagged (`maxspeed_kmh`, default 50): 50 km/h
  residential, 60-80 arterials, 40 km/h school zones where the data says so
  (time-of-day school zones are not modelled).
- Paths: `steps` -> `KIND_STEPS`, tracks / unpaved paths -> `KIND_TRAIL`, the
  rest footpaths; a path vertex shared with a road becomes a crossing piece
  (unsignalised unless the junction is signalised). Footpaths along roads are
  generated only for the classes named in `sidewalks_for` (suburbs map their
  footways).
- Oran Park also ships a combined `road_graph.json` / `.bin`. It is **not**
  used: the chunk files contain everything and one loader serves both maps.

### `RoadGraphFromCollision`: last resort

`trace_mesh(road_mesh, xform, cover_meshes)` or `trace(triangles)` returns a
native hints dictionary: rasterise upward-facing triangles (0.5 m cells),
subtract `cover` surfaces lying on top (footpath / grass meshes, needed when
the asphalt is one slab under the whole map), distance transform, Zhang-Suen
thinning, spur pruning, polyline tracing and simplification, width -> lanes.
`debug_image()` draws mask, skeleton and result.

Honest quality: on clean strips the centre-lines are within one cell and
widths within 0.5 m (test: 14 m avenue -> 4 lanes, 7 m street -> 2, 3 m alley
-> no cars). On the real Tokyo collision mesh (0.25 m cells, 1.8 s) it found
the boulevard, the avenue, the ring and the side street with believable
widths, but: junction centres drift by up to a road width, wide roads fray
into short diagonal stubs at junction mouths, the planted medians turn the
boulevard into two loops, lane counts are only width / 3.2 m, and one-way
direction, turn bans and signals cannot be recovered. Use it to draft a hints
file and correct that by hand; do not ship its output unreviewed.

### `RoadGraphGrid`: procedural test city

6 x 6 blocks of 120 m: two-lane arterials every third street (16.7 m/s),
local streets (11.1 m/s), one-way streets, laneways without cars, footpaths on
both sides, crossings, a staircase, a park with a trail, five signalised
junctions, a single-lane and a two-lane roundabout. 300 car lanes, 416
connectors, 55 junctions; built in ~55 ms. `building_rects` / `add_occluders`
give line-of-sight blockers.

### Validation on real data (`traffic_graph_test.gd`)

| | Tokyo (hints) | Sydney CBD sample (4 chunks) | Oran Park (256 chunks, 16 x 16 km) |
|---|---|---|---|
| input | 17 roads, 63 intersections | 1454 roads, 4426 paths | 12705 roads, 9461 paths |
| nodes / edges | 1657 / 2614 | 15236 / 26741 | 97507 / 149246 |
| car lanes / connectors | 684 / 1026 | 4816 / 3301 | 42564 / 52780 |
| car lane-km, average lane | 94.9, 139 m | 135.9, 28 m (1916 under 8 m) | 2764, 65 m (8991 under 8 m) |
| junctions / signalised | 66 / 59 | 656 / 82 | 10047 / 115 |
| roundabout ring lanes | 0 | 33 | 1751 |
| largest SCC, share of car lanes | 100 % | 82.8 % (68 % by length) | 97.3 % (95.7 % by length) |
| sink lanes / dead-end U-turns | 0 / 0 | 55 / 216 | 50 / 2311 |
| parse + build | 0.11-0.18 s | 0.8-2.1 s | 6-10 s |
| cache size, load | 365 KiB, 48 ms | 3.3 MiB, 0.12-0.35 s | 22.4 MiB, 0.76-1.0 s |
| memory | - | +42 MiB while building | 50 MiB loaded from cache (+250 MiB while building) |

Timing ranges are from runs while other jobs used the machine. The CBD
sample is a 2 x 2 km cut-out: one-way streets and motorway ramps leave it,
which is what the 17 % outside the main network are; spawning is restricted to
`EF_MAIN_NET`.

## 4. Behaviour (`TrafficCarAgent`)

One class, four parameter sets: car (4.5 m), van (5.4 m), bus (11.5 m) and an
emergency variant used by tests. State lives in a shared structure-of-arrays
registry (`TrafficShared`): per-lane sorted linked lists, per-connector
reservations, per-junction counters. No scene tree, no per-tick allocation.

- **Lane following**: position is arc length on the lane plus a lateral
  offset; heading from front and rear sample points (long vehicles cut
  corners like a rigid body); pitch from the lane profile.
- **Car following**: IDM with the leader on the lane or on the planned path
  ahead, including vehicles on diverging branches until their tail has left,
  lane-change shadows and vehicles pulled over.
- **Speed**: limit x personal factor (0.9-1.08; vans 0.95, buses 0.85),
  curve speed from 2.2 m/s² lateral acceleration, braking early for slower
  lanes ahead.
- **Junctions**: a vehicle reserves its connector (and the following ones when
  the lane behind is too short to stand on) before entering; it needs every
  conflicting connector free, room on the exit lane (no blocking the box) and,
  when giving way, a time gap to every priority vehicle. Only the head of a
  queue reserves; followers pass with a committed leader. Vehicles over 8 m
  need the junction empty and nobody joins them.
- **Signals**: red = no reservation; amber = stop if 3 m/s² is enough and the
  line cannot be crossed in time, otherwise go; a reservation is given back if
  the light changes while stopping is still easy. Red-light entries are
  counted at the moment the bumper crosses (test: 0).
- **Give way**: `REL_YIELD` conflicts need a gap of crossing time + 1.5 s
  (shrinking to 35 % after long waits). A vehicle refused for 25 s (long
  vehicles 4 s, roundabout entries 50 s) *claims* the junction: no new
  reservations by others until it has gone; the oldest claim wins across
  chained junctions.
- **Roundabouts**: clockwise; an entering vehicle reserves its way round to
  its exit and the exit must have room, so nobody ever stops on the ring;
  exits are indicated left; U-turns go round the ring.
- **Lane changes** (MOBIL-lite): mandatory ones for the planned turn, keep
  left when the left lane is free, overtake only for a clear gain; safe gap to
  the new follower; 5 s cooldown.
- **Routes**: weighted random turns (arterials 3, streets 1, laneways 0.08,
  off-network 0.03, U-turns only at dead ends), 15 % of decisions pick an A*
  destination; beyond 650 m from the home chunk centre turns lead back.
- **Riders and other agents**: anything inside the swept corridor within
  24 m + 3.5 s is braked for: players (with velocity prediction), police and
  pedestrians. Pedestrian state nibble (`state & 0x0F`): 3 = CROSS widens the
  corridor by 0.9 m and predicts 2.5 s ahead (stops for someone about to step
  off the kerb); 12 = KNOCKED is a lying obstacle; 15 = ABSENT is ignored.
  A rider cutting in with less than 1.4 s to collision gets the horn
  (`NF_HORN`), up to 8.5 m/s² braking and a swerve inside the lane.
- **Sirens**: within 75 m vehicles pull 0.7 m to the kerb and slow or stop
  (`state == 2`), do not enter junctions, and the siren vehicle passes at
  1.6 m lateral offset and may run reds.
- **Flags / state**: `NF_BRAKE`, `NF_INDICATOR_L/R` (turns, lane changes,
  roundabout exits), `NF_LIGHTS` (before 06:12, after 18:18, or wet),
  `NF_HORN`, `NF_TELEPORT` (after a re-placement). `state`: 0 drive, 1 wait,
  2 yielding to a siren, 3 lane change, 255 dormant.
- **Lifecycle**: `_spawn` draws everything from the host's
  `(world_seed, chunk, slot)` rng: identical populations on server and
  worker. `_hibernate` leaves the lane registry and drops reservations;
  `_wake(asleep_s)` advances along a random route by 45 % of the limit x time
  (max 180 s) and settles on a free lane. A vehicle standing for 180 s is
  re-placed (never happened in the tests).
- **LOD** (`set_lod`, or automatic from the nearest player): 0 = every tick
  (< 130 m), 1 = every 4th (< 380 m), 2 = every 8th, with the accumulated dt.

## 5. Tuning (`TrafficTuning`, via `traffic.tuning`)

| name | default | effect |
|---|---|---|
| `density` | 1.0 | multiplier on the share of driving slots |
| `night_density`, `midday_density` | 0.3, 0.75 | share at 03:00 / 13:00 relative to rush hour |
| `weight_arterial / _street / _laneway` | 3 / 1 / 0.08 | spawn and turn attraction |
| `tether_m` | 650 | distance from home before steering back |
| `goal_route_chance` | 0.15 | A* trips instead of random turns |
| `min_gap`, `stop_line_gap`, `stop_line_stagger` | 2.0, 0.7, 2.0 m | standstill gaps; the lane beside the centre line stops 2 m further back (bus sweep) |
| `lateral_accel` | 2.2 m/s² | curve speed |
| `comfort_stop_decel`, `emergency_decel` | 3.0, 8.5 m/s² | amber decision, hard braking |
| `gap_time` | 1.5 s | safety margin when giving way |
| `yield_reserve_dist` | 14 m | where give-way decisions are made |
| `claim_after_s`, `roundabout_claim_after_s` | 25, 50 s | anti-starvation claims |
| `stuck_respawn_s` | 180 s | safety valve (0 = off) |
| `lane_change_cooldown / _gain / _safe_decel`, `lateral_speed` | 5 s, 0.35 m/s², 3 m/s², 1.2 m/s | lane changes |
| `obstacle_range`, `obstacle_time` | 24 m, 3.5 s | look-ahead for riders and pedestrians |
| `siren_range`, `siren_hold_s`, `yield_offset` | 75 m, 2 s, 0.7 m | siren reaction |
| `horn_ttc` | 1.4 s | horn threshold |
| `lod1_dist`, `lod2_dist`, `lod1_period`, `lod2_period` | 130 m, 380 m, 4, 8 | LOD |

Per-variant parameters (`p_len, p_width, p_acc, p_brake, p_headway,
p_vfactor`) are in `TrafficCarAgent.set_variant`. Signal timing:
`ctx.signals.green_s / amber_s / all_red_s / ped_clearance_s`.

## 6. Test results

`traffic_graph_test.gd`: 72 passed. `traffic_sim_test.gd`: 46 passed.
`traffic_host_test.gd`: 17 passed. Highlights of the simulation test:

| case | result |
|---|---|
| grid city, 200 vehicles, 10 simulated minutes | 0 overlaps, 0 red-light entries of 5774 junction entries, 0 stuck, >= 490 entries every minute, >= 56 % moving, longest standstill 85 s |
| Tokyo (real hints), 200 vehicles, 5 min (10 min run by hand) | 0 overlaps, 0 red, 0 stuck, 400-455 entries / minute, >= 64 % moving |
| Oran Park town centre (real data), 200 vehicles, 5 min | 0 overlaps, 0 red, 0 respawns, > 1000 entries / minute, 96 % moving |
| determinism | same seed -> identical state hash after 90 s; two `NpcWorld` hosts bit-identical after 60 s |
| lane keeping (LOD 0) | body centre 0.04 m off the lane centre-line at worst |
| give way at a T-junction | 17 side-street entries in 4 min, 84 s waited, priority traffic never braked hard |
| saturated roundabout, 1 and 2 lanes | no deadlock, no stop on the ring, every exit indicated; 13-25 vehicles / minute |
| siren | 99 s with siren vs 184 s without over 1.1 km behind a 20 km/h platoon; 17 vehicles pulled over |
| rider standing in the lane | car stops 2.4 m short, bus behind stops too, drives on when clear |
| rider appearing 17 m ahead at 47 km/h | horn, 8.5 m/s², stops 2.3 m short |
| pedestrians | stops for CROSS (in lane and stepping in), ignores ABSENT, treats KNOCKED as obstacle, ignores walkers on the footpath |
| hibernate / wake | registry emptied; all vehicles back on valid lanes, no overlap |
| culs-de-sac | U-turns, nobody stranded |

### Performance

Ryzen 7 7735HS, GDScript, one thread, 200 vehicles on the grid city at 30 Hz
(best of several runs; other jobs on the machine cost up to 50 %):

| LOD | µs per agent per tick | vehicles in a 0.5 ms tick budget |
|---|---|---|
| 0 (full, every tick) | 20 | 24 |
| 1 (every 4th tick) | 6.9 | 72 |
| 2 (every 8th tick) | 4.0 | 123 |

A typical mix around one player (about 10 at LOD 0, 30 at LOD 1, the rest at
LOD 2, 108 slots) costs about 0.7 ms per tick; the host test measured 0.35 ms
per world tick for 60 slots without a player. **Raspberry Pi 5: estimate, not
measured** - assuming GDScript runs 2.5-3x slower there: ~57 µs at LOD 0,
~11 µs at LOD 2, i.e. roughly 8 full-LOD or 43 far vehicles per 0.5 ms. On a
Pi, use `lod1_dist` 80 / `lod2_dist` 250 or run NPCs at 20 Hz.

## 7. Known limitations

- Vehicles are tied to their **home chunk's** slot: a car that has driven into
  a neighbouring chunk hibernates when its home chunk does (it can vanish in
  view at the edge of the bubble; the 650 m tether keeps this rare).
- Roundabout capacity is conservative (whole-path reservation): about
  800-1500 vehicles / hour under saturation; one starved arm can wait up to
  ~50 s before its claim.
- Junction logic is reservation based: no creeping into the junction for
  filter turns, no zip merging; unprotected right turns wait for real gaps.
- Signals are fixed-time, two groups per junction (by approach axis), no turn
  arrows, no coordination; signals of OSM data only exist where tagged.
- No overtaking through the oncoming lane (only siren vehicles leave their
  lane), no parking, no bus stops, no driveways, no reversing.
- Dead ends use a U-turn connector on the spot (3-point turns are not
  animated); vehicles longer than the turning space sweep outside the kerb.
- OSM path crossings are unsignalised unless they sit on a signalised
  junction; mid-block signalised crossings are treated as zebras for cars
  (cars stop for people in CROSS state).
- Real data: sharp-cornered stubs of a few metres exist (0.02 % of lane
  relations project ambiguously); 2-3 % of Oran Park lanes are outside the
  main network (map border) and unused.
- Height: lanes follow the loader's y; `height_at` is the nearest lane's y,
  not terrain.
- Time-of-day school zones, weather-dependent speeds and lane-level turn
  restrictions from OSM relations are not modelled.
- Debugging: `TrafficSimHarness.snapshot(path, rect, px_per_m)` and
  `TrafficDebugImage` write a top-down PNG of lanes and vehicles headlessly;
  there is no interactive debug scene.
