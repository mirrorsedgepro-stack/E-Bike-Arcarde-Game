# Stunts, combos, XP and cash

Every stunt is detected from the bike's telemetry, the rider's limb state and
the grind controller's state. Nothing is a canned button animation. What a
stunt pays follows one formula whose numbers all live in `res://data/stunts/`.

| File | Role |
|---|---|
| `stunt_definition.gd` | `StuntDefinition` (Resource): one stunt of the catalog. |
| `stunt_tuning.gd` | `StuntTuning` (Resource): every multiplier, the level curve, mastery, titles, dealership gates, support stunts. |
| `../data/stunts/stunt_source.gd` | `StuntSource`: **the one source table** (stunts + tuning). Edit numbers here. |
| `gen_stunt_catalog.gd` | Writes `../data/stunts/<id>.tres` + `stunt_tuning.tres` from the source table; `-- --check` compares. |
| `../data/stunts/*.tres` | The generated catalog the game loads. |
| `stunt_catalog.gd` | `StuntCatalog`: loads the `.tres` files, lookup by id / detector event, pushes thresholds into the detector. |
| `stunt_detector.gd` | `StuntDetector` (RefCounted). Pure logic: telemetry in, stunt events out. |
| `stunt_scoring_engine.gd` | `StuntScoringEngine` (RefCounted). Pure: the formula, freshness, the unbanked pot, bank / bail. |
| `stunt_scorer.gd` | `StuntScorer` (Node, group `stunt_scorer`). Runs the detector, feeds the engine, pays `Wallet` and `RiderProgression`. |
| `combo_bank_validator.gd` | `ComboBankValidator` (RefCounted). Server-side plausibility check of a banked combo. |
| `stunt_table.gd` | `StuntTable`: stunt id constants and display names only. |
| `../economy/rider_progression.gd` | `RiderProgression`: level, mastery tracks, titles, gates, save section. |
| `../ui/stunt_hud.gd` | `StuntHud`: live trick, multiplier, freshness, pot, landing stamp, level / XP bar, toasts. |

Where the paths of the design brief landed: `res://scripts/stunts/stunt_detector.gd`
is `res://stunts/stunt_detector.gd` (the existing detector, extended);
`res://scenes/ui/stunt_hud.tscn` is `res://ui/stunt_hud.gd` (the existing
code-built HUD, extended); `stunt_definition.gd`, `stunt_scoring_engine.gd`
and the validator are in `res://stunts/`; the catalog is `res://data/stunts/*.tres`.

## Changing numbers

```
edit game/data/stunts/stunt_source.gd
tools/godot --headless --path game -s res://stunts/gen_stunt_catalog.gd            # rewrite the .tres files
tools/godot --headless --path game -s res://stunts/gen_stunt_catalog.gd -- --check # exit 1 if they differ
```

`stunt_scoring_test.gd` fails when the `.tres` files and the source table differ.

## Catalog (18 definitions for the 17 rows of the design table)

Backflip and frontflip are separate definitions (difficulty 9 and 10, same
pay) because the detector tells them apart and freshness should too.

| id | Name | Tier | Category | Diff | XP | Cash | Detected when |
|---|---|---|---|---|---|---|---|
| `wheelie` | Standard Wheelie | 1 | balance | 2 | 25 /s | $10 /s | rear wheel only, pitch >= 25 deg, > 10 km/h (seconds at 12 o'clock are paid there instead) |
| `manual` | Manual (Coaster) | 1 | balance | 3 | 40 /s | $15 /s | the same with the throttle shut (< 2 %) for >= 80 % of it |
| `one_footer` | One-Footer | 1 | leg | 2 | 80 | $30 | rider trick `one_footer` completed in a flight of >= 0.4 s |
| `grind_5050` | 50-50 Peg Grind | 1 | grind | 3 | 60 /s | $25 /s | grind controller: stance `fifty_fifty`, roll error <= 15 deg |
| `stoppie` | Stoppie / Rolling Endo | 2 | balance | 4 | 65 /s | $25 /s | front wheel only, rear lifted >= 25 deg, rolling (also event `nose_wheelie`) |
| `no_footer` | No-Footer / Can-Can | 2 | leg | 4 | 160 | $65 | rider trick `no_footer` or `can_can`, flight >= 0.5 s |
| `leg_out_drift` | Leg-Out Flat-Track Drift | 2 | cornering | 4 | 75 /s | $30 /s | slip angle > 18 deg on dirt / gravel / hardpack with the rider's leg out, >= 0.5 s |
| `grind_feeble` | Feeble / Smith Grind | 2 | grind | 5 | 110 /s | $45 /s | grind controller: stance `feeble` or `smith`, roll error <= 20 deg |
| `twelve_oclock` | 12-O'Clock Scrape Wheelie | 3 | balance | 6 | 120 /s | $50 /s | pitch >= 72 deg, scrape bar on a hard surface, rear brake applied >= 10 % of the time |
| `nac_nac` | Nac-Nac / Heel-Clicker | 3 | leg | 6 | 300 | $120 | rider trick `nac_nac` or `heel_clicker`, flight >= 0.8 s |
| `whip` | Motocross Whip | 3 | air | 6 | 280 | $110 | yaw or roll > 55 deg in the air, both back inside 15 deg at touchdown |
| `rail_transfer` | Kinked / Down-Rail Transfer | 3 | grind | 7 | 350 | $140 | a grind that crosses a segment / kink, or arrives from another rail without touching down, held 0.15 s |
| `scrub` | Pro MX Scrub | 4 | air | 8 | 500 | $200 | roll > 55 deg within 0.25 s of the lip, apex <= 80 % of what the lip's vertical speed predicts, >= 85 % of the take-off speed kept |
| `superman` | Superman / Seat-Grab | 4 | leg | 8 | 550 | $220 | rider trick `superman` or `seat_grab`, flight >= 1.3 s |
| `spin_360` | 360 Spin | 4 | air | 8 | 600 | $240 | >= 340 deg of integrated yaw, heading within 20 deg of the travel vector at touchdown |
| `backflip` | Backflip | 5 | air | 9 | 950 | $400 | >= 330 deg of integrated pitch (nose up), landed within 30 deg of the slope; x rotations |
| `frontflip` | Frontflip | 5 | air | 10 | 950 | $400 | the same, nose down |
| `combo_finisher` | Combo Finisher | 5 | hybrid | 10 | 1200+ | $500+ | added at the bank when the combo holds stunts of >= 3 categories; x (1 + 0.25 per extra category) |

Support stunts (in `stunt_tuning.tres`, small pay, no combo credit): `air`
(20 XP/s, flight >= 0.4 s), `spin` (a 180, 120 XP), `drift` (power slide,
30 XP/s), `burnout` (10 XP/s, 6 s cap). `scrape` and the old `clean_landing`
are still detected / reported but no longer pay.

Thresholds are `params` of each definition (`StuntCatalog.configure_detector`
copies them into the detector's public vars).

## Formula

```
XP   = base_xp   x units x M_landing x M_combo x M_mode_xp   x M_bike x M_risk x M_freshness
cash = base_cash x units x M_landing x M_combo x M_mode_cash x M_bike x M_risk x M_freshness
```

`units` = 1, a count (double flip = 2) or the qualifying seconds.

- **M_landing** (air stunts; ground stunts are 1.0): `STOMPED` 1.5 - within
  8 deg of the landing slope, both wheels inside 0.25 s, no bottom-out, not
  hard, feet back on the pegs >= 0.12 s before touchdown; `CLEAN` 1.0;
  `SKETCHY` 0.5 (any flaw: hard, bottom_out, bounce, sideways, leaned,
  one_wheel, late_feet); bail / crash 0 **and the whole unbanked combo is lost**.
  Air stunts wait for the landing verdict before they enter the pot.
- **M_combo**: 1.0 + 0.5 per further distinct stunt inside the 2.5 s grace
  window, capped at 5.0, plus 0.25 per flow transition between ground, air
  and rail stunts (flow capped at +1.0). Applied to the whole pot at the bank.
- **M_freshness**: 1.0, 0.65, 0.35, 0.15 for consecutive repeats of the same
  stunt; back to 1.0 once 2 other distinct stunts were performed. Per
  session, not per combo. Variants of one row share it.
- **M_mode**: `handling_mode` `&"realistic"` `[SIM]` 1.5 XP / 1.0 cash;
  `&"arcade"` `[ARCADE]` 1.0 XP / 2.5 cash.
- **M_bike** (garage tier of the bike): tier 1 x1.4 on air stunts; tier 2
  x1.0; tier 3 x1.15; tier 4 flagship x1.25 on balance stunts, x1.0 on air.
- **M_risk**: +0.25 per heat level while the police have line of sight
  (x2.25 at heat 5); wet asphalt x1.25. A traffic near miss (< 1.2 m at
  > 40 km/h) is a flat +150 XP bonus in the pot, not multiplied.

- **M_style** (wheelie stances, low pay): `StuntTuning.style_modifiers` -
  `foot_drag` 1.10, `knee_knock` 1.10, `knee_to_knee_hop` 1.15,
  `side_saddle` 1.20, `seat_stander` 1.25. It only touches per-second stunts
  of `style_category` (`balance`: wheelie, manual, 12 o'clock) and is
  time-weighted: `1 + sum((m - 1) x seconds in that stance) / paid seconds`,
  counting only while the rig's `get_stance_state()` is held (phase 2) for at
  least `style_min_hold_s` (0.3 s), capped at the largest table value. Not in
  the two lines above because it is 1.0 for everything else; the breakdown
  has `style`, `describe()` prints `x style 1.20` when it is not 1, the
  detail of `stunt_scored` has `style`, `style_id`, `style_seconds`, and
  `StuntScorer.get_state()` has the live `style` / `style_id` for a HUD.
  `ComboBankValidator` allows the largest style multiplier on those stunts
  (per-second rate and `max_xp_per_second()`), nothing on any other.

`StuntScoringEngine.compute()` returns the breakdown (every factor, XP and
cash); `stunt_scored`'s `detail.breakdown` carries it, and
`StuntScoringEngine.describe(b)` prints it:

```
Motocross Whip: 280 x landing 1.50 x combo 2.00 x mode 1.50 x bike 1.40 x risk 1.88 x fresh 0.65 = 2150 XP / $563
```

## Hook-up

```gdscript
var scorer := StuntScorer.new()      # finds player_bike / player_rider by group, both optional
add_child(scorer)
hud_canvas_layer.add_child(StuntHud.new())   # finds the scorer by group, or hud.set_scorer(scorer)
```

The scorer reads `get_telemetry()`, `global_transform`, `linear_velocity`,
`throttle`, `rear_brake`, `front_brake` from the bike, `get_trick_state()` /
`bailed` from the rider, `get_grind_state()` from the grind controller,
`get_pursuit_view()` (`heat`, `seen`) from the node in group `pursuit_client`
and the bike's garage tier (meta `garage_bike_id`, else the garage's active
bike). All optional. It is `PROCESS_MODE_PAUSABLE`.

Cost: 5-8.5 us per 120 Hz tick for detector + scorer (`stunt_perf_test.gd`).

## API

```gdscript
# StuntScorer
var handling_mode: StringName            # &"realistic" / &"arcade" (HandlingControl sets it)
var banking_blocked: bool                # pursuit hold
var award_progression := true            # false for scorers of remote players / tests
var heat_override := -1                  # tests / servers: >= 0 replaces the pursuit view
var police_los_override := -1            # -1 = read the pursuit view, 0 / 1
var bike_tier_override := 0              # 1..4 replaces the garage lookup
var detector: StuntDetector
var engine: StuntScoringEngine
var catalog: StuntCatalog
func get_state() -> Dictionary   # combo_score (XP before M_combo), multiplier, combo_time_left, active, last_banked,
                                 # combo_active, bonus_cash, combo_grace, pending_cash, pending_xp, stunt_count,
                                 # freshness (of the live stunt), mode_tag, distinct, flow, last_banked_xp, held
func get_multiplier() -> float
func is_combo_active() -> bool
func add_unbanked_bonus(id: StringName, cash: int) -> void
func bank_now(payout_multiplier := 1.0) -> int
func forfeit(reason: StringName = &"forfeit") -> int
func report_near_miss(speed: float, distance: float) -> bool
func get_bike_tier() -> int
func get_last_summary() -> Dictionary        # what the last bank paid (see "Server validation")
func get_last_landing_grade() -> StringName  # &"stomped" / &"clean" / &"sketchy" / &"crash"
func get_last_grinds() -> Array[Dictionary]  # grinds of the last banked combo
func get_stats() -> Dictionary               # SaveGame section "stats"
signal stunt_scored(id, points, detail)      # points = XP before M_combo; detail.stunt / xp / cash / breakdown
signal stunt_rejected(id, reason)            # detected but not paid (&"air_too_short", ...)
signal combo_started
signal combo_banked(cash, score, multiplier) # score = XP banked, multiplier = M_combo
signal combo_summary(summary)                # after combo_banked
signal combo_lost(score, reason)             # score = XP lost; crash / bail / busted
signal landing_judged(quality, detail)       # detail.grade, detail.flaws, detail.slope_error
signal bonus_added(id, cash)
signal grind_scored(spot_id, distance_m, combo_xp)   # one per grind of a banked combo

# StuntScoringEngine (pure)
func compute(def, units, landing_grade, combo, mode, tier, heat, los, wet, freshness) -> Dictionary
func add_stunt(event_id, units := 1.0, landing_grade := &"clean", wet := false) -> Dictionary
func add_bonus(id, xp, cash := 0) -> void
func bank(payout_multiplier := 1.0, duration := 0.0) -> Dictionary
func bail() -> Dictionary
func combo_multiplier() -> float ; func pot_xp() -> float ; func pot_cash(payout := 1.0) -> float
func freshness_of(stunt_id) -> float ; func finisher_due() -> bool ; func reset() -> void

# StuntDetector
func update(tel, basis, position, velocity, trick, dt, throttle := -1.0) -> void
var rear_brake, front_brake: float       # -1 = unknown (brake conditions waived)
var grind: Dictionary                    # grind controller state, see "Grinds"
signal stunt_started(id) ; signal stunt_progress(id, primary, secondary) ; signal stunt_ended(id, detail)
signal stunt_failed(id, reason) ; signal landed(quality, detail) ; signal crashed(reason) ; signal bailed(reason)
signal grind_ended(detail)
```

Stats (`SaveGame` section `"stats"`) gained `stunt_xp_total`,
`stomped_landings`, `longest_grind_m`; `best_combo_score` is now XP.

## Progression (`RiderProgression`)

`RiderProgression.instance()` is the shared object (bound to the `SaveGame`
autoload; no autoload of its own). `StuntScorer` calls `add_xp()` at every bank.

- **Level** 1-50: `XP_next = 500 x Level^1.45`.
- **Mastery tracks**, level 0-10, `400 x (L+1)^1.4` XP per level, fed by the
  stunt's category: `street_balance` (balance), `mx_air` (air, cornering),
  `freestyle_leg` (leg), `rail_spot` (grind). The combo finisher is shared
  between the tracks that took part.
- **Titles**: `[WHEELIE KING]` (street balance 10), `[SCRUB PRO]` (MX air 10),
  `[RAIL SHREDDER]` (rail 10), `[THYLACINE MASTER]` (25,000 XP banked on the
  tier 4 flagship). `active_title` is the text to show next to the name tag
  (`""` = none); `set_active_title(id)` picks among the unlocked ones.
- **Gates**: tier 1 from level 1, tier 2 from 6, tier 3 from 15, tier 4 from
  25 - enforced by `Garage` (see `game/garage/README.md`).
- Signals: `xp_gained`, `level_up(level, unlocked_text)`, `mastery_up`,
  `title_unlocked`, `changed`.
- Save: section `"progression"`, `{version: 1, xp, mastery{}, flagship_xp,
  titles[], active_title}`. A save without the section (from before
  progression) loads as level 1 with everything else intact
  (`RiderProgression.migrate`).

## Grinds

Rails, their physics and the lock belong to `game/grind`. The scorer asks the
bike, or a node of group `grind_controller` under it, for
`get_grind_state() -> Dictionary` every tick and hands it to the detector.
No provider, an empty Dictionary or `grinding == false` = not grinding.

Keys read: `grinding`, `rail_id`, `spot_id`, `material`, `kind`, `stance`
(`fifty_fifty` | `feeble` | `smith`), `speed`, `distance_m`,
`roll_error_deg`, `segments_crossed`, `transferred`.

- A grind counts after 0.25 s. Seconds pay as `grind_5050` or `grind_feeble`
  by `stance`, only while `|roll_error_deg|` is inside the stance's limit.
- `rail_transfer`: `segments_crossed` goes up, `rail_id` changes within
  0.6 s, or a grind starts with `transferred == true`; the grind must hold
  0.15 s after it.
- A grind is not air time; leaving a rail onto the ground is not a landing.
- When a combo banks, `grind_scored(spot_id, distance_m, combo_xp)` is
  emitted once per grind in it (`distance_m` = the controller's `distance_m`
  summed over the rails of the chain, else speed x time). Nothing is emitted
  for a forfeited combo.

Rails are `GrindRail3D` / `GrindRailData` of `game/grind` (docs/GRIND_RAILS.md);
the stunt system has no rail type of its own. The old `grind_rail.gd`
(`GrindRail`) and its case in `stunt_scoring_test.gd` are gone.

## Server validation (`ComboBankValidator`)

A client reports each banked combo with a reliable message:

```
submit_combo_bank(stunt_ids: Array[StringName], duration: float, mode_tag: String, claimed_xp: int, claimed_cash: int)
```

All five fields come from `combo_summary(summary)`: `summary.stunt_ids`
(catalog ids in the order performed, bonuses such as `near_miss` last),
`summary.duration` (seconds from the start of the first stunt to the bank),
`summary.mode_tag` (`"[SIM]"` / `"[ARCADE]"`), `summary.xp`, `summary.cash`.

On the server:

```gdscript
var validator := ComboBankValidator.new()
var r := validator.validate(stunt_ids, duration, mode_tag, claimed_xp, claimed_cash, {
	"heat": highest_heat_of_the_player_during_the_combo,   # server's own pursuit state, 0..5
	"bike_tier": tier_of_the_bike_in_the_session,          # 1..4, 0 = unknown
	"bonus_cash": purses_the_server_granted,               # default 0
	"cash_payout_multiplier": escape_multiplier_granted,   # default 1.0
})
if not r.ok: reject(r.reason, r.detail)       # else commit r-checked claimed_xp / claimed_cash
```

It rebuilds the most the listed stunts could have paid (best landing, the
list's own combo multiplier and freshness, per-second stunts filling the
duration, the server's heat / tier, up to 3 rotations per flip / 360) and
refuses: `empty`, `too_many_stunts` (> 96), `unknown_stunt`, `bad_mode`,
`bad_duration`, `negative_claim`, `too_fast` (< 0.15 s per stunt),
`finisher_not_earned`, `xp_too_high`, `cash_too_high`. It is a plausibility
bound, not a replay: a claim inside the bound is accepted.

## Tests

```
tools/godot --headless --path game --import
tools/godot --headless --path game -s res://tests/stunt_scoring_test.gd      # catalog, formula, validator
tools/godot --headless --path game -s res://tests/progression_test.gd        # levels, mastery, titles, save, garage gates
tools/godot --headless --path game -s res://tests/stunt_logic_test.gd        # detector + scorer + HUD, synthetic telemetry
tools/godot --headless --path game -s res://tests/stunt_perf_test.gd         # us per tick
tools/godot --headless --path game --fixed-fps 120 res://tests/stunt_ride_test.tscn          # wheelie + jump, real physics
tools/godot --headless --path game --fixed-fps 120 res://tests/stunt_catalog_ride_test.tscn  # one scenario per stunt, real physics
tools/godot --headless --path game --fixed-fps 120 res://tests/air_stunt_ride_test.tscn -- --n=8   # air stunts, both modes, success rates
```

### What real physics produces today

Scripted rider inputs only (throttle, brakes, bars, body stick, crouch, trick
requests) with the tier 4 bike, native core v3. Ground stunts on the testbed
strips, air stunts on the testbed JUMP LINE (`Testbed.JUMPS`) flown by
`tests/air_stunt_pilot.gd`. "n/8" = paid by the stunt layer in 8 attempts with
the entry speed jittered +-0.3 m/s and the lane +-0.2 m
(`tests/air_stunt_ride_test.tscn -- --n=8`); every stunt is also ridden once
in `stunt_catalog_ride_test` (all rows below are REQUIRED there).

| Stunt | Realistic | Arcade | Jump / place | How |
|---|---|---|---|---|
| wheelie, manual, 12 o'clock scrape, stoppie | real physics | - | asphalt strip | throttle / rear brake on the balance point; stoppie = lever 0.85-0.95 with the weight forward |
| leg-out drift | real physics | - | gravel strip | slip angle held between 18 and 55 deg; past 72 deg it is a spin-out and the whole slide is void |
| air, one-footer / no-footer | real physics | - | kicker | |
| whip | 8/8 | 8/8 | LARGE at 13 m/s (R), MEDIUM at 12 m/s (A) | R: countersteer flick 1.9 m before the lip, body stick held to the side until 57 deg of roll, then opposite stick; the wheels' gyroscopic effect swings the bike out and back in about 1.5 s. Below 12.7 m/s it lands short and crashes. A: side stick lays the bike over, letting go brings it back |
| backflip | 8/8 | 8/8 | FLIP RAMP at 10.5 m/s | R: stick back 0.3 s before the lip, throttle pinned for the last 2 m and in the air (Race map), tucked (crouch) to 250 deg, then open and set the pitch with throttle / rear brake. 9.5 m/s entry: 0/4 (lands flat on the nose). A: stick back |
| frontflip | 8/8 | 8/8 | FLIP RAMP at 13.2 m/s (R), 10.5 (A) | R: stick forward over the lip, both brakes in the air, tucked; throttle stops the rotation. Needs 13 m/s: at 10.5-12.5 it comes round 290-370 deg and crashes. A: stick forward |
| scrub | 0/8 (70 other techniques tried: 0) | 7/8 | MEDIUM at 12 m/s | A: side stick from 3 m before the lip, opposite stick after 0.25 s. R: the bike only reaches about 38 deg of lay-over inside the 0.25 s window (55 needed) |
| 360 | 0/8 | 8/8 | LARGE at 15 m/s | A: bars spin the bike flat (5.6 rad/s), let go at 300 deg. R: body english is momentum-conserving, there is nothing to spin against |
| 50-50 / feeble | real physics | - | testbed flat bar | dropped onto the start of the rail at 8 m/s (as the grind tests do), not a ridden approach |
| nac-nac / superman with their full air time | not ridden | not ridden | LARGE gives 1.9 s | superman needs 1.3 s; the rider test covers it on the kicker in Arcade (peg snap) |
| rail transfer, combo finisher | synthetic only | | | |

Detector changes that came with this (measured, not tuned to pass):

* A flip counts by how often the bike went round, not by 330 deg of rotation
  in the air: off a 58 deg lip onto a 42 deg landing a clean backflip turns
  about 260 deg in the air and a frontflip about 440 (`landed_flip_rotations`,
  at least `flip_min_air_angle` = 240 deg of real rotation).
* Scrub reference: the highest vertical speed of the last 0.3-0.6 s on the
  ground (`scrub_vy_window`), kept across a wheel-light hop on the face. The
  old fast decay made "expected apex" equal to the actual one. On the MEDIUM
  lip a straight jump reaches 0.64 of that reference and a scrub 0.43-0.55, so
  the 55 deg lay-over inside the window is what really separates the two.
* Leg-out drift: `drift_pay_max_angle` 55 deg, `drift_spin_angle` 72 deg
  (`stunt_failed(leg_out_drift, spun_out)`, detail key `spun_out`).
* `StuntDetector.last_air`: what the last flight measured (for coaching
  prompts): apex ratio, early / max / end roll and yaw, flip, spin, slope error.

## Hooks for other systems

- **Time trials / venue purses**: `add_unbanked_bonus(&"time_trial", purse)`
  then `bank_now()` at the finish line, or let it ride in the combo.
- **Pursuit hold**: set `banking_blocked = true` while heat > 0; on escape
  `bank_now(escape_multiplier)`, on bust `forfeit(&"busted")`.
- **Traffic**: call `report_near_miss(speed, clearance)` per pass.
- **Name tags**: `RiderProgression.instance().active_title`.
