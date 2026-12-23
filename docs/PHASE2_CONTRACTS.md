# Phase 2 contracts (stunts, economy, roster, garage)

Shared interfaces between the Phase 2 work streams. Add to them freely; do not
rename or remove without updating every consumer.

## Ownership

| Area | Paths |
|---|---|
| Physics core + binding | `native/core`, `native/tests`, `native/gdextension`, `game/tests/headless_ride.*` |
| Stunt detection, scoring, cash | `game/stunts/`, `game/ui/stunt_hud.gd`, `game/tests/stunt_*` |
| Rider IK, trick poses, ragdoll, trick input | `game/rider/`, `game/input/`, `game/tools/gen_input_map.gd`, `[input]` of `project.godot`, `game/tests/rider_*` |
| Roster, parts, garage | `game/garage/`, `game/data/`, `game/tests/garage_*` |
| Shared (lead only) | `game/core/save_game.gd`, `game/economy/wallet.gd`, `game/testbed/`, `game/ui/hud.gd`, `game/bike/`, rest of `project.godot` |

## Autoloads (already registered)

- `SaveGame` — `get_section(name) -> Dictionary` (mutable, JSON-safe values),
  `set_section`, `mark_dirty()`, `save_file()`, `save_if_dirty()`,
  `use_path(path, wipe)` for tests, signal `loaded`.
- `Wallet` — `cash: int`, `deposit(amount, reason)`, `spend(amount, reason) -> bool`,
  `can_afford(amount)`, signal `cash_changed(cash, delta, reason)`.

No other autoloads. Other systems are nodes found by group.

## Groups

| Group | Node | Provided by |
|---|---|---|
| `player_bike` | `EBikeBody3D` | Phase 1 |
| `player_rider` | rider rig (`Node3D`) | rider stream |
| `stunt_scorer` | scoring node | stunts stream |
| `garage` | garage/roster manager node | garage stream |

## Bike (`player_bike`) — additions the core stream delivers

New script properties on `EBikeBody3D` (also fields of `ebike::BikeInput`):

- `feet_off: float` 0..1 — how far the rider's feet are from the pegs
  (0 = planted, 1 = both fully off).
- `hands_off: float` 0..1 — same for the bars.
- `leg_out: float` -1..1 — inside leg extended for cornering (+ = right leg).

Until that lands, consumers must duck-type: `if &"feet_off" in bike: bike.feet_off = v`.

New telemetry keys: `front_wheel_speed`, `rear_wheel_speed` (m/s, spin × radius),
`ground_time` (s since last touchdown, 0 in the air), event counters
`landing_count`, `bottom_out_count`, `crash_count` (monotonic ints, so 60 FPS
consumers never miss a one-tick event). `crash_reason` gains `TrickBail = 6`.

## Rider (`player_rider`)

```gdscript
func get_trick_state() -> Dictionary
# { "trick": StringName,        # &"" when none; see ids below
#   "phase": int,               # 0 idle, 1 extending, 2 held, 3 returning
#   "extension": float,         # 0..1 how far into the pose
#   "hold_time": float,         # s at full extension
#   "feet_on_pegs": int,        # 0..2
#   "hands_on_bars": int,       # 0..2
#   "leg_out": float }          # -1..1
signal trick_started(trick: StringName)
signal trick_completed(trick: StringName, hold_time: float, extension: float)  # limbs back on the bike
signal bailed(reason: StringName)   # e.g. &"landed_mid_trick", &"crash"
```

Trick ids: `one_footer`, `no_footer`, `can_can`, `nac_nac`, `heel_clicker`,
`superman`, `seat_grab`.

The rider rig writes `feet_off` / `hands_off` / `leg_out` to the bike every
physics tick.

## Stunt scorer (`stunt_scorer`)

```gdscript
func get_state() -> Dictionary
# { "combo_score": int, "multiplier": float, "combo_time_left": float,
#   "active": Array[StringName], "last_banked": int }
signal stunt_scored(id: StringName, points: int, detail: Dictionary)
signal combo_banked(cash: int, score: int, multiplier: float)   # -> Wallet.deposit
signal combo_lost(score: int, reason: StringName)               # crash / bail
```

Reads bike telemetry and `player_rider` signals; pays out only through
`Wallet.deposit()`.

## Garage (`garage`)

```gdscript
func get_owned_bikes() -> Array            # bike ids
func get_active_bike_id() -> StringName
func set_active_bike(id: StringName) -> bool
func buy_bike(id: StringName) -> bool
func buy_part(bike_id: StringName, part_id: StringName) -> bool
func equip_part(bike_id: StringName, part_id: StringName) -> bool
func build_spec(bike_id: StringName) -> Dictionary   # preset spec + equipped parts, for EBikeBody3D.set_spec()
func apply_to_bike(bike: Node) -> void               # sets preset + spec on the player bike
signal active_bike_changed(id: StringName)
signal loadout_changed(bike_id: StringName)
```

Persists in `SaveGame` section `"garage"`; pays through `Wallet.spend()`.
