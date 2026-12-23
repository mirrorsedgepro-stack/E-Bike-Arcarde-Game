# Integration: the living world

How the separately built pieces (NPC host and LAN multiplayer, road graph and
traffic, pedestrians, police and heat, maps, vehicle models) are wired into
one game. The module documents stay the reference for their own internals:
`TRAFFIC.md`, `PEDESTRIANS.md`, `POLICE.md`, `NETWORK.md`, `USER_MODELS.md`.

## 1. What runs where

```
                         SimMapData  (lane graph, building footprints, safehouses, SimConfig)
                              |
                         WorldSim  (game/sim/world_sim.gd, RefCounted, no nodes)
                              |  WorldContext (players, agent hash, signals, line of sight, events)
        +---------------------+---------------------+
   TrafficDirector       PedDirector          PoliceDirector + HeatSystem
        |                     |                     |
        +---------- NpcWorld (32 ids per 1 km chunk, 19-byte records) ----------+
                              |
       offline                |                     LAN
   WorldSimHost (Node)        |               ServerCore (dedicated server)
   SimLoopback  --------------+----------->   MSG_NPC_BATCH / MSG_HEAT over ENet
        |                                           |
        +---------------> NpcPresenter <------------+   NetClient
                          NetWorldView -> NpcProxy -> NpcVisual   (vehicles, police, helicopter)
                                       -> PedCrowdRenderer        (pedestrians, MultiMesh)
                                       -> collider pool + contacts (bike <-> NPC)
   HeatSystem (offline) / MSG_HEAT (LAN) -> PursuitClient -> HeatHud
   graph + clock -> SignalHeads (traffic lights)
```

* `WorldSim` is the same object in single player and on the server. Offline
  `WorldSimHost` owns it (`setup(data)` creates the `NpcWorld` and
  `PursuitState`); the server passes its own (`setup(data, seed, npc_world,
  pursuit)`) and calls `pre_tick()` right before `npc_world.tick()`.
* There is ONE presentation path. Offline, `SimLoopback` emits the records of
  the in-process `NpcWorld` with the signals `NetClient` has, so
  `NetWorldView` cannot tell the difference: same quantisation, same jitter
  buffer, same interpolation, same visuals.
* `LivingWorld` (`game/sim/present/living_world.gd`) is the glue node
  `MapGameplay` adds on maps with sim data. It owns the host, the presenter,
  the pursuit client, the HUD, the signal heads, the safehouse markers, the
  net client and the LAN browser.

Folders: `game/sim/` is headless (server pack keeps it); `game/sim/present/`
needs the scene tree (server pack removes it).

## 2. Tick order

Offline, per physics frame (120 Hz) `WorldSimHost._physics_process`
(physics priority 10, i.e. after the bike) accumulates time and runs at most
two 30 Hz sim ticks:

1. `_feed_player()`: bike position / velocity + state (below) -> `sim.set_player`
2. `sim.tick(1/30, now_ms)`:
   1. every 0.2 s: active chunks = union of the riders' 3 x 3 chunk bubbles,
      minus chunks without a single lane
   2. `pre_tick`: `traffic.pre_tick`, context clocks, `ctx.sync_agents`,
      `on_footpath` from the graph, (server) contact detection,
      player-centred population, `police.tick` (heat, coordinators, units'
      decisions)
   3. `NpcWorld.tick`: every awake agent `_tick` + `encode` (idle slots - dormant
      traffic, pedestrians indoors - only every 8th tick)
3. `loopback.publish(world, now_ms)`: records due this tick -> `npc_snapshot`,
   ids that left -> `entities_left`

Per rendered frame: `WorldSimHost._process` advances the presentation clock
(sim time + accumulator + physics interpolation fraction); `NetWorldView`
interpolates every proxy at `clock - delay`; `NpcPresenter` culls, feeds the
crowd renderer; `NpcVisual.update_from_proxy` spins wheels and applies flags.
Colliders and contacts run in `NpcPresenter._physics_process`.

On the server the same `pre_tick` runs inside `ServerCore.tick` at `npc_hz`,
fed from the players' last snapshots.

Player state handed to the sim (`WorldSim.set_player(id, pos, vel, state)`):

| key | offline source | server source |
|---|---|---|
| `speed` | bike `linear_velocity` | snapshot velocity |
| `wheelie` | telemetry: rear grounded, front not, > 3 m/s | flags `BF_REAR_GROUNDED` without `BF_FRONT_GROUNDED`, > 3 m/s |
| `airborne` | telemetry | `BF_AIRBORNE` |
| `crashed` | telemetry (rising edge also sends a `crash` event) | `BF_CRASHED` / `BF_RAGDOLL` (same) |
| `stunting` | `StuntScorer.detector.is_busy()` | not available (`MSG_COMBO_BANKED` sends a `stunt` event instead) |
| `bike_tier` | garage catalog tier of the active bike | not sent (gap) |
| `covered` | upward ray on the world layer, 4 Hz | not available (gap: helicopter cannot lose a rider under cover) |
| `in_venue` | true while busted / just released | not set |
| `on_footpath` | written by `WorldSim` from the nearest lane kind | same |

Events (`WorldSim.report_event(kind, player, pos, data)`): `collision`
(`with`, `impact`, `npc_id`), `crash`, `near_miss`, `stunt`. Offline they come
from `NpcPresenter` (what the player actually touched) and the scorer; on the
server `WorldSim._detect_contacts` (`SimConfig.detect_contacts`) derives
collisions and near misses from positions. Red lights and footpath riding are
detected by `HeatSystem` itself.

## 3. Physics layers

| layer | value | who is on it | who collides with it |
|---|---|---|---|
| 1 world | 1 | map collision (`MapSession.LAYER_WORLD`) | bike body, wheel / ground rays (`ground_mask`), rider ragdoll |
| 2 bike | 2 | player bike body (`collision_layer`) | - |
| 3 NPC | 4 | pooled `AnimatableBody3D` of `NpcPresenter` (`LAYER_NPC`): boxes for the 12 nearest vehicles within 28 m, capsules for the 8 nearest pedestrians within 9 m | bike BODY only: `LivingWorld` adds 4 to `bike.collision_mask` |

`bike.ground_mask` stays 1: wheels, suspension rays and the native crash
probes never see an NPC, so a car roof is not ground and brushing a car does
not count as a ground impact. Consequence: the native core never crashes the
bike on an NPC hit. `LivingWorld` does it instead: a contact with a closing
speed of 5 m/s (vehicle) or 7 m/s (pedestrian) or more calls
`RiderRig.bail(&"collision")`, forfeits the combo and reports `crash`.
The NPC colliders have mask 0 (kinematic, they push the bike, nothing pushes
them). A collider is moved to its place one step before it becomes solid.

## 4. Per-map configuration (MapDef)

| field | meaning |
|---|---|
| `road_hints_path` | road hints JSON (world metres) -> `RoadGraphHints`, cached in `user://cache/<id>_<hash>_v<n>.rgc` |
| `sim_builder` | script with `static func build_sim_data(def) -> SimMapData` (Tokyo: `maps/tokyo/tokyo_sim_data.gd`: hints + building footprints from `solid_boxes` + three courtyard safehouses) |
| `sim` | `SimConfig` as a Dictionary: `cars`, `vans`, `buses`, `pedestrians`, `police` (split of the 32 ids per chunk), `global_cap`, `traffic_density`, `traffic_midday_density`, `traffic_night_density`, `ped_density`, `police_difficulty`, `police_ambient`, `traffic_focus_m`, `ped_focus_m`, optional `seed` |
| `safehouses` | extra `Vector4(x, y, z, radius)` |

Tokyo: 14 cars + 3 vans + 1 bus, 10 pedestrians, 4 police ids per chunk
(`SimConfig.busy_city()`); the map touches four chunks, so 72 vehicles and 40
pedestrians in total. Because that is thin for a 1.1 x 1.2 km grid,
`traffic_focus_m = 420` and `ped_focus_m = 200` keep the population around
the riders: an NPC further than that from every rider is moved to a lane in
the ring just outside drawing range (both ends out of sight, ids unchanged).

A map id `grid` (or a server `map=grid`) gives the procedural test city.

## 5. Run it

Offline:

```
godot --path game res://maps/map_launcher.tscn -- --map=tokyo [--env=dusk|night] [--no-sim] [--sim-log]
```

F3 (pad: hold R3 + Back): debug overlay - NPCs awake by type, sim tick cost,
heat state, chunk. F2 (pad: hold R3 + Start): LAN browser. H (pad: hold
R3 + Y): Realistic / Arcade handling.

LAN:

```
# once, on the machine that has the map files: write the sim bundle (374 kB + 33 kB for Tokyo)
godot --headless --path game -s res://sim/export_sim_bundle.gd -- --map=tokyo
# server (from the project, or from the pack built by deploy/deploy.sh)
# (lobby: the first player picks the map; add --map-select=fixed to pin it)
godot --headless --path game res://server/server_main.tscn -- --map=tokyo
# client: F2 in the game, or straight from the command line
godot --path game res://maps/map_launcher.tscn -- --map=tokyo --join=192.168.x.y[:port]
```

Server keys (`server.cfg`, `EBIKE_MAP`, `--map=`): `map` ("" = demo cars,
`grid`, or a map id) and `sim_bundle` (explicit path to
`<map>.simmap.json`; default `res://assets/sim/`, then `user://sim/`). The
bundle is derived from the user-supplied scene, so it lives in the git-ignored
`game/assets/sim/`; `deploy/deploy.sh` copies `game/` into the pack source, and
the server presets include `*.json` and `*.rgc`, so the bundle is in the pack
whenever it exists. Without it the server logs `sim_unavailable` and runs the
demo cars.

### 5.1 Map selection

`map_select=first_player` (the default): the server starts in a lobby with no
map; `map` is only the entry highlighted in the picker. `map_select=fixed`:
`map` is loaded at boot, as before. `lobby_grace_s` (default 60): how long an
empty server keeps its map before it returns to the lobby.

What the player sees after F2 -> Join (or `--join=`):

1. First on the server: **CHOOSE THE MAP** - the maps the server can run;
   the ones not installed on this machine are greyed with "not installed"
   (the server-only `grid` city always is). D-pad / stick / arrows move,
   A / Enter chooses, B / Esc leaves the server (the next player then picks).
2. Not first, map not chosen yet: "Waiting for <name> to choose the map...".
3. The server's map is not the one loaded: "Loading <map>...", the game
   reloads on that map through `MapSwitch` (-> `map_launcher.tscn`) and
   re-joins by itself. Not installed: "This server runs the map '<id>', which
   is not installed on this machine." and the client disconnects.
4. **HANDLING** - Realistic or Arcade, one line each, the saved choice
   preselected. B / Esc keeps the saved one.

Logic: `net/join_flow.gd` (no nodes); screens: `ui/choice_menu.gd`; glue:
`LivingWorld._advance_join()`. Headless clients and `--no-join-ui` skip the
screens: a picker takes its current map (else the server default), the saved
handling mode is kept.

### 5.2 Handling modes

`settings/handling_mode.gd` holds both presets (the native `AssistSpec`
knobs); `settings/handling_control.gd` (one per gameplay scene, group
`handling_control`) applies the saved mode whenever a bike is built or refit
and on change, without resetting the bike (`set_spec({"assist": ...})` is a
partial merge).

| knob | Realistic | Arcade |
|---|---|---|
| `balance` | 1.0 | 1.6 |
| `low_speed_stability` | 1.0 | 2.0 |
| `max_lean_deg` | 52 | 42 |
| `grip_lean_margin` | 0.84 | 0.72 |
| `wheelie_assist` | 0 | 1.0 |
| `wheelie_control` (new) | 0 | 1.0 |
| `air_control` | 1.0 | 1.8 |
| `air_stability` (new) | 0 | 1.0 |

`wheelie_control`: the throttle is trimmed as the front wheel unloads unless
the rider leans back, and leaning back moves the wheelie limiter's hold point
forward of the balance point. `air_stability`: with both wheels off the
ground and the sticks centred, the bike is levelled to its flight path and
upright. Both are 0 by default, so Realistic is the behaviour from before.

Change it: the join screen, H (pad: hold R3 + Y) while riding, or H / Y in
the garage menu. Saved in `user://save.json`, section `settings`, key
`handling`. The HUD shows `[Realistic]` / `[Arcade]` after the bike name.
Works offline. Online the mode travels in HELLO / PLAYER_MODE and shows as
R / A on the scoreboard and in the F3 overlay's rider line (there are no
name tags over remote bikes). `StuntScorer.handling_mode` (&"realistic" /
&"arcade") is kept current for the scoring rules; this layer does no scoring
maths. Venue records and medals are per mode: Realistic keeps the existing
`times` keys (so existing saves are Realistic records), Arcade uses
`<venue>/<layout>/t<tier>/arcade`; server lap boards likewise
(`lap:<n>` / `lap:<n>:arcade`).

### 5.3 Scoreboard

`ui/scoreboard_hud.gd` (view) + `ui/scoreboard_model.gd` (logic): top-right
panel under the cash readout: rank, name, R / A, best single banked combo of
the current map session, best first, the local row highlighted; at most 8
rows (top 7 + the local row when it is further down). It occupies y 112-340
px: under the frame-time readout, above the stunt HUD's right-hand block
(`StuntHud.BLOCK_TOP`); the F3 sim overlay was moved to its left. Online the rows are the
server's (`SCOREBOARD`); offline it is the local row plus "PB", the all-time
best on this map (`save.json` section `scores`, one number per map id). The
value is what `StuntScorer.combo_banked` reports. It redraws only when the
data changes.

When the client is online the local `WorldSim` is stopped; NPCs, heat and
outcomes come from the server, the local player still collides with what it
sees. On disconnect the local sim starts again (fresh world).

## 6. Protocol 2

* `WELCOME` ends with `map_id` (str8) and the map block (state, picker,
  default map, map list). `HELLO` and roster entries end with the handling
  mode; `COMBO_BANKED` adds duration and mode. New: `MAP_SELECT`,
  `MAP_CHANGED`, `PLAYER_MODE`, `SCOREBOARD`; the beacon adds the map id and
  a lobby flag. Version 2 was extended in place (it was never deployed), so
  a server and client must come from the same build.
* `HEAT` carries the receiver-independent group fields as before, then the
  player's own view: `status`, `peak_heat`, `unseen_s`, `evade_total_s`,
  `last_seen`, `stake`, `fine`, a one-shot `outcome` (escaped / busted /
  cleared) with `cash` and `mult`. Sent on change to everyone and at 2 Hz to
  the wanted player. Layout: `net_messages.gd`, `NETWORK.md`.
* `PROTOCOL_VERSION` 1 -> 2: old clients are refused at the handshake.
* NPC records are unchanged. Idle slots (traffic state 255, pedestrian state
  nibble 15) are sent once when they go idle and never keyframed; the client
  drops their proxies.

## 7. Tests

| test | what |
|---|---|
| `tests/sim_world_test.gd` | WorldSim headless on the grid city and Tokyo: slot split, population, police reaction, tick cost, determinism, bundle round trip, left-hand traffic |
| `tests/sim_net_test.gd` | ServerCore with `map=grid`, two players on a mock transport: NPC types, idle slots, HEAT view, busted / cleared outcomes, demo fallback |
| `tests/net_lobby_test.gd`, `tests/net_lobby_loopback.sh` | map selection, modes and scoreboard on the server: mock transport, and real sockets with four clients on Tokyo |
| `tests/join_ui_test.tscn` | join-flow decisions, map / mode picker with keyboard and pad events, scoreboard sorting / truncation / PB, per-mode venue records |
| `tests/handling_ride_test.tscn` (`--fixed-fps 120`) | Realistic vs Arcade with digital (keyboard-like) inputs: launch, kicker, slalom, wheelie; switching mid-ride does not move the bike; the mode survives a garage refit |
| `tests/join_ui_shots.sh` | rendered, not pass/fail on looks: real server + game, pad-driven through both pickers, screenshots into `build/integration_shots/` |
| `tests/sim_tokyo_play_test.tscn` (`--fixed-fps 120`) | the real Tokyo map with bike physics: lane heights against collision, an 80 s ride, head-on into a car, wheelie in front of a patrol car, HUD, safehouse escape, bust and reset |
| `tests/sim_tokyo_shots.tscn` | rendered, not a pass/fail test: screenshots and frame times (needs a display; `-- --out=DIR [--env=dusk] [--pursuit] [--no-sim]`) |

## 8. Measured (Radeon 680M, 1920 x 1080, vsync off, rider parked at the spawn)

| scene | avg | p95 | p99 | draw calls |
|---|---|---|---|---|
| Tokyo midday, `--no-sim` | 4.5 ms | 5.6 ms | 5.8 ms | 617 |
| Tokyo midday, living | 5.8 ms | 9.3 ms | 10.4 ms | 631 |
| Tokyo dusk, `--no-sim` | 6.6 ms | 12.8 ms | 13.9 ms | 794 |
| Tokyo dusk, living | 6.1 - 9.8 ms | 9.5 - 15.6 ms | 10.4 - 16.7 ms | 821 |
| Tokyo dusk, 3-star pursuit | 9.1 - 10.7 ms | 15.6 - 16.6 ms | 17.1 - 17.5 ms | 881 |

(Ranges: repeated runs while other jobs used the machine.) The frames that
carry a sim tick are the p95: the tick costs 0.8 - 1.1 ms in the headless
test with the CPU at full clock, but 1.6 - 3.8 ms inside the rendered game
(the CPU idles between frames under the `powersave` governor and shares its
power budget with the GPU). Moving `WorldSim.tick` to a worker thread is the
obvious next step; it is node-free, but its signals (heat, events) would have
to be queued to the main thread first.

## 9. Known gaps

* **No native crash on NPC impact.** `EBikeBody3D` has no script entry to
  force a crash; `RiderRig.bail()` throws the rider but the bike keeps
  rolling as if ridden. Proposed native method:
  `force_crash(reason: int)` setting the crashed state exactly like the
  ground-impact path, plus letting the body probes take a second mask.
* **Chase camera error spam** (not part of this work, `camera/chase_camera.gd`
  line 58): `Vector3.slerp` of two almost parallel headings logs "axis must
  be normalized" every frame while the bike stands on a street that is not
  exactly along -Z. Fix: fall back to `lerp().normalized()` when
  `_heading.dot(want) > 0.9999`.
* **Server-side rider state is partial**: no `stunting`, `bike_tier`,
  `covered`, `in_venue` (see the table in section 2).
* **Agent-worker NPC mode** (`npc_mode=agent`) still runs the demo
  population; WorldSim is in-process only.
* **Population is budget-bound**: 32 ids per 1 km chunk. The focus rings help
  but a second rider far away shares the same cars.
* **Pedestrian colliders** are capsules that follow the proxy; a pedestrian
  the sim has already knocked down is ridden over.
* **Painted arrows on the centre Tokyo tile are right-hand**; traffic drives
  on the left as the hints say. Nothing was changed.
* **Signals** are placeholders (pole + three lamps on the near-side kerb of
  each approach), no pedestrian heads.
