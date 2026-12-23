# Pedestrians

Headless pedestrian agents (`game/ai/pedestrians/`), their crowd renderer and
how to wire both in. Contracts consumed: `docs/PHASE3_CONTRACTS.md` (road
graph, world context), `game/server/npc_agent.gd`, `game/net/net_protocol.gd`.

| File | Role |
|---|---|
| `ped_agent.gd` | `PedAgent extends NpcAgent`: the AI. Plain numbers only, no nodes |
| `ped_director.gd` | `PedDirector`: context, tuning, zones, player snapshot, crowd events, registration |
| `ped_state.gd` | `PedState`: behaviour states and the state-byte layout |
| `ped_params.gd` | `PedParams`: tuning set + presets `street()`, `beach()`, `park()`, `spectator()` |
| `ped_zone.gd`, `spectator_zone.gd` | `PedZone` (loiter polygon), `SpectatorZone` (polygon + facing + capacity) |
| `ped_visuals.gd` | `PedCrowdRenderer` (Node3D): MultiMesh batches, culling, cap |
| `ped_crowd.gdshader` | vertex-shader animation of the placeholder figure |
| `ped_figure_mesh.gd`, `ped_skin.gd` | `PedFigureMesh` (procedural figures: smooth 714–794 triangles, box 168), `PedSkin` (drop-in look) |
| `game/tests/ped_logic_test.gd` | 14 behaviour cases on hand-built graphs |
| `game/tests/ped_host_test.gd` | real `NpcWorld` + `RoadGraphGrid` city |
| `game/tests/ped_visual_test.gd` | renderer bookkeeping headless; with a display: 200 figures, frame time, screenshots |

```
godot --headless --path game --import
godot --headless --path game -s res://tests/ped_logic_test.gd
godot --headless --path game -s res://tests/ped_host_test.gd
godot --headless --path game -s res://tests/ped_visual_test.gd
godot --path game -s res://tests/ped_visual_test.gd -- --out=/tmp/shots     # needs a display
```

## Navigation modes

| Mode | Where | Used by |
|---|---|---|
| `MODE_PATH` | edges of kind `KIND_FOOTPATH`, `KIND_CROSSING`, `KIND_STEPS` that carry `EF_PED_OK`, in either direction, `lat` metres left of the direction of travel (people keep left) | street walkers |
| `MODE_STAND` | a fixed spot of a `SpectatorZone` | spectators |
| `MODE_WANDER` | short strolls between rests inside a `PedZone` polygon | beach, park |
| `MODE_ABSENT` | nowhere (state `ABSENT`): the slot is "indoors" | night / empty chunks |

Path following caches the edge geometry per 8 m chord (two `graph.sample()`
calls each time the agent enters a new 8 m piece), so a steady walk is pure
arithmetic. At a node the next edge is the planned route (`find_path`,
chance `dest_chance` per plan) or a weighted random choice: busy-ness
(`PedDirector.busy_func`, default footpath width and `EF_ARTERIAL`), crossings
×0.35, steps ×0.5, edges leading out of the home chunk (+60 m) ×0.05, never a
U-turn unless it is a dead end. The position stays continuous across corners
(the jump is carried as an offset that decays at 1.2 m/s).

## States and transitions

```
                      pause timer                    timer
            ┌───────────────────────► IDLE ─────────────────────┐
            │                         (ALT: phone)               │
            │   next edge is a crossing, not safe / don't walk   ▼
   ┌──────► WALK ─────────────────────► WAIT_CROSS ──walk phase / gap──► CROSS ──► WALK
   │         │ ▲                          │ patience (45 s): turn back      (ALT: red man, hurry)
   │         │ └──────────────────────────┘
   │         │ stunt event in range / wheelie or air seen / siren
   │         ├──────────────► REACT_LOOK | REACT_CHEER | REACT_FILM ──timer──► (resume)
   │         │ crash event close                               nowhere to run
   │         ├──────────────► FLEE (run along the path, away) ─────────────► REACT_LOOK
   │         │ threat: time to collision < 1.6 s and miss distance < 1.0 m (1.9 m vehicles)
   │  ANY ───┼──────────────► DODGE (reaction delay, sidestep) ─► STUMBLE ─► ANGRY ─► (resume)
   │ (not    │ overlap + closing speed >= 2 m/s (swept over the tick)
   │ KNOCKED)└──────────────► KNOCKED (3 s, PF_DOWN, collision event) ─► GETUP ─► ANGRY ─► (resume)
   │
   └── (resume) = WALK / CROSS on a path, SPECTATE in a spectator zone, rest or stroll in a loiter zone

   SPECTATE (ALT = cheering while the zone's excitement > 0.45) ◄──► REACT_* / DODGE / KNOCKED as above
   SIT (ALT = lying) / IDLE ◄── rest timer ──► WALK (stroll)            (loiter zones)
   ABSENT ◄── night, no player within 60 m ── WALK;  ABSENT ── timer + density roll, no player within 35 m ──► WALK
```

Details:

- **Crossings.** A crossing edge with `EF_SIGNAL` is signalled: the agent
  starts only on `ctx.crossing_state(edge) == SIG_GREEN`, keeps going on
  `SIG_AMBER`, hurries (ALT) when it is caught by `SIG_RED`. Without
  `crossing_state` it falls back to `signal_at()` + `signal_state()`. An
  unsignalled crossing needs a gap: no player and no vehicle agent
  (`agents_near` round the crossing centre) may reach it within the crossing
  time + `gap_margin_s`. `gap_min_s > 0` lets a waiting pedestrian accept
  shorter gaps over time (zebra priority); it is off by default because it is
  only safe once traffic yields to pedestrians on crossings.
  Sirens heard within the last 3–4 s also keep them on the kerb.
- **Dodge.** Players are tested every tick (allocation-free snapshot),
  vehicle agents every `percept_s`. The sidestep is perpendicular to the
  threat's path, to the side the pedestrian is already on, far enough to end
  `dodge_clear` from the path; the reaction delay is ×1.6 when the threat
  comes from behind. The offset decays back to the footpath once walking.
- **Knocked.** Reports `ctx.report_event(&"collision", pos, {kind = &"pedestrian",
  npc_id, player_id, other_id, speed})`: `player_id` is 0 when a vehicle agent
  did it. A contact below `knock_speed` only shoves (a dodge).
- **Reactions.** `PedDirector.crowd_reaction()` / `&"stunt"` events reach
  agents within `react_radius × (0.5 + 0.5 × intensity)` with line of sight;
  the share that reacts and the look / cheer / film mix depend on intensity
  and distance. A wheelie or air within `stunt_watch_r` is noticed directly
  from `player_state`. `&"crash"` (and non-pedestrian `&"collision"`) events:
  flee when strong and close, look otherwise.
- **Local avoidance.** Every `percept_s` an agent looks at pedestrians within
  2.5 m: it shifts its lateral target away from whoever is ahead (oncoming
  pairs both go left), slows behind someone it cannot pass, and anybody
  inside 0.6 m is pushed apart. No RVO.
- **LOD** (`set_lod(level)`, `-1` = automatic by distance to the nearest
  player): 0 full (< 60 m); 1 (< 160 m) ticks every 3rd host tick, no
  neighbour queries; 2 ticks every 10th, walking only: no pauses, reactions or
  waiting at crossings. Ticks that are skipped also skip the record encode.
- **Hibernate / wake.** `_wake(asleep_s)` walks the agent forward along the
  footpath by 70 % of its pace × time (at most 6 nodes, never over a crossing),
  resets transient states and raises `NF_TELEPORT`.

## State byte

```
bit 7      ALT      state-dependent modifier
bits 4..6  variant  0..7, fixed at spawn: look + height class on every client
bits 0..3  state
```

| Value | State | ALT means | Shader pose |
|---:|---|---|---|
| 0 | `WALK` | running | walk / run cycle from `speed` |
| 1 | `IDLE` | on the phone | stand / hand at the ear |
| 2 | `WAIT_CROSS` | impatient (> 12 s) | weight shift |
| 3 | `CROSS` | hurrying | walk / run cycle |
| 4 | `REACT_LOOK` | pointing | stand / arm out |
| 5 | `REACT_CHEER` | jumping | arms up / jumping |
| 6 | `REACT_FILM` | – | phone held up |
| 7 | `DODGE` | leaning to its right (else left) | side lean |
| 8 | `STUMBLE` | – | crouched wobble |
| 9 | `ANGRY` | shouting | fist shake |
| 10 | `FLEE` | (always set) | run cycle |
| 11 | `SPECTATE` | cheering | clapping now and then / arms up |
| 12 | `KNOCKED` | – | lying on the back |
| 13 | `GETUP` | – | on hands and knees |
| 14 | `SIT` | lying | sitting / sunbathing |
| 15 | `ABSENT` | – | not drawn |

Other record fields: `speed` = ground speed (drives the walk cycle rate),
`yaw` = facing (smoothed at `turn_rate`), `steer` = `intensity × 0.8`
(cheer level 0..1, spare pose parameter), `roll` = dodge lean. Flags
reinterpreted for `NPC_PEDESTRIAN`: `PF_DOWN = NF_BRAKE` (on the ground),
`PF_VOCAL = NF_HORN` (shouting / cheering: audio cue), `NF_TELEPORT`.

## Tuning (`PedParams`, defaults of `street()`)

| Parameter | Default | Meaning |
|---|---:|---|
| `walk_speed_min/max` | 1.05 / 1.65 m/s | preferred speed per agent; `speed_wobble` ±12 % slow sine |
| `run_speed` | 3.6 m/s | flee; hurrying on a crossing is 80 % of it |
| `side_frac_min/max` | 0.25 / 0.8 | keep-left offset as a share of the half width (minus `edge_margin` 0.3 m) |
| `pause_every_min/max` | 15 / 70 s | walking time between pauses |
| `pause_min/max` | 2 / 9 s | pause length; `phone_chance` 0.4 |
| `dest_chance` | 0.35 | plan = A* destination instead of `wander_nodes_min/max` (3..8) random nodes |
| `crossing_weight`, `steps_weight`, `away_weight` | 0.35, 0.5, 0.05 | random-walk weights |
| `kerb_stop` | 0.6 m | where they wait |
| `gap_margin_s` | 1.5 s | on top of the crossing time; `gap_min_s` 0 (off), `gap_assert_s` 10 |
| `cross_patience` | 45 s | then turn back |
| `percept_s` | 0.3 s | neighbour / event sampling; `scan_r` 12 m, `avoid_r` 2.5 m, `personal_r` 0.6 m |
| `ttc_threshold` | 1.6 s | dodge trigger |
| `dodge_miss` / `dodge_miss_vehicle` | 1.0 / 1.9 m | predicted miss distance that still triggers a dodge |
| `dodge_clear`, `dodge_speed`, `reaction_s` | 1.6 m, 3.6 m/s, 0.22 s | sidestep |
| `stumble_s`, `angry_s` | 0.7, 1.8 s | after a dodge |
| `hit_radius` / `hit_radius_vehicle` | 0.55 / 1.2 m | knock-down distance; `knock_speed` 2 m/s |
| `knocked_s`, `getup_s` | 3.0, 1.2 s | |
| `react_radius` | 28 m | at intensity 1; `react_min/max` 2..5 s, `react_cooldown` 6 s, `film_chance` 0.25 |
| `stunt_watch_r` | 18 m | wheelie / air seen directly |
| `flee_radius`, `flee_s` | 18 m, 5 s | |
| `siren_radius` | 30 m | |
| `wander_radius` | 12 m | one stroll in a loiter zone; `sit_chance`, `lie_chance` per preset |
| `track_angle` | 0.6 rad | how far spectators turn after a rider |

`PedDirector`: `peds_per_chunk` 14, `zone_share` 0.6, `density_scale` 1,
`density_func(chunk)` (land use 0..1; the graph exposes none, so the map
stream should supply it), `busy_func(edge)`, `time_density(hour)`: 1.0 from
09–18 h, 0.6 at 07 h and 21 h, 0.1 at 04 h.

## Slot budget proposal

The protocol gives 32 NPC ids per 1 km chunk; `NpcWorld.per_chunk_cap`
defaults to 14 and must be raised to 32 for this split:

| Slots | Type | Count |
|---|---|---:|
| 0–11 | traffic (cars, vans, buses) | 12 |
| 12–25 | pedestrians | 14 |
| 26–31 | police units, roadblocks | 6 |

Slot ranges follow the order of `register_type` calls, so register traffic,
then `PedDirector.register(world)`, then police. With a 3×3 bubble that is up
to 126 pedestrian slots per player; `global_cap` (240) is shared and should be
raised if several players spread out.

Fourteen per square kilometre is sparse for a city: spawn positions are
weighted by footpath length × busy-ness so they gather on main streets, at
night most slots go `ABSENT`, and a grandstand needs more bodies than slots
exist, which is what `PedCrowdRenderer.add_static_crowd()` is for (client-only
figures, no AI, no bandwidth). If streets still look empty in Tokyo, the cheap
lever is the same trick for footpaths (client-side ambient walkers), not more
replicated agents.

`ABSENT` agents are still replicated (one unchanged record, then keyframes
only). A per-chunk count callback in `NpcWorld` would avoid that; not needed
for correctness.

## Cost

Measured on this machine (Ryzen 7 7735HS), 240 agents, one rider doing laps:

| LOD | µs per agent per host tick | fits in 0.3 ms |
|---|---:|---:|
| 0 full | 4.8–5.3 | ~60 |
| 1 reduced | 1.7–1.9 | ~160 |
| 2 far | 0.9 | ~340 |

(range over three runs of `ped_logic_test`)

In the grid-city host test (30 pedestrians, automatic LOD, rider lapping the
city) `NpcWorld.tick` cost 64–70 µs, of which 52–56 µs is the host itself with 30
agents that do nothing (its per-tick `encode()` of every agent). No object
allocations in steady state (object count delta 0 over 900 ticks); the
neighbour query uses `agents_near_into()` with a shared buffer when the
context has it.

Raspberry Pi 5 class server, **estimate only** (not measured; assumes GDScript
runs about 3× slower on a Cortex-A76): ~15 / 5.5 / 2.7 µs per agent, so about 20
full-LOD or 110 far-LOD pedestrians in 0.3 ms, and roughly 0.5 ms for 126
slots with a typical mix (10 full, 30 reduced, 86 far). If that is too much:
lower `peds_per_chunk`, or run NPCs at 20 Hz.

## Renderer

`PedCrowdRenderer` (`ped_visuals.gd`, group `ped_crowd`) owns one
`MultiMeshInstance3D` per `PedSkin`. The default is
`PedCrowdRenderer.default_skins()`: three builds of the smooth procedural
figure (`PedFigureMesh.build_smooth(girth, skirt, hat)`), sharing one shader
(`ped_crowd.gdshader`):

| Skin | Build | Triangles | Vertices |
|---|---|---:|---:|
| 0 | average (girth 1.0) | 714 | 439 |
| 1 | slim (0.88), with the skirt / dress and long-hair geometry (`PedSkin.has_skirt`) | 794 | 502 |
| 2 | stocky (1.2) | 714 | 439 |
| `box_skins()` | the earlier box figure, still available as the cheapest skin | 168 | 504 |

The figure is 1.75 m tall and made of rigid parts (tubes of elliptical rings
with smooth normals; every limb segment ends in a dome around its joint, so
the vertex shader can rotate a part without opening a gap). Per vertex:
`UV.x` body part (12: head, torso, two upper arms, two forearms, two thighs,
two shins, two feet), `UV2.x` material class (8: skin, shirt, trousers, shoes,
hair, sleeve, shin, hat), `UV2.y` optional geometry group (hat, skirt, long
hair).

What one pedestrian looks like is a pure function of `(id, variant)`,
identical on every client: variant → skin, the hash → shirt colour
(`COLOR.rgb`, 12 colours), appearance seed (`COLOR.a`, one of 1024 steps,
`seed_of()`) and height (scale 0.915–1.057 = 1.60–1.85 m). The shader derives
the rest from the seed (`PedCrowdRenderer.outfit_of()` mirrors it for code
that needs to know):

- outfit, from a table of 16: tee + trousers, tee + shorts, hoodie +
  trousers, hi-vis worker (yellow or orange top with two reflective bands,
  navy trousers, boots, hard hat), dress, top + skirt. Dress and skirt exist
  only on the skin with the skirt geometry; on the others they become tee +
  trousers / tee + shorts;
- a cap on about a quarter of the rest, long or short hair, skin tone,
  trouser, shoe and hair colours;
- geometry an instance does not wear (hat, skirt, long hair) is collapsed to a
  point inside the body, so one batch holds every outfit of a build and the
  crowd stays at three draw calls.

Each visible pedestrian keeps a stable instance slot; the renderer writes to
the MultiMesh only when something changed:

| Instance channel | Content | Rewritten when |
|---|---|---|
| transform | position, yaw, height scale | it moved > 5 mm or turned |
| `COLOR.rgb`, `COLOR.a` | shirt colour, appearance seed | slot allocated |
| `INSTANCE_CUSTOM.x` | walk phase offset: `phase = x + rate × u_time` | pace changed by > 6 % |
| `INSTANCE_CUSTOM.y` | walk rate rad/s (`speed / stride × TAU`), +100 if it was moving before the last change | same |
| `INSTANCE_CUSTOM.z` | `pose + previous_pose / 32` | pose changed |
| `INSTANCE_CUSTOM.w` | `u_time` of the last pose / start / stop change (0.25 s blend) | same |

`u_time` is a material uniform set once per frame per skin. The vertex shader
rotates the body parts about fixed shoulder / elbow / hip / knee / ankle /
neck pivots: 16 poses (idle, wait, cheer, jump, film, point, dodge, stumble,
angry, knocked, get-up, sit, lie ...) with the walk / run cycle layered on
top, blended between the previous and the current pose. Standing crowds
therefore cost no CPU and no uploads; a walker costs one transform write per
frame.

Walk cycle: the legs follow a rounded triangle wave so the stance foot travels
back at constant speed (no sliding at the default `stride_m` 1.45), the knee
folds on the swing, the shoe counter-rotates at the ankle to stay level, the
hips drop by what the bent stance leg loses, and the skirt hem follows the
leading and trailing thigh.

Culling: `max_distance` (120 m) from `camera_position`; when more than
`max_visible` (256) are in range the draw radius shrinks by 8 % per frame until
they fit and grows back slowly, so nothing flickers at the cap.

Static spectators: `add_static_crowd(zone, count, seed)` fills a
`SpectatorZone` with standing figures in the same batches;
`set_crowd_excitement()` and `cheer(pos, intensity)` switch their poses.

Cost (`ped_visual_test.gd` with a display; virtual 1280×720 compositor, Radeon
680M, Forward+, a ground plane and one light, 200 figures of which about 90
walk and 80 stand in a crowd): 4 draw calls, 246 k primitives with the smooth
figures (55 k with the box figures), about 100 MultiMesh updates per frame.
The frame time on record, 1.1–1.2 ms per frame and 0.23 ms renderer CPU, was
measured with the BOX figures; the smooth figures have not been timed on a
quiet machine (the one run made for this revision was on a machine at load
average 17 and is not usable: renderer CPU p50 0.46 ms there).

### Dropping in real characters

- **Baked crowd (30–120 m).** Make a `PedSkin` with the character mesh and a
  `ShaderMaterial` that reads the same instance channels: sample a
  vertex-animation texture with row = pose clip, column = `fract(phase / TAU)`
  for the walk clip or `u_time` for the others, blend with the previous pose
  using `.z` / `.w`. Set `stride_m` to the clip's stride, list the state-byte
  variants it serves in `variants`, and pass the list to `set_skins()`. Nothing
  else changes. Sources planned in `docs/ASSETS.md`: Quaternius (CC0) baked to
  VAT; Mixamo only as built-game content, never committed raw.
- **Rigged near tier (≤ 30 m, ≤ 24).** Set `near_distance` and `near_handler`:
  the handler receives `(id, scene_pos, yaw, speed, state)` for every
  pedestrian inside the radius each frame and returns `true` when it has a
  skinned character for it (the crowd then skips that figure).
  `appearance_of(id, state)` returns the shirt colour, seed, scale and skin so
  the rigged model matches the figure it replaces. Not implemented: the pool of
  rigged characters and their animation trees.

## Integration (lead)

**Server / in-process host**

```gdscript
var peds := PedDirector.new()
peds.set_context(ctx)                        # also subscribes to ctx.event_reported
npc_world.per_chunk_cap = 32
# traffic registers first ...
peds.register(npc_world)                     # 14 per chunk
# ... then police
```

- Per NPC tick the host must already do what `WorldContext` asks: `set_player`
  (state keys used here: `wheelie`, `airborne`, `on_footpath`), `sync_agents(npc_world.awake)`,
  `world_time_s`, and `time_of_day` for the night population.
- Once `NpcWorld` has a `ctx` property the director picks it up by itself
  (`set_context` then becomes optional).
- **Stunts → crowd.** Single player: `peds.connect_scorer(scorer, func(): return bike_global_position, player_id)`
  maps `stunt_scored` (intensity = points / 400, clamped 0.15..1),
  `combo_banked` and a crash `combo_lost`. Dedicated server: call
  `ctx.report_event(&"stunt", pos, {points = …, player_id = …})` or
  `peds.crowd_reaction(pos, intensity, player_id)` where the server learns of
  stunts (e.g. `MSG_COMBO_BANKED`, airborne / wheelie flags of bike snapshots).
  Wheelies and air near pedestrians already work from `player_state` alone.
- **Heat.** Listen to `ctx.event_reported` for `&"collision"` with
  `data.kind == &"pedestrian"` (`player_id`, `speed`).
- **Venues.** `peds.add_spectator_zone(SpectatorZone.facing_point(polygon_xz_global, track_point, capacity))`
  (or `.rect()` / `.facing_dir()`), before the chunk activates; a zone belongs
  to the chunk of its centroid and takes at most 60 % of that chunk's
  pedestrian slots when the chunk also has footpaths. Beaches / parks:
  `PedZone` with `params = PedParams.beach()` via `add_loiter_zone()`.
- **Traffic.** Cars should yield to agents of type `NPC_PEDESTRIAN` whose
  state nibble is `CROSS` (and ideally `WAIT_CROSS` at unsignalled crossings).
  Pedestrians wait for moving vehicles but ignore stopped ones.

**Client**

```gdscript
var crowd := PedCrowdRenderer.new()
world_view.add_child(crowd)                  # same space as the NPC proxies
# NetWorldView._process, after the proxies were advanced:
crowd.update_from_proxies(npcs.values(), delta)
```

- `NpcProxy._build()` must stop creating the capsule for `NPC_PEDESTRIAN`
  when a crowd renderer exists (e.g. `get_tree().get_first_node_in_group(&"ped_crowd") != null`),
  and anything else that draws pedestrians must skip state nibble 15
  (`ABSENT`). The proxy keeps interpolating; only its body goes away.
- Floating origin: call `crowd.origin_shifted(delta)` with the proxies.
- Grandstands: `crowd.add_static_crowd(zone, count, seed)` once per venue and
  `crowd.cheer(global_pos, intensity)` on local stunt events.
- Collision with the bike is server-side (distance test); there is no client
  collider. A capsule on the near tier (architecture §7.2) is not implemented.

## Not verified

- The animation was checked on still frames only (every pose and the walk
  cycle look right in screenshots); nobody has watched it move: blend timing,
  foot sliding and the walk-phase continuity on pace changes are unseen.
- Frame time of the smooth figures (see "Renderer", Cost).
- Behaviour against the real traffic agents, a real Tokyo / Sydney graph and
  steps / sloped edges (tests use flat hand-built graphs and `RoadGraphGrid`).
- The Raspberry Pi figures are an estimate.
