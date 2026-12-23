# Phase 3 contracts (world, venues, traffic, pedestrians, police)

Shared interfaces between the Phase 3 work streams. Add freely; do not rename
or remove without updating every consumer. **Tokyo is the first playable map**
(user-supplied scene); Sydney follows on the same interfaces.

## Ownership

| Area | Paths |
|---|---|
| Road graph + traffic | `game/ai/road_graph*.gd`, `game/ai/traffic/`, `game/tests/traffic_*` |
| Pedestrians | `game/ai/pedestrians/`, `game/tests/ped_*` |
| Police + heat | `game/ai/police/`, `game/tests/police_*` |
| Venues (pump / race / MX) | `game/venues/`, `game/tests/venue_*` |
| Multiplayer host (done by its own stream) | `game/net/`, `game/server/` |
| Maps + user models (own stream) | `game/maps/`, `game/vehicles/`, `scripts/models/` |
| Lead only | `game/testbed/`, `game/project.godot`, `game/ui/hud.gd`, `game/bike/` |

## Simulation host (already implemented — read these, do not edit them)

All NPCs are **headless agents**: plain state, no nodes, no rendering.

- `game/server/npc_agent.gd` — `class_name NpcAgent`: subclass it, override
  `_spawn(world, rng)`, `_tick(dt, world)`, `_hibernate()`, `_wake(asleep_s)`,
  `_despawn()`; write the replicated fields (`gx gy gz yaw pitch roll speed
  steer flags state type`) in global metres.
- `game/server/npc_world.gd` — `NpcWorld`: pools agents per 1 km chunk,
  `register_type(type, factory, count)`, wakes only chunks inside a player's
  3×3 bubble, hibernates/despawns the rest.
- `game/net/net_protocol.gd` — NPC types `NPC_CAR, NPC_VAN, NPC_BUS,
  NPC_PEDESTRIAN, NPC_POLICE_CAR, NPC_POLICE_HWP, NPC_POLICE_BIKE,
  NPC_POLICE_HELI, NPC_ROADBLOCK`; flags `NF_LIGHTS, NF_SIREN, NF_BRAKE,
  NF_INDICATOR_L/R, NF_HORN, NF_SPOTLIGHT, NF_TELEPORT`. 19-byte record.
- `game/server/pursuit_state.gd` — shared heat (0–5) per player and pursuit
  groups: `report_offence`, `set_heat`, `assign_unit`, `report_sighting`,
  `pick_target`, signals `heat_changed`, `group_changed`, `group_closed`.
- `game/net/npc_proxy.gd` — client-side visual for a replicated NPC.

The same agents run on the dedicated server and in single-player (an
in-process world host). AI code must therefore never touch the scene tree,
physics server, rendering or input. World queries go through the interfaces
below.

## Road graph (`game/ai/road_graph.gd`, traffic stream delivers it FIRST)

```gdscript
class_name RoadGraph extends RefCounted
# Nodes: junctions / lane ends. Edges: directed LANES (one per lane per direction).
func node_count() -> int
func node_position(n: int) -> Vector3
func edge_count() -> int
func edge_from(e: int) -> int
func edge_to(e: int) -> int
func edge_length(e: int) -> float
func edge_kind(e: int) -> int          # KIND_ROAD, KIND_LANEWAY, KIND_FOOTPATH, KIND_STEPS, KIND_TRAIL, KIND_CROSSING
func edge_speed_limit(e: int) -> float # m/s
func edge_width(e: int) -> float
func edge_surface(e: int) -> int       # ebike::Surface id
func edge_flags(e: int) -> int         # EF_ONEWAY, EF_ARTERIAL, EF_BRIDGE, EF_TUNNEL, EF_CAR_OK, EF_PED_OK, EF_BIKE_ONLY
func edge_left_neighbour(e: int) -> int   # adjacent lane, same direction, or -1
func edge_right_neighbour(e: int) -> int
func edge_opposite(e: int) -> int         # oncoming lane of the same road, or -1
func out_edges(n: int) -> PackedInt32Array
func in_edges(n: int) -> PackedInt32Array
func sample(e: int, s: float) -> Vector3          # position at arc length s
func sample_dir(e: int, s: float) -> Vector3      # unit tangent
func nearest_edge(pos: Vector3, kind_mask: int, max_dist: float) -> Dictionary  # {edge, s, dist} or {}
func edges_in_chunk(chunk: int, kind_mask: int) -> PackedInt32Array
func find_path(from_edge: int, to_edge: int, kind_mask: int) -> PackedInt32Array   # A*
func signal_at(n: int) -> int          # signal controller id or -1
func height_at(pos: Vector3) -> float  # ground height for agents (from the graph, no physics)
```

Left-hand traffic: lanes keep to the LEFT of the road centre line.
Loaders (traffic stream): Sydney chunk JSON from `scripts/assets/build_map_data.py`
(see `docs/ASSETS.md`), Tokyo lane hints from the maps stream when available,
and a procedural grid city for tests. Car-inaccessible edges (laneways below
car width, steps, trails, footpaths) are exactly where the player escapes
patrol cars, so `edge_kind` / `EF_CAR_OK` must be accurate.

## World context for agents (`game/ai/world_context.gd`, traffic stream)

```gdscript
class_name WorldContext extends RefCounted
var graph: RoadGraph
var time_of_day := 12.0      # hours
var wetness := 0.0           # 0..1
func player_ids() -> PackedInt32Array
func player_position(id: int) -> Vector3
func player_velocity(id: int) -> Vector3
func player_state(id: int) -> Dictionary   # speed, wheelie, airborne, on_footpath, bike_tier, heat ... (filled by the host)
func agents_near(pos: Vector3, radius: float, type_mask: int) -> Array   # NpcAgent refs, via a spatial hash
func signal_state(controller: int, approach_edge: int) -> int            # SIG_GREEN / SIG_AMBER / SIG_RED
func line_of_sight(a: Vector3, b: Vector3) -> bool   # host-provided; default = graph/building-footprint test, no physics
func report_event(kind: StringName, pos: Vector3, data: Dictionary) -> void   # e.g. &"stunt", &"collision", &"siren"
```

`NpcWorld` exposes it to agents as `world.ctx` — the lead adds that property
at integration; until then agents take a `WorldContext` in a setter and tests
construct one directly.

## Heat system (`game/ai/police/heat_system.gd`)

Server/host-side rules that turn events into `PursuitState` calls:
speeding past a patrol unit, wheelies/stunts in view of police, unregistered
high-power dirt bike (tier 3–4) on CBD roads, collisions with traffic or
patrol cars. Heat 1–2 patrol sedans/SUVs (pace, box in); heat 3 highway
patrol interceptors, flanking, roadblocks on arterials; heat 4–5 trail bikes
(may use footpaths, steps, trails) + helicopter (tracks, spotlight, extends
line-of-sight). Cool-down when out of sight; safehouses end the pursuit;
escaping pays `escape_bonus(heat)` through the stunt scorer's
`add_unbanked_bonus(&"pursuit_escape", cash)` + `bank_now()`; being busted
(stopped and boxed in for N seconds) or crashing calls `forfeit(&"busted")`.
While heat > 0 the scorer's `banking_blocked = true`.

Client side: `game/vfx/police_lightbar.gd` and `game/vfx/heli_searchlight.gd`
already exist for the visuals.

## Venues (`game/venues/`)

Each venue is a self-contained builder: `build(parent: Node3D, origin: Transform3D) -> VenueInfo`
(colliders carry meta `surface`), with `spawn_points`, `timing_gates`
(ordered gates: start/finish + sectors), `bounds`, `road_graph_patch`
(optional). Timing: `VenueTimer` node reports laps/sectors, persists bests in
`SaveGame` section `"times"`, pays time-trial cash through the stunt scorer's
`add_unbanked_bonus(&"time_trial", cash)`.
