# Police pursuit AI and heat system

Fictional, generic units only: **Patrol**, **Highway Patrol**, **Trail Bike Unit**, **Air Wing**. No real insignia or
call signs. Everything here runs headless on the authority (dedicated server or in-process host), is deterministic
for a given seed and input, and allocates nothing per tick in steady state.

Code: `game/ai/police/` · HUD: `game/ui/heat_hud.gd` · tests: `game/tests/police_*.gd`.

| File | Class | Role |
|---|---|---|
| `police_tuning.gd` | `PoliceTuning` | every number below, one shared instance |
| `heat_system.gd` | `HeatSystem` | offences, witnesses, heat 0-5, line of sight, search / cooldown, bust, escape, event stream |
| `police_unit.gd` | `PoliceUnit extends NpcAgent` | shared driving: lane following, routes, formation, yielding, U-turns, sensing |
| `police_patrol_car.gd`, `police_interceptor.gd`, `police_trail_bike.gd`, `police_helicopter.gd`, `police_roadblock.gd` | `PolicePatrolCar`, `PoliceInterceptor`, `PoliceTrailBike`, `PoliceHelicopter`, `PoliceRoadblockCar` | the five agent types (`NPC_POLICE_CAR/HWP/BIKE/HELI`, `NPC_ROADBLOCK`) |
| `pursuit_coordinator.gd` | `PursuitCoordinator` | one per pursuit group: roles, box-in, flanking, laneway posts, roadblocks, search pattern |
| `police_director.gd` | `PoliceDirector` | owns units, ambient patrols, dispatch, unit caps, NpcWorld registration |
| `pursuit_client.gd` | `PursuitClient` (Node) | client glue: view for the HUD, scorer / wallet side effects, searchlight attach |
| `../ui/heat_hud.gd` | `HeatHud` (Control) | stars, state line, evade bar, last-seen hint, stake, banners |

## 1. Rules

### Offences need a witness

Nothing raises heat unless a police unit **sees** it: the unit is on duty, within `witness_range_m` (90 m by day,
60 m between 20:00 and 05:30; a wanted rider is tracked out to `pursuit_sight_range_m` 150 m, the helicopter
320 m horizontally) and `WorldContext.line_of_sight()` is clear. The only exception is `public_report`: an
unwitnessed crash at 8 m/s or more is phoned in with a 15 % chance.

| Offence | Severity | Goes straight to at least | Repeat cooldown | Source |
|---|---|---|---|---|
| `speeding` (over the lane limit by 4 m/s; 2.5-2 m/s once wanted; never below 9 m/s) | 1.0 | heat 1 | 6 s | sampled |
| `speeding_major` (12 m/s over) | 2.0 | 2 | 6 s | sampled |
| `stunt` (wheelie / stoppie / air at 3 m/s or more) | 1.0 | 1 | 5 s | state `wheelie`, `stunting`, `airborne`, or event `stunt` |
| `unregistered` (bike tier 3+ or state `unregistered`) | 1.0 | 1 | 20 s | sampled |
| `footpath` | 0.75 | 1 | 8 s | state `on_footpath` or lane kind |
| `red_light` | 1.0 | 1 | 3 s | lane signal, or event `red_light` |
| `near_miss` | 1.0 | 1 | 4 s | event `near_miss` |
| `collision_prop` / `_traffic` / `_pedestrian` / `_police` | 1.5 / 2.5 / 3.0 / 3.0 | 2 / 3 / 3 / 3 | 2 s | event `collision` {with, impact} |
| `boxin_escaped` (broke out of a completed box) | 2.0 | 4 | 10 s | coordinator |
| `public_report` | 1.0 | 1 | 30 s | unwitnessed crash |

Severity accumulates; heat is the highest level whose threshold is reached
(`severity_threshold` 0.75 / 3 / 6 / 10 / 15) or the offence's own minimum level, whichever is higher.
Riders inside a venue (state `in_venue`) are never charged.

### Heat table

| Heat | Units held by the group | Roadblocks | Escalates after (seen, not stopped) | Lose sight after | Search | Cooldown | Escape bonus base | Combo multiplier | Fine |
|---|---|---|---|---|---|---|---|---|---|
| 1 | 1 Patrol | 0 | 20 s | 3 s | 8 s | 6 s | $150 | ×1.25 | $100 |
| 2 | 2 Patrol (box-in allowed) | 0 | 60 s | 4 s | 12 s | 8 s | $400 | ×1.5 | $250 |
| 3 | 2 Patrol + 2 Highway Patrol | 1 | 90 s | 5 s | 16 s | 10 s | $900 | ×2 | $600 |
| 4 | 1 Patrol + 2 Highway Patrol + 2 Trail Bike + Air Wing | 1 | 120 s | 6 s | 22 s | 12 s | $1800 | ×3 | $1200 |
| 5 | 1 Patrol + 3 Highway Patrol + 3 Trail Bike + Air Wing | 2 | never | 6 s | 28 s | 14 s | $3500 | ×4 | $2500 |

Escape bonus = base(peak heat) × (1 + min(pursuit seconds, 300) / 120). `max_units` (24) caps all live police.
`difficulty` scales car counts, dispatch pace and search / cooldown length.

### Player status

```
            offence witnessed
 NONE ───────────────────────────► SEEN ◄──────────────── re-acquired (from COOLDOWN: heat − 1, min 1)
  ▲                                 │ unseen for lose_s            ▲            ▲
  │                                 ▼                              │            │
  │ escaped (bonus)             SEARCHING ── seen ─────────────────┘            │
  │                                 │ unseen for search_s                       │
  │                                 ▼                                           │
  └────────────── unseen for ── COOLDOWN ── seen ───────────────────────────────┘
                  cooldown_s    (units stand down one by one, the group heat steps down)

 any state ── stopped < 1.4 m/s within 6 m of a unit for 2 s, or < 3 m/s with ≥ 2 units within 8 m for 3 s,
              or a crash within 10 m of a unit ──► BUSTED (fine, combo forfeited, heat 0)
```

* **Cover**: while unseen on a lane cars cannot use (laneway, steps, trail, a footpath away from the road) the
  evade clock runs ×1.5 (`cover_evade_mult`). State `covered` (awning, tunnel, tree canopy) hides the rider from
  the helicopter only; after 6 s the helicopter loses the track.
* **Safehouses** (`HeatSystem.add_safehouse(pos, radius)`): entering one unseen for 1 s ends the pursuit as an escape.
* **Police act on what they saw**: units drive to the last *seen* lane and position, never to the rider's true
  position. `get_view().last_seen` is that same point; the HUD shows it.
* **Shared pursuits** (PursuitState groups): riders within the merge radius share units. Each unit goes for the
  member `PursuitState.pick_target()` scores best (distance × 3 if not visible ÷ heat). A member who is not seen
  escapes individually; a member who offends in front of a unit pulls it over ("distraction", up to 3 s).
* **Rewards**: escape → `StuntScorer.add_unbanked_bonus(&"pursuit_escape", cash)` then `bank_now(multiplier)`;
  busted → `forfeit(&"busted")` and `Wallet.spend(min(fine, cash))`. `banking_blocked` is true while heat > 0.
  These are applied by `PursuitClient` on the owning client, not by the server.

### Unit behaviour

```
 ambient PATROL ──witness──► CHASE ──lost──► GOTO last seen ──► WANDER (search) ──stand down──► RETURN ► despawn
                               ▲  │                                   │
                               └──┴────────── sees a group member ────┘
 roles: CHASER (7 m behind) · BOX_AHEAD (9 m ahead, brakes at 2 m/s²) · BOX_SIDE (±2.6 m) ·
        FLANKER (parallel street, or the far end of a cut-through) · HOLDER (laneway mouth) · BLOCKER (roadblock) ·
        SEARCHER · AIR
```

* **Patrol car**: lawful at heat 0 (limits, red lights, lights off). Chases with lights and siren, paces 7 m behind,
  never drives into the rider (yield rule: stops for a rider crossing or coming head-on). Cannot leave car lanes:
  at a laneway, steps or trail it stops at the mouth (`unit_stuck` event, "they've gone down the laneway") while a
  second car drives to the predicted far end.
* **Highway Patrol**: faster (62 m/s vs 47). Flanks on the parallel street, takes the front / side slots of a box-in
  (rider below 26 m/s), and mans roadblocks: 2-4 cars angled across the road 300-800 m ahead on the rider's
  predicted route with a 1.6 m gap in the middle that a bike can thread slowly. Removed when bypassed (45 m past)
  or after 75 s.
* **Trail Bike Unit**: follows every lane kind (laneways, steps, trails, footpaths) and steers off-graph within 55 m
  when it has sight. Top speed 30 m/s: slower than tier 3-4 bikes on the open road, quicker than any car off it.
* **Air Wing**: arrives from 900 m out, orbits at 45 m radius / 60 m altitude (35 m at heat 5), sets `NF_SPOTLIGHT`
  while it has the rider, keeps the pursuit "seen" on open ground, loses riders under cover, leaves after 150 s
  on station (90 s before another may come).
* **Slow or stopped rider (a bust in the making)**: nobody arrives at speed. Every ground unit that does not
  already have the rider behind it obeys a speed envelope around each rider,
  `v <= rider speed + 2 x max(0, rider speed - 3) + sqrt(creep^2 + 2 x 0.6 x brake x max(0, d - 7 m))`
  (d = centre distance; `approach_radius_m` 7, trail bikes 5): 2.5 m/s (`approach_creep`) inside the radius for
  pursuing units, 6 m/s (`pass_speed`) for units merely driving by with the rider clear of their swept path
  (ambient patrols, released cars). It applies to route following, formation driving and the trail bikes' free
  steering, on top of the older yield rule (stop 3 m short of a rider in the lane). A rider at speed is unaffected
  (at 16 m/s the term allows 44 m/s beside them, at 5 m/s 11.5 m/s). Once the rider is below 3 m/s (until above 6 m/s:
  `stopped_enter_speed` / `stopped_exit_speed`) the coordinator hands out stopping slots in the rider's lane frame
  instead of the rolling box: rear (5.5 m behind, `rear_gap_m`), front (6.5 m ahead, `stop_ahead_gap_m`, inside
  `box_range_m`), then left and right (`side_gap_m`) where that point lies on a car lane (within half the lane
  width + `slot_kerb_slack_m`); slots are sticky, a free car takes the free slot nearest to where it is, further
  cars queue behind the rear car. Trail bikes stop on the diagonals outside the cars' slots (`bike_slot_m`).
  Units released by the bust (or an escape) within 14 m of a slow rider stay put for 4 s with their lights on
  (`release_hold_s`, `release_hold_range_m`) and then pull away under the same envelope. The bust rules and
  timers are unchanged. Measured (`police_pursuit_test.gd`, 30 cases: heat 2 / 3 / 5, rider stopping on the lane,
  beside it, on the centre line, by the kerb, mid-block and in a junction, pursuit arriving at full speed, 15 s
  beyond the bust): before, a unit was inside the rider's outline while moving on 71 ticks, fastest 10.1 m/s, and
  units passed within 7 m at up to 30 m/s; now no contact, pursuing units within 7 m of a rider who has been
  stopped for 2 s do at most 2.9 m/s (up to 5.6 m/s during the 2 s after the rider's own emergency stop from
  16 m/s: the car behind is brake limited and still halts 5.5 m short), released units driving by 6.1 m/s, every
  case ends in a bust.
* **U-turns**: a chasing unit whose last sighting is 25 m or more behind it on a two-way street slows to 6 m/s and
  swaps to the opposite lane instead of lapping the block.

## 2. Tuning knobs (`PoliceTuning`)

All defaults are in `police_tuning.gd` with one-line comments; pass your own instance to `PoliceDirector.setup()`.
The ones that move the balance most:

| Knob | Default | Effect |
|---|---|---|
| `difficulty` | 1.0 | more / fewer cars, faster dispatch, longer search |
| `severity_threshold`, `escalate_after_s` | see table | how fast heat climbs |
| `lose_s`, `search_s`, `cooldown_s`, `cover_evade_mult` | see table, 1.5 | how long the rider must stay unseen |
| `witness_range_m` / `_night_m`, `pursuit_sight_range_m`, `heli_sight_range_m` | 90 / 60 / 150 / 320 | sight |
| `units_patrol/hwp/bike/heli`, `roadblocks`, `max_units`, `dispatch_interval_s` | see table, 24, 2 s | force size |
| `specs` | per kind: max speed, accel, brake, lateral accel, length, width | who can catch which bike tier |
| `follow_gap_m`, `ahead_gap_m`, `side_gap_m`, `box_decel`, `box_max_target_speed`, `box_kerb_side` | 7, 9, 2.6, 2, 26, true | box-in feel |
| `approach_radius_m`, `approach_creep`, `pass_speed`, `bike_approach_radius_m` | 7 m, 2.5 m/s, 6 m/s, 5 m | how units close on a slow rider (no ramming) |
| `stopped_enter_speed` / `_exit_speed`, `stop_ahead_gap_m`, `slot_kerb_slack_m`, `bike_slot_m`, `release_hold_s` / `_range_m` | 3 / 6 m/s, 6.5 m, 0.6 m, 3.4 m, 4 s / 14 m | stopping slots around a stopped rider, hold after the bust |
| `bust_*`, `box_*`, `crash_bust_range_m` | 1.4 m/s · 6 m · 2 s; 3 m/s · 8 m · 3 s; 10 m | how easy a bust is |
| `roadblock_*` | 300-800 m ahead, 1.6 m gap, max 4 cars | roadblocks |
| `heli_*` | 150 s fuel, 45 m orbit | helicopter |
| `escape_base`, `escape_multiplier`, `fine` | see table | economy |
| `los_hz`, `los_budget_per_s` | 5 Hz, 40 / s | sensing cost (the period stretches automatically to stay under the budget) |
| `uturn_*`, `hold_time_s`, `replan_s`, `formation_range_m` | | driving |

## 3. Balance (Monte-Carlo, scripted riders)

`godot --headless --path game -s res://tests/police_balance.gd -- runs=6 cap=240` on the procedural 12 × 12 block
test city (6 × 6 for the laneway and park loops), default tuning, time escalation on, one patrol car close behind
at the start. Six seeds per cell; "running at cap" = neither escaped nor busted after 240 s.

| archetype                  | start heat | escaped | busted | running at cap | time to escape | time to bust | mean peak heat | mean bonus |
|---|---|---|---|---|---|---|---|---|
| arterial sprinter T1 12 m/s | 1 |  33 % |  33 % |  33 % |  57 s | 113 s | 3.2 |   $433 |
| arterial sprinter T1 12 m/s | 2 |   0 % |  67 % |  33 % |     - | 100 s | 3.7 |      - |
| arterial sprinter T1 12 m/s | 3 |   0 % |  17 % |  83 % |     - | 146 s | 4.8 |      - |
| arterial sprinter T1 12 m/s | 4 |   0 % |  50 % |  50 % |     - | 103 s | 4.7 |      - |
| arterial sprinter T1 12 m/s | 5 |   0 % |  33 % |  67 % |     - | 120 s | 5.0 |      - |
| arterial sprinter T2 19 m/s | 1 |  67 % |   0 % |  33 % |  49 s |     - | 2.8 |   $492 |
| arterial sprinter T2 19 m/s | 2 |  50 % |   0 % |  50 % |  77 s |     - | 3.5 |   $658 |
| arterial sprinter T2 19 m/s | 3 |   0 % |   0 % | 100 % |     - |     - | 5.0 |      - |
| arterial sprinter T2 19 m/s | 4 |   0 % |   0 % | 100 % |     - |     - | 5.0 |      - |
| arterial sprinter T2 19 m/s | 5 |   0 % |   0 % | 100 % |     - |     - | 5.0 |      - |
| arterial sprinter T3 28 m/s | 1 |  33 % |   0 % |  67 % |  77 s |     - | 4.3 |  $2294 |
| arterial sprinter T3 28 m/s | 2 |  33 % |   0 % |  67 % |  72 s |     - | 4.7 |  $2901 |
| arterial sprinter T3 28 m/s | 3 |   0 % |   0 % | 100 % |     - |     - | 5.0 |      - |
| arterial sprinter T3 28 m/s | 4 |   0 % |   0 % | 100 % |     - |     - | 5.0 |      - |
| arterial sprinter T3 28 m/s | 5 |   0 % |   0 % | 100 % |     - |     - | 5.0 |      - |
| arterial sprinter T4 36 m/s | 1 |  17 % |   0 % |  83 % | 234 s |     - | 5.0 | $10342 |
| arterial sprinter T4 36 m/s | 2 |  17 % |   0 % |  83 % | 231 s |     - | 5.0 | $10313 |
| arterial sprinter T4 36 m/s | 3 |  17 % |   0 % |  83 % |  51 s |     - | 4.8 |  $2601 |
| arterial sprinter T4 36 m/s | 4 |  17 % |   0 % |  83 % |  61 s |     - | 5.0 |  $5355 |
| arterial sprinter T4 36 m/s | 5 |  50 % |   0 % |  50 % | 122 s |     - | 5.0 |  $7122 |
| arterial T1, no filtering  | 1 |  17 % |  83 % |   0 % |  30 s |  58 s | 1.8 |   $188 |
| arterial T1, no filtering  | 2 |   0 % | 100 % |   0 % |     - |  40 s | 2.0 |      - |
| arterial T1, no filtering  | 3 |   0 % | 100 % |   0 % |     - |  33 s | 3.0 |      - |
| arterial T1, no filtering  | 4 |   0 % | 100 % |   0 % |     - |  37 s | 4.0 |      - |
| arterial T1, no filtering  | 5 |   0 % | 100 % |   0 % |     - |  39 s | 5.0 |      - |
| laneway dodger 11 m/s      | 1 | 100 % |   0 % |   0 % |  48 s |     - | 1.0 |   $560 |
| laneway dodger 11 m/s      | 2 |  67 % |   0 % |  33 % |  49 s |     - | 3.0 |   $565 |
| laneway dodger 11 m/s      | 3 |   0 % |  33 % |  67 % |     - |  94 s | 4.3 |      - |
| laneway dodger 11 m/s      | 4 |  17 % |   0 % |  83 % |  35 s |     - | 4.8 |  $2322 |
| laneway dodger 11 m/s      | 5 |   0 % |   0 % | 100 % |     - |     - | 5.0 |      - |
| park / trail cutter 10 m/s | 1 |  67 % |   0 % |  33 % |  50 s |     - | 2.7 |   $567 |
| park / trail cutter 10 m/s | 2 |  33 % |  17 % |  50 % |  56 s | 162 s | 3.8 |   $588 |
| park / trail cutter 10 m/s | 3 |  17 % |  33 % |  50 % |  47 s | 163 s | 4.5 |  $1256 |
| park / trail cutter 10 m/s | 4 |   0 % |  17 % |  83 % |     - | 222 s | 5.0 |      - |
| park / trail cutter 10 m/s | 5 |   0 % |  33 % |  67 % |     - | 126 s | 5.0 |      - |

(210 pursuits simulated in 276 s)

Reading it:

* Staying in sight on arterials never ends a pursuit by itself: it climbs to heat 5 and stays there. Escapes come
  from breaking line of sight (corners far enough ahead, laneways, the park), and they come early (heat 1-2) or not
  at all for a rider who keeps to the open road.
* A slow rider (12.5 m/s) is boxed in and busted in about 40 s if they brake behind the blocking car, and in
  17-67 % of runs within 240 s if they filter past it on whichever side is free (50-83 % before units were made
  to brake for a slow rider; mean bust rate over the five T1 rows 60 % -> 40 %. The likely cause, not traced: box
  cars no longer charge past a rider who has been slowed to a crawl, so a rider who keeps swerving out gets clear
  more often. Other archetypes: park cutter heat 3 0 -> 33 % busted, heat 5 50 -> 33 %, the rest unchanged). Faster riders (19 m/s and up) were
  never boxed by the scripts: busts for them come from stopping or crashing near a unit.
* Laneway and park loops are reliable escapes at heat 1-2 and become unreliable from heat 3 (trail bikes at 4+,
  more cars on every exit).
* Six runs per cell is a coarse estimate (one run = 17 points), and the riders are waypoint scripts. This table
  says the rules are coherent, not that the chase feels right in the hand: see Limitations.

## 4. Integration

### Authority (dedicated server and single-player host)

```gdscript
var director := PoliceDirector.new()
director.setup(world_context, pursuit_state, seed, tuning)   # creates director.heat (HeatSystem)
director.attach_world(npc_world)                             # units appear in NpcWorld snapshots
director.add_safehouse(pos, radius)                          # optional, per map
# single-player host only (ServerCore already calls PursuitState.update on the server):
director.heat.drive_pursuit_update = true

# every NPC tick, BEFORE npc_world.tick(dt, now_ms):
director.tick(dt, now_ms)
```

The host must keep `WorldContext` current: `set_player(id, pos, vel, state)` for every rider each tick, with the
state keys `bike_tier`, `unregistered`, `wheelie`, `stunting`, `airborne`, `on_footpath`, `covered`, `in_venue`
(all optional, default false / 0), and forward gameplay events through
`WorldContext.report_event(kind, pos, {player = id, …})` with kinds `stunt`, `red_light`, `near_miss`,
`collision` (`with` = `prop` / `traffic` / `pedestrian` / `police`, `impact` = m/s) and `crash`.
`HeatSystem` signals (`pursuit_started`, `heat_changed`, `offence_committed`, `status_changed`, `lost_sight`,
`reacquired`, `escaped`, `busted`, `unit_dispatched`, `unit_released`, `unit_stuck`, `roadblock_placed`,
`roadblock_removed`) are the event stream for audio and UI; the director also emits `siren` pings through
`report_event` for traffic to yield.

### NpcWorld registration

Police units are **roaming** agents: they are not generated from a chunk seed and they cross chunk borders.
The director takes ids from slots 24-31 of the chunk a unit spawns in (`ROAM_SLOT_FIRST = 24`; chunk-seeded
agents must stay below it: `per_chunk_cap` ≤ 24, default 14) and inserts the agent through NpcWorld's public fields
(`agents`, `awake`, `interest.set_entity`). When a unit's home chunk leaves the active set while the unit itself is
in an active chunk, it is **re-homed**: same object, new id, `NF_TELEPORT` set for 3 ticks, old id in `gone_ids`.
Clients see one proxy disappear and another appear at the same place. Units are only spawned in ACTIVE chunks; a
unit whose own chunk hibernates is released.

That works today (see `police_world_test.gd`) but depends on NpcWorld internals. The clean form is a small
roaming API; the director already uses it when present:

```gdscript
# game/server/npc_world.gd  (proposed)
## Agent that is not owned by its home chunk: never hibernated or despawned with it.
func add_roaming(a: NpcAgent) -> void:
	a.roaming = true
	agents[a.id] = a
	a.awake = true
	a.hibernated_s = 0.0
	awake.append(a)
	a.encode()
	a.changed_tick = tick_count + 1
	a.sample_ms = now_ms
	if interest != null:
		interest.set_entity(a.id, a.gx, a.gz)

func remove_roaming(a: NpcAgent) -> void:
	if agents.get(a.id) != a:
		return
	agents.erase(a.id)
	if a.awake:
		awake.erase(a)
		gone_ids.append(a.id)
		if interest != null:
			interest.remove_entity(a.id)
	a.awake = false
# game/server/npc_agent.gd:  var roaming := false
# _hibernate_chunk / _despawn_chunk: skip agents with `roaming` (their owner removes them).
```

With it, re-homing (and the id change it causes) goes away.

### Client

```gdscript
var pc := PursuitClient.new()            # group "pursuit_client"
pc.bike = local_bike                     # searchlight target
add_child(pc)
pc.bind_heat_system(director.heat, local_player_id)   # single-player / listen host
# or, multiplayer client:
pc.bind_net_client(net_client)                        # NetClient.heat_changed(Dictionary)
canvas_layer.add_child(HeatHud.new())    # finds the client by group
```

`PursuitClient.get_pursuit_view()` returns: `heat`, `peak_heat`, `group`, `group_heat`, `status`
(`HeatSystem.Status` NONE / SEEN / SEARCHING / COOLDOWN), `seen`, `unseen_s`, `evade_total_s`, `evade_progress`
(0-1), `last_seen` (world Vector3), `stake`, `fine`, `pursuit_time`, `units`, `in_safehouse`, `shared`.
Signals: `pursuit_started`, `heat_changed(old, new)`, `status_changed(status)`, `escaped(cash, multiplier)`,
`busted(fine_paid)`. Set `HeatHud.world_origin` when the scene uses a shifted origin.

VFX: `NpcProxy` already builds the lightbar for police types and runs it from `NF_LIGHTS | NF_SIREN`.
`PursuitClient` adds a `HeliSearchlight` child to every `NPC_POLICE_HELI` proxy (group `police_units`), aims it at
`bike` and switches the beam with `NF_SPOTLIGHT`.

### Network fields (protocol 2: implemented)

Since protocol 2 `MSG_HEAT` carries every key of the table below (`net_messages.gd`, `INTEGRATION.md` §6), the
server fills them from `HeatSystem.get_view()` and sends the outcome once; the estimates described here only
apply to a server without a living world (debug heat on the demo population). Outcome `cleared` (heat removed
without a verdict) pays and fines nothing.

`MSG_HEAT` carries `player_id, heat, group_id, group_heat, group_state, members, units`. The client can derive the
state line from `group_state`, but it has to **estimate** the evade bar and the stake from its own copy of
`PoliceTuning`, cannot show the last-seen point, and has to **guess the outcome** (heat reaching 0 from COOLDOWN =
escaped, otherwise busted; a safehouse escape or a group stand-down is misread). `PursuitClient.apply_net_heat()`
already uses these keys when the decoded dictionary has them:

| Key | Wire type | Meaning |
|---|---|---|
| `status` | u8 | per-player `HeatSystem.Status` (members of one group differ) |
| `peak_heat` | u8 | for the bonus and the outlined stars |
| `unseen_s`, `evade_total_s` | u16 each, 0.1 s | evade bar |
| `last_seen` | 3 × i32 (world cm) or the snapshot position encoding | last-seen hint |
| `stake`, `fine` | u32, u16 | what is shown under the bar |
| `outcome`, `cash`, `mult` | u8 (0 none, 1 escaped, 2 busted), u32, u8 (× 0.05) | sent once with the `heat = 0` message; drives bonus / fine |

Send on change plus about 2 Hz while a pursuit runs (the client runs the clocks in between). The server fills them
from `HeatSystem.get_view(player_id)` and the `escaped` / `busted` signals. The cash side effects are applied on
the client; a server-authoritative wallet would apply them where `escaped` / `busted` fire instead.

## 5. Tests and measurements

| Script (`godot --headless --path game -s res://tests/…`) | Covers |
|---|---|
| `police_logic_test.gd` (21 cases) | every offence and its witness rule, escalation, timers, cover, safehouse, bust rules, shared pursuit, rewards |
| `police_pursuit_test.gd` (16) | ambient patrols, unit ladder by heat, pacing, laneway stuck / far-end cover / re-acquire, laneway escape, box-in bust, roadblock, trail bikes, helicopter, shared pursuit, stationary rider (no contact with a moving unit, crawl speed inside 7 m, bust in every case; stopping slots on different sides, no units inside each other), no teleport / minimum approach, determinism |
| `police_world_test.gd` (4) | NpcWorld ids and records, re-homing across a chunk border, hibernation, re-staffing |
| `police_hud_test.gd` (3) | PursuitClient + HeatHud in single-player and from MSG_HEAT, scorer / wallet side effects |
| `police_perf_test.gd` (4) | tick cost, line-of-sight rate, path searches, allocations |
| `police_balance.gd` | the table in section 3 (report, not pass / fail) |

Performance against the ARCHITECTURE budget (police + heat + LOS: 0.3 ms main thread per frame, 40 ray tests / s),
per 30 Hz NPC tick on the development machine, everything on the main thread:

| Scenario | Units | Mean | Median | p99 | LOS / s | Path searches |
|---|---|---|---|---|---|---|
| heat 0, 2 ambient patrols | 2 | 33 µs | 30 µs | 64 µs | 6 | 0 |
| heat 2 | 2 | 69 µs | 60 µs | 187 µs | 9 | 0.1 / s |
| heat 3 | 7 | 122 µs | 106 µs | 660 µs | 19 | 0.8 / s |
| heat 5 (incl. roadblock cars) | 14 | 146 µs | 129 µs | 566 µs | 28 | 1.3 / s |
| heat 5, four riders in one group | 14 | 200 µs | 172 µs | 878 µs | 35 | 1.6 / s |

Mean cost is about half the budget at heat 5; the worst single ticks (1.0-1.5 ms) are the ones containing a
`RoadGraph.find_path` call. The numbers move with machine load (the same run measured up to 370 µs mean while
other jobs were running). No worker thread is used, so the 0.3 ms worker allowance is untouched.

## 6. Limitations

* **Not played by a human.** Every result comes from scripted riders in a procedural grid city. Pacing distance,
  box-in aggression, siren timing and whether a chase is fun are untested against a real rider on the Tokyo or
  Sydney maps.
* **Path searches are on the main thread**: at most one per tick for the whole force, typically 0.3-2 ms, up to
  5 ms across the 12-block grid. On a full city graph this needs `find_path` on a worker (or a `max_expansions`
  argument) to keep the p99 down.
* **The stopping slots assume a street.** They are laid out in the lane frame of the rider's car lane; a side slot
  is only checked against the lane graph (no kerbs, parked cars or props), and a rider stopped off the car network
  gets the older behaviour (cars hold the mouths, trail bikes pull up 3.5 m short). Units still do not collide
  with each other: slots keep them apart, but two cars heading for the same stretch of lane can overlap on the way.
  The front car of a stopped box may stay half a lane to the side (it does not shuffle sideways at standstill).
* **Units do not avoid civilian traffic or pedestrians.** They yield to riders and queue behind each other; they
  drive through traffic agents. Box-in side cars use the oncoming lane and, with `box_kerb_side`, the kerb edge.
* **Filtering riders are hard to box**: side cars hang back near junctions so a turning rider passes in front of
  them, which gives a rider who swerves a way out about a third of the time.
* **The footpath / laneway / trail network is not connected to car lanes in RoadGraph**, so "where does this
  cut-through come out" is a geometric guess (nearest car lane to the far end of the path).
* **Line of sight is the only cover test.** Open parkland hides nobody; the park only helps where terrain or
  buildings block the ray. `covered` (anti-helicopter) must be set by the host from map volumes.
* **Sensing is rate-limited** (5 Hz per pair, stretched up to 6× to hold 40 rays / s; roadblock cars and riders a
  unit is not assigned to are tested every third period), so a sighting can lag by up to about 1 s at heat 5 with
  several riders.
* `NpcWorld.add_roaming()` / `remove_roaming()` exist now (integration): units keep their network id across chunk
  borders; a unit whose own chunk is no longer active is still given up. `PoliceDirector.roam_slot_first` (default
  24) is set by `WorldSim` to the map's chunk slot count (Tokyo: 28).
* One helicopter per group; no spike strips, PIT manoeuvres, arrests on foot or damage to police vehicles.
