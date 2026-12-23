# Stunts, combos and cash

| File | Role |
|---|---|
| `stunt_detector.gd` | `StuntDetector` (RefCounted). Pure logic: telemetry in, stunt events out. All thresholds are public vars. |
| `stunt_table.gd` | `StuntTable` (Resource). Every scoring number and the points formulas (`points_for`). |
| `stunt_scorer.gd` | `StuntScorer` (Node, group `stunt_scorer`). Runs the detector, owns the combo pot, pays `Wallet`. |
| `../ui/stunt_hud.gd` | `StuntHud` (Control). Combo panel, banked / lost popup, cash readout. |
| `../tests/stunt_logic_test.gd` | Synthetic-telemetry test of all of the above (25 cases). |
| `../tests/stunt_ride_test.tscn` | Real physics: Apex wheelie + kicker jump on the testbed. |

## Hook-up

```gdscript
var scorer := StuntScorer.new()      # finds player_bike / player_rider by group, both optional
add_child(scorer)
hud_canvas_layer.add_child(StuntHud.new())   # finds the scorer by group, or hud.set_scorer(scorer)
```

Nothing else is needed. The scorer reads `get_telemetry()`, `global_transform`,
`linear_velocity` and (if present) `throttle` from the bike and
`get_trick_state()` / `bailed` from the rider. It is `PROCESS_MODE_PAUSABLE`.

Tests:

```
tools/godot --headless --path game --import
tools/godot --headless --path game -s res://tests/stunt_logic_test.gd
tools/godot --headless --path game --fixed-fps 120 res://tests/stunt_ride_test.tscn [-- --trace]
```

## Stunts

| Id | Detected when | Measured (`detail` keys) | Points (defaults) |
|---|---|---|---|
| `wheelie` | rear down, front up, pitch > 10°, > 1 m/s, for ≥ 0.3 s | `distance`, `duration`, `max_angle`, `avg_angle`, `balance_time` (55–70°), `twelve_time` (≥ 75°), `scrape_distance`, `coast_fraction` | `distance × 2 × band(avg_angle)` + 15/s balance + 40/s twelve o'clock. Band: < 30° ×0.6, 30–55° ×1.0, 55–70° ×1.6, > 70° ×2.0. Under 3 m scores nothing |
| `manual` | a wheelie with throttle < 0.05 for ≥ 80 % of its time (needs the bike's `throttle`) | as wheelie | wheelie points × 1.5 |
| `scrape` | `tail_contact` during a wheelie at ≥ 2.8 m/s scrape speed | `distance`, `duration` | 20 + 6/m (from 1 m) |
| `stoppie` | front down, rear up, pitch < −8°, > 0.5 m/s, ≥ 0.3 s, braking (> 2 m/s² decel) at least half the time | `distance`, `duration`, `max_angle`, `brake_fraction` | 40 + 8/m + 2 per degree of peak above 10° |
| `nose_wheelie` | same, but coasting on the front wheel | as stoppie | stoppie points × 1.5 |
| `air` | both wheels off for ≥ 0.25 s (shorter is ignored entirely) | `air_time`, `height` (above take-off), `distance`, `takeoff_speed` | 80/s + 15/m height + 1/m distance, from 0.4 s |
| `backflip` / `frontflip` | body-axis pitch rotation in the air reaches a full turn (330° counts) | `rotations`, `quarter_turns`, `degrees` | 600 / 750 per rotation, each extra rotation +50 % |
| `spin` | body-axis yaw rotation ≥ 180° (155° counts) | `half_turns`, `degrees`, `direction` | 150 per 180°, each extra half +25 % |
| `whip` | heading ≥ 20° off the flight path in the air, back within 10° at touchdown | `max_angle`, `max_lean` | 80 + 4 per degree above 20° (to 90°) |
| `scrub` | ≥ 35° of roll within 0.45 s of take-off, ≤ 15° at touchdown, take-off ≥ 6 m/s, apex ≤ 0.12 m per m/s of take-off speed | `max_lean`, `height`, `flatness` | 120 + 5 per degree above 35° + 100 × flatness |
| rider tricks | trick state leaves idle in the air (or in a wheelie), reaches ≥ 0.6 extension, and returns to idle before touchdown | `hold_time`, `extension`, `in_wheelie`, `air_variety` | base × (1 + hold s, capped 2 s) × extension; ×0.6 in a wheelie. Bases: one_footer 60, no_footer 100, can_can 120, nac_nac 150, heel_clicker 200, seat_grab 260, superman 350 |
| `burnout` | rear slip ratio > 0.5 below 3.5 m/s, both wheels down, ≥ 0.5 s | `duration` | 15/s (max 6 s) |
| `drift` | \|drift_angle\| > 12° above 4 m/s, both wheels down, ≥ 0.5 s | `distance`, `duration`, `max_angle`, `avg_angle`, `on_dirt`, `leg_out_fraction` | 3/m × (avg angle / 20°), ×0.8 on loose ground |
| `leg_out_drift` | a drift with the rider's `leg_out` ≥ 0.5 for half of it | as drift | drift points × 1.4 |
| `near_miss` | `report_near_miss(speed, distance)` with ≥ 8 m/s and ≤ 1.5 m | `speed`, `distance`, `closeness` | (50 + 3 per m/s above 8) × (1 + closeness) |
| `clean_landing` | landing verdict CLEAN after a scored flight | landing detail | 50 + 20 % of the points scored in that flight |

Whip and scrub are exclusive (scrub wins); a spin suppresses the whip.
A stunt survives its condition dropping out for up to 0.15 s (`gap_grace`), so
a wheel skipping over a lip neither splits a wheelie nor starts an air.

**Landing verdict** (0.4 s after touchdown of a real flight): CLEAN when none
of these flaws apply, otherwise SKETCHY, or CRASH if the bike crashes in the
window. Flaws: `hard` (`landing_impact` > 2.0 + 3.6 × air time m/s),
`bottom_out`, `sideways` (drift > 12°), `leaned` (roll > 20° at touchdown),
`wheel_gap` (> 0.3 s between wheels), `one_wheel` (still on one wheel and not
in a wheelie), `bounce`.

**Bail**: touching down with a trick still ≥ 0.25 extended emits
`StuntDetector.bailed`, voids the flight and forfeits the combo.

## Combo economy

- A scored stunt opens the combo and resets the grace window
  (`combo_grace`, 3 s). The window is held full while any stunt is active or
  pending (`StuntDetector.is_busy()`).
- Staleness: the n-th repeat of a stunt id in one combo scores
  `0.7^n` (floor 0.2).
- Multiplier = `(1 + 0.5 × (distinct stunt ids − 1) + 0.05 × (stunts − 1) + 0.25 × clean landings) × 0.5^sketchy landings`,
  clamped to 1…8.
- Bank: when the window runs out with both wheels down and no crash,
  `cash = round(points × multiplier × cash_per_point) + bonus cash`
  (`cash_per_point` 0.1) → `Wallet.deposit(cash, "combo")` → `combo_banked`.
- Crash (`crashed` / `crash_count`), detector bail or the rider's `bailed`
  signal → the pot is gone → `combo_lost(score, &"crash" | &"bail")`.

Tuning: edit the exported values of a `StuntTable` (save as `.tres`, assign to
`StuntScorer.table`) for scoring, and the public vars of `scorer.detector`
for detection thresholds.

## API

```gdscript
# StuntScorer
func get_state() -> Dictionary   # contract keys + combo_active, bonus_cash, combo_grace, pending_cash, stunt_count
                                 # (one reused Dictionary: read, do not keep or modify)
func get_multiplier() -> float
func is_combo_active() -> bool
func add_unbanked_bonus(id: StringName, cash: int) -> void
func bank_now(payout_multiplier := 1.0) -> int
func forfeit(reason: StringName = &"forfeit") -> int
func report_near_miss(speed: float, distance: float) -> bool
func get_stats() -> Dictionary   # SaveGame section "stats"
var banking_blocked: bool
var detector: StuntDetector
signal stunt_scored(id, points, detail)
signal combo_banked(cash, score, multiplier)
signal combo_lost(score, reason)
signal combo_started
signal landing_judged(quality, detail)
signal bonus_added(id, cash)

# StuntDetector
func update(tel, basis, position, velocity, trick, dt, throttle := -1.0) -> void
func report_near_miss(speed, distance) -> bool
func reset() -> void
func is_busy() -> bool
func get_active(out: Array[StringName]) -> void
func live_value(id) -> Vector2
signal stunt_started(id)
signal stunt_progress(id, primary, secondary)   # 10 Hz
signal stunt_ended(id, detail)
signal stunt_failed(id, reason)
signal landed(quality, detail)
signal crashed(reason)
signal bailed(reason)
```

Stats in `SaveGame` section `"stats"`: `best_wheelie_m`, `longest_wheelie_s`,
`best_scrape_m`, `best_stoppie_m`, `longest_air_s`, `highest_air_m`,
`longest_jump_m`, `most_flips`, `best_whip_deg`, `longest_drift_m`,
`clean_landings`, `best_combo_score`, `best_combo_cash`, `best_multiplier`,
`combos_banked`, `combos_lost`, `stunt_cash_total`, `stunt_counts` (id → n).
The file is written on bank when `autosave_on_bank` is true.

## Phase 3 hooks

- **Time trials / venue purses**: `add_unbanked_bonus(&"time_trial", purse)`
  then `bank_now()` at the finish line, or let it ride in the combo.
- **Pursuit hold**: set `banking_blocked = true` while heat > 0; on escape
  `bank_now(escape_multiplier)` (×1.25 … ×4), on bust `forfeit(&"busted")`.
- **Traffic**: call `report_near_miss(speed, clearance)` per pass.
- **Heat**: listen to `stunt_scored` (stunting on a public road).
