# Events

Playable events: things to ride for a time, a score, a medal and a payout.
Code in `game/events/`, data in `game/data/events/*.tres`, tests in
`game/tests/event_*`.

- **Time trial** (`EventDef.Type.TIME_TRIAL`): through gates in order, against
  the clock. Laps of a venue layout (pump track, race circuit, MX track) or a
  route through the streets.
- **Stunt session** (`STUNT_SESSION`): best score in N seconds. The score is
  the XP of the combos banked during the session; what is still in the pot at
  the bell is banked if the bike is in control.
- **Grind challenge** (`GRIND`): the longest single grind (metres), or the best
  combo that contains a grind (XP), on one named rail spot, within N seconds.
- **Delivery** (`DELIVERY`): from A to B by any route. The result is the time
  plus penalties: every second ridden with police heat costs
  `heat_penalty_per_star_s` per star (0.1 s: at two stars the clock runs 20 %
  fast), every crash `crash_penalty_s` (5 s). Getting busted ends the run.

## Playing one

Every event has a **start ring** in the world (a coloured ring with a light
beam and its name; blue time trial, orange stunt session, purple grind, green
delivery). Within 30 m the HUD shows the event, the slot's best and the three
targets for the bike being ridden. Riding into the ring starts it: the bike is
put on the start, held for the countdown (3, 2, 1, GO) and released.
Street rings stand on the footpath beside the start and venue rings beside the
track, so that nobody starts an event by riding down the road or lapping a
venue (the ride tests check every ring against the car lanes and the venue's
racing line).

During a run the panel at the top (under the police HUD) shows the clock or
the time left, gate n / m and lap, the split against the personal best after
every gate (green = ahead), the distance to the next gate or the drop-off, the
score and the pot, and the penalties of a delivery. The next gate is drawn as
a frame across the course with the one after it dimmed; a delivery's drop-off
is a beam.

`event_abandon` (Backspace, pad Back / View; added at runtime, not in the input
map file) held for 0.6 s leaves a timed event without a result, and ends a
score event early with what has been scored. A timed event also ends when its
time limit runs out (three times the bronze target unless `time_limit_s` is
set) and when the bike is taken somewhere else (teleport, back to start).

After the finish the result card shows the value, the medal, whether it is a
new best, the targets and what was paid.

## Medals, pay, records

- Targets are `[gold, silver, bronze]`. Timed events and stunt sessions have
  one row per **bike tier** (`medals_by_tier`), because a 1 kW bike and a 60 kW
  bike should not be asked for the same lap; a tier without a row of its own
  is judged on the nearest weaker tier's, then on `medals`. Grind challenges
  have one row for every bike.
- **Pay** goes through the game's own systems: `Wallet.deposit(cash,
  "event:<id>")` and `RiderProgression.add_xp(xp, {discipline: xp},
  on_flagship)`. There is no second wallet. The first time a medal is reached
  it pays in full; a better medal later pays the difference to what was
  already paid; repeating a medal that was already paid gives `repeat_share`
  (10 %) of it. No medal, no pay. What the stunt scorer banks during a session
  (combo cash and XP) is paid by the scorer as always and is separate.
- **Records** live in the active save slot (`SaveGame` section `"events"`),
  one per event and handling mode: key `<id>` for Realistic, `<id>/arcade` for
  Arcade.

  ```
  { "best": 94.9, "medal": 3, "tier": 2, "runs": 5, "finishes": 3,
    "splits": [12.1, 25.3, ...],            # of the best run (the split deltas)
    "tiers": { "t2": { "best": 94.9, "medal": 3 } } }
  ```

  `medal` is the best medal ever earned (what has been paid), `best` the best
  value on any bike, `tiers` the best per bike tier. A start counts as a run.

## Online

Events run **locally** also while connected to a server: the event, its
result, pay and record are the client's own. Nothing about an event is sent.

Putting the bike on the start is a jump. The net client flags every such
step as a teleport by itself (`NetBikeSource.is_reposition`: more than 1 m
off the bike's ballistic path in one send step, well inside the 6 m the
server tolerates unflagged; docs/NETWORK.md §8), and so it does for the reset
key, back-to-spawn and the foam pit put-back. The director still raises
`NetBikeSource.teleport_pending` itself on the physics tick the bike has
moved (`EventDirector.TeleportWatch`, `director.note_teleport()` before the
move); that is now a second line of defence, not the only one. The server
lets three flagged teleports through in quick succession and then one per
second, so an event restart straight after a reset is not counted either.

The rail spot records ("king of the rail") were considered for shared event
bests under ids `event:<id>`. That needs more than a table of ids on the
server: a rail result is checked against the rail (length, speed, the
player's position, a validated combo behind the XP), while the server knows
nothing about an event run (it has no gates, no session clock and no medal
targets for them), so it could only store whatever a client claims; and a
best time is lowest-wins where both rail boards are highest-wins, so the
record messages would need a new field (a protocol bump). Event bests
therefore stay in the save slot. The normal
spot records keep working during an event (a grind challenge on a spot can
take the spot's record like any other grind).

`game/tests/event_online.sh` joins a dedicated server on Tokyo with a real
client and rides three events (grind, stunt session, time trial) in real
time; the client stays connected and the server logs no kick and no movement
violation.

## For the shell: listing events and bests

All static, no scene needed (`EventCatalog` loads `res://data/events` once):

```gdscript
EventCatalog.menu_rows(map_id := &"", mode := -1, tier := 0, level := -1) -> Array[Dictionary]
EventCatalog.summary(map_id := &"", mode := -1) -> Dictionary     # {events, finished, gold, silver, bronze, runs}
EventCatalog.record(id, mode := -1) -> Dictionary                 # the record above ({} = never started)
EventCatalog.all() / for_map(map_id) / get_def(id) / has_event(id) / map_ids()
```

`mode` -1 = the slot's handling mode; `tier` 0 = the tier of the best run (or
2 when there is none) for the targets shown; `level` -1 = the rider's level.
A row of `menu_rows()`:

| key | |
|---|---|
| `id`, `title`, `description`, `map_id`, `order` | from the definition; rows are sorted by map, then `order` |
| `type`, `type_id`, `type_title` | `EventDef.Type`, `"time_trial"` / `"stunt_session"` / `"grind"` / `"delivery"`, `"Time trial"` ... |
| `min_level`, `locked` | rider level needed, and whether the rider is below it |
| `best`, `best_text`, `best_tier` | 0.0 and `"--"` when there is no finish |
| `medal`, `medal_name` | `EventDef.Medal` (0 none, 1 bronze, 2 silver, 3 gold), `"GOLD"` ... |
| `runs`, `finishes` | |
| `targets`, `target_texts` | `[gold, silver, bronze]` as numbers and as formatted text |
| `cash`, `xp` | `[gold, silver, bronze]` |
| `lower_is_better`, `duration_s`, `laps`, `length_m` | |
| `marker` | world position of a street ring; `Vector3.INF` for a venue event (known once the map is up: `EventDirector.marker_position`) |

In a ride (`EventDirector`, one per map, group `event_director`):

```gdscript
var d := EventDirector.find(get_tree())        # null on a map without events
d.events() -> Array[EventDef]                  # this map's
d.marker_position(id) -> Vector3               # ring, on the ground (map marker)
d.start_event(id) -> bool                      # puts the bike on the start, countdown
d.restart() -> bool                            # the running or the last event again
d.abandon()                                    # ends the run without a result (any type)
d.finish_now()                                 # score events: stop and keep the score; timed: same as abandon()
d.is_active() -> bool
d.is_locked(def) -> bool
d.state() -> Dictionary                        # {active, id, title, type, state, clock, value, gate, gates, lap, laps,
                                               #  time_left, score, pending, penalty_s, heat, target}
d.target_position() / d.target_distance()      # next gate or drop-off
d.auto_start = false                           # rings no longer start events (cutscene, tutorial)
signal event_started(def)
signal event_countdown(number)                 # 3, 2, 1, 0 = GO
signal event_checkpoint(index, total, time, delta_best)   # delta_best NAN without a best
signal event_finished(def, result)             # result: value, time, medal, tier, splits, score, combos, grinds,
                                               #   penalty_s, heat_s, peak_heat, crashes, best_before, medal_before, new_best, new_medal, cash, xp, mode
signal event_failed(def, reason)               # &"time_limit", &"left_event", &"busted", &"abandoned", &"restart"
signal prompt_changed(text)                    # the ring prompt ("" = away from every ring)
EventDirector.reason_text(reason) -> String
```

`start_event()` returns false while another event runs, for an event of
another map, a locked one, or before the map's venues exist; the shell's
`EventsAdapter.start_pending` already retries.

The HUD (`EventHud`, in the director's own CanvasLayer, layer 2) is separate from
`game/ui`; `director.hud.visible = false` hides it, `director.hud.texts()`
returns what it shows.

## Hooking a map up

`MapGameplay` calls `EventDirector.attach_to_session(session, self)` (after
`ShellRide.attach`); the testbed calls `EventDirector.attach(self, &"testbed",
bike, {...})`. Both return null when the map has no events. The director
needs the bike; everything else is optional and degrades: without a
`StuntScorer` score events score nothing, without a pursuit there is no heat
penalty, a venue that is not on the map hides its events (no ring, absent from
`events()`), a rail spot that is not there still starts (the timer just runs
out).

### The foam pit scores

`StuntScorer.catch_flight(pay := false, grade := &"sketchy") -> int` is the
public method for a soft catch (it did not exist: the testbed reached into the
scorer's flight). `pay = false` drops the flight as before (free riding: a
foam landing scores nothing and breaks nothing). `pay = true` ends the flight
as a landing of the given grade, so the air, flips and spins of the flight
join the combo; it returns the number of stunts scored.
`StuntDetector.soft_catch()` is the detector half.

During a stunt session with `foam_counts` the director sets the meta `scores`
on every node of the group `foam_pit`; the testbed's pit calls
`catch_flight(true)` while it is set. A new pit only has to join the group and
do the same.

## Adding an event

1. Add a row to `EVENTS` in `game/events/tools/event_author.gd` and run it:

   ```
   tools/godot --headless --path game -s res://events/tools/event_author.gd [-- --only=<id prefix>] [--dry]
   ```

   It writes `game/data/events/<id>.tres`. Street routes are computed on the
   map's road graph through the row's waypoints (car lanes, lane changes as
   24 m diagonals), simplified, and the ring is put on the nearest footpath.
   Venue events name `venue` / `layout` and place the ring relative to the
   layout's spawn. Targets and references that are already in the file are
   kept.
2. Measure it and write the targets:

   ```
   tools/godot --headless --path game --fixed-fps 120 res://events/tools/event_measure.tscn -- --map=<map> --no-sim [--only=<prefix,...>] [--tiers=1,2,3,4] [--trace] --write
   ```
3. `tools/godot --headless --path game -s res://tests/event_logic_test.gd`
   checks every shipped definition (`EventDef.validate()`, targets backed by a
   reference, rewards, ids unique).

A definition can also be made in the editor (New Resource > EventDef) or
registered at runtime (`EventCatalog.register(def)`).

### EventDef fields

| field | |
|---|---|
| `id`, `title`, `description`, `map_id`, `type`, `order`, `min_level` | |
| `marker_position`, `marker_radius` | the ring (street events) |
| `marker_from_spawn` | venue events: ring offset in the layout's spawn frame (-Z = riding direction) |
| `start_position`, `start_yaw_deg`, `countdown_s` | where the bike is put (snapped to the ground when the run starts); venue time trials start on the layout's spawn |
| `venue_id`, `layout_id`, `laps` | course from a `VenueInfo.Layout`: its gates in order, gate 0 = start / finish |
| `route`, `checkpoint_spacing`, `gate_width`, `finish_radius` | street course: a polyline with a gate every `checkpoint_spacing` m; a delivery finishes within `finish_radius` of the route's end |
| `time_limit_s` | timed events; 0 = three times the bronze target |
| `duration_s`, `area_radius`, `foam_counts` | score events; leaving `area_radius` (0 = no limit) for more than a few seconds ends the session |
| `spot_id`, `grind_metric` | grind challenges: `&"distance"` or `&"combo"` |
| `heat_penalty_per_star_s`, `crash_penalty_s` | deliveries |
| `medals`, `medals_by_tier`, `cash`, `xp`, `repeat_share`, `discipline` | |
| `reference` | what the targets were measured from (below) |

## Medal targets are measured

`event_measure` rides every event with `EventPilot`, a scripted rider that
only uses rider inputs (the same line follower the venues use for their lap
references, `VenueAiRider`), once per bike tier, and writes

- `reference`: the measured value per tier (`"t1"` .. `"t4"`), the factors,
  the route length and notes on runs that were not usable;
- `medals_by_tier` / `medals`: reference x factor.

| event | gold | silver | bronze | |
|---|---|---|---|---|
| time trial on a venue | 0.97 r | 1.08 r | 1.25 r | the venues' own lap rule |
| time trial on the street | 1.00 r | 1.12 r | 1.30 r | |
| delivery | 1.05 r | 1.20 r | 1.45 r | reference without traffic; traffic is the event |
| stunt session | 1.50 r | 1.00 r | 0.50 r | the rider repeats the session's one trick |
| stunt session, rider only laps the venue | 4.00 r | 2.50 r | 1.50 r | plain air off the jumps, no trick, no combo |
| grind, distance | 0.90 r | 0.60 r | 0.30 r | |
| grind, combo | 1.20 r | 0.80 r | 0.40 r | |

Times are rounded up to 0.1 s, scores down to 5 XP, metres down to 0.5 m.
Street references are ridden with `--no-sim` (no traffic, no police).

What the scripted rider is and is not:

- **Time trials and deliveries**: it follows the route (street) or the
  layout's racing line (venue) with speeds planned from lateral and braking
  limits. On the street it is deliberately careful with the two big bikes
  (`EventPilot.STREET_HINTS`, `STREET_THROTTLE`): they endo under hard braking
  on Oran Park's slopes and spin up out of slow corners, so their street
  references are only a little faster than tier 2's. A good player on a tier 4
  bike will find street gold easy.
- A timed run with a crash, or where the rider stood still and had to be put
  back on its line, is **not used** for tiers 2 to 4: that tier is judged on
  the tier below. For tier 1 (nothing below it) the slow run is kept as a
  lenient reference and the reference notes say so.
- **Stunt sessions**: wheelies on the street (roll, lift, hold the balance
  point with throttle and rear brake, set down, let the combo bank, again);
  backflips into the foam on the testbed; on the MX track it only rides laps.
  It could not hold a wheelie on the tier 1 bike (it comes up at walking pace
  and stalls), so there is no measured tier 1 reference for the two sessions
  on the maps. Their tier 1 rows are **estimated**, set low on purpose so the
  starter bike has a medal within reach, and should be replaced when someone
  has ridden them:

  | event | tier 1 gold / silver / bronze | how it was estimated |
  |---|---|---|
  | `tokyo_street_session` | 105 / 70 / 35 XP | a quarter of tier 2 (425 / 285 / 140); the level of the testbed foam session, which the scripted rider does reach on the starter bike (76 XP). Bronze is one small stunt. |
  | `oran_mx_session` | 30 / 20 / 10 XP | tier 2's lapping score (14 XP) scaled by the starter bike's lap pace on that track (2:34 against 3:26, and smaller jumps: about 0.6), times the same 4 / 2.5 / 1.5, rounded down |

  The `reference.notes` of both files say "ESTIMATED"; `reference.t1` stays 0
  (nothing was measured).
- **Grind challenges**: the bike is placed on the head of the rail at 9 m/s
  and grinds it to the end. The approach is not ridden (the grind tests cover
  hopping on). The distance reference is therefore close to the rail's
  length, and the gold target is 90 % of it. The combo event's reference is
  the two grinds the script gets into one combo; gold (1.2 r) needs something
  linked in.
- With traffic the scripted rider does not look at lights or cars. The
  delivery was run with traffic and police on Tokyo to check that heat
  arrives on the clock and that a bust ends the run (it reached four stars and
  was busted after 95 s); a reference with traffic would measure the script,
  not the event.

## The shipped events

Generated by `events/tools/event_table.gd`.

### Testbed

| id | title | type | course | rider level | reference (scripted rider, tier 1 / 2 / 3 / 4) | gold / silver / bronze on tier 2 | pays (gold / silver / bronze) |
|---|---|---|---|---|---|---|---|
| `testbed_strip_sprint` | Strip Sprint | Time trial | 280 m | 1 | 0:25.70 / 0:16.09 / 0:12.76 / 0:11.00 | 0:16.10 / 0:18.10 / 0:21.00 | $200 / $90 / $40, 300 / 140 / 60 XP |
| `testbed_foam_session` | Foam Pit Session | Stunt session | 60 s | 1 | 76 XP / 74 XP / 81 XP / 74 XP | 110 XP / 70 XP / 35 XP | $300 / $120 / $50, 500 / 220 / 90 XP |
| `testbed_plaza_grind` | Long Bar | Grind challenge | pump_plaza_longbar_01, distance, 60 s | 1 | 31.4 m / 31.4 m / 31.4 m / 31.4 m | 28.0 m / 18.5 m / 9.0 m | $250 / $100 / $40, 400 / 180 / 70 XP |
| `testbed_courier` | Test Parcel | Delivery | 284 m | 1 | 0:25.55 / 0:16.00 / 0:12.69 / 0:10.95 | 0:16.80 / 0:19.20 / 0:23.20 | $200 / $90 / $40, 300 / 140 / 60 XP |

### Tokyo

| id | title | type | course | rider level | reference (scripted rider, tier 1 / 2 / 3 / 4) | gold / silver / bronze on tier 2 | pays (gold / silver / bronze) |
|---|---|---|---|---|---|---|---|
| `tokyo_cross_town` | Cross-Town Sprint | Time trial | 1372 m | 1 | 2:06.12 / 1:34.89 / 1:30.43 / 1:29.34 | 1:34.90 / 1:46.30 / 2:03.40 | $900 / $380 / $150, 1300 / 560 / 220 XP |
| `tokyo_station_loop` | Station Loop | Time trial | 663 m x 2 laps | 1 | 2:21.60 / 1:48.03 / 1:45.67 / 1:46.08 | 1:48.10 / 2:01.00 / 2:20.50 | $1100 / $450 / $180, 1500 / 650 / 250 XP |
| `tokyo_street_session` | Main Street Session | Stunt session | 60 s | 1 | - / 285 XP / 378 XP / 563 XP | 425 XP / 285 XP / 140 XP | $800 / $340 / $130, 1200 / 520 / 200 XP |
| `tokyo_kerb_grind` | Kerbside Bar | Grind challenge | street_flatbar_01, distance, 60 s | 1 | 10.0 m / 10.0 m / 10.0 m / 10.0 m | 8.5 m / 5.5 m / 2.5 m | $500 / $210 / $80, 800 / 350 / 140 XP |
| `tokyo_ledge_combo` | Ledge Line | Grind challenge | street_ledge_01, combo, 60 s | 1 | 198 XP / 198 XP / 228 XP / 198 XP | 235 XP / 155 XP / 75 XP | $600 / $250 / $100, 900 / 400 / 150 XP |
| `tokyo_courier` | Rush Parcel | Delivery | 1669 m | 1 | 3:10.11 / 2:32.78 / 2:32.97 / - | 2:40.50 / 3:03.40 / 3:41.60 | $1000 / $420 / $160, 1400 / 600 / 230 XP |

### Oran Park

| id | title | type | course | rider level | reference (scripted rider, tier 1 / 2 / 3 / 4) | gold / silver / bronze on tier 2 | pays (gold / silver / bronze) |
|---|---|---|---|---|---|---|---|
| `oran_pump_laps` | Pump Track: Three Laps | Time trial | pump_track / main x 3 laps | 1 | 1:37.78 / 1:29.06 / 1:27.71 / 1:27.07 | 1:26.40 / 1:36.20 / 1:51.40 | $500 / $210 / $80, 800 / 350 / 140 XP |
| `oran_circuit_lap` | Ironbark Hot Lap | Time trial | race_circuit / main | 1 | 2:26.76 / 1:45.49 / 1:30.89 / 1:25.94 | 1:42.40 / 1:54.00 / 2:11.90 | $1800 / $750 / $300, 2200 / 950 / 380 XP |
| `oran_mx_lap` | Red Gum Moto | Time trial | mx_track / main | 1 | 3:26.34 / 2:34.56 / 2:21.35 / 2:06.13 | 2:30.00 / 2:47.00 / 3:13.20 | $1600 / $680 / $270, 2000 / 860 / 340 XP |
| `oran_mx_session` | Red Gum Air Time | Stunt session | mx_track / main, 90 s | 3 | - / 14 XP / 45 XP / 52 XP | 55 XP / 35 XP / 20 XP | $1400 / $600 / $230, 1800 / 780 / 300 XP |
| `oran_town_sprint` | Town Centre Sprint | Time trial | 1518 m | 1 | 2:41.58 / 2:04.42 / 2:04.46 / - | 2:04.50 / 2:19.40 / 2:41.80 | $1000 / $420 / $160, 1400 / 600 / 230 XP |
| `oran_plaza_grind` | Plaza Long Bar | Grind challenge | pump_plaza_longbar_01, distance, 75 s | 1 | 31.4 m / 31.4 m / 31.4 m / 31.4 m | 28.0 m / 18.5 m / 9.0 m | $600 / $250 / $100, 900 / 400 / 150 XP |
| `oran_courier` | Northside Parcel | Delivery | 2530 m | 2 | 4:50.38 / 3:27.38 / - / - | 3:37.80 / 4:08.90 / 5:00.80 | $2200 / $920 / $360, 2600 / 1100 / 440 XP |

"-" = no usable run on that tier (see above). The MX session's row is what
lapping without tricks scores; its targets are 4 / 2.5 / 1.5 times that. The
two stunt sessions have estimated tier 1 targets (105 / 70 / 35 XP and
30 / 20 / 10 XP, see "What the scripted rider is and is not").

## Cost

Measured inside `EventDirector._physics_process` and `EventHud._process`
(`game/tests/event_perf_test.tscn`, mini PC, headless, testbed, scripted
rider; budget 50 us per frame with an event active):

| state | director, us per physics tick | HUD, us per frame | total |
|---|---|---|---|
| no event, 4 rings | 1.4 | 0.0 | 1.4 |
| time trial | 10.5 | 4.0 | 14.5 |
| stunt session | 6.5 | 4.3 | 10.8 |
| grind challenge | 5.6 | 4.2 | 9.8 |
| delivery | 8.7 | 4.2 | 12.9 |

(Run alone. With two other map loads on the machine the same test read 4.7 us
idle and 28 to 38 us active, the HUD then still at 20 text updates a second.)

Idle, the director looks for the nearest ring every 6 physics ticks and the
HUD does not process at all. In a run the director costs one gate test, the
clock and, ten times a second, heat / area checks; the HUD rebuilds its texts
ten times a second and assigns only those that changed. Not in these numbers:
the engine's own cost of redrawing a Label whose text changed (the clock, ten
times a second), and the ring / gate meshes (unshaded, no shadows; three
draw calls per visible ring, two frames for the gates).

## Tests

| suite | what |
|---|---|
| `event logic` | headless, no scene: course gates, the run state machine of every type, penalties, records, pay rules, save and reload, every shipped definition |
| `event ride` | testbed, no map data: a ring start by riding in, countdown hold, one scripted ride-through per event type (foam landings scoring), HUD texts, pay through Wallet / RiderProgression, bests in the save file, abandon |
| `event ride tokyo`, `event ride oran` | the same over every event of the map (`--no-sim`); Oran Park skips itself without its data |
| `event ride traffic` | the Tokyo delivery with traffic and police |
| `event online` | two events while connected to a dedicated server |
| `event perf` | the cost above |

Tools: `events/tools/event_author.gd` (definitions), `event_measure.tscn`
(references and targets), `event_table.gd` (the tables above),
`event_shots.tscn` (rendered screenshots of rings, countdown, run, result).
`EventRig` (`events/event_rig.gd`) opens a map the way the game does for all
of them.

## Known gaps

- The scripted references of tier 3 and 4 on the street are conservative,
  tier 1 has lenient rows on three events and estimated ones on the two stunt
  sessions (table above).
- The MX stunt session's targets come from a rider that does no tricks.
- The two Tokyo grind events put the bike at the kerb of the street, in line
  with the rail (the footpath plaza is too short for a run-up); their rings
  are on the footpath.
- Event bests are not shared online (needs a protocol change, above).
- Standalone venue scenes (`venues/*.tscn` run on their own) have no
  director; the events of a venue are on the map that contains it.
