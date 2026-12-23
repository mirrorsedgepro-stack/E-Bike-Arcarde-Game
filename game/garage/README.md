# Garage: roster, parts, purchases, garage UI

Phase 2 "Garage" stream (`docs/PHASE2_CONTRACTS.md`). Everything a bike *is*
lives in two data files; the code here only indexes, validates and applies it.

| File | What |
|---|---|
| `game/data/bikes.gd` (`BikeData`) | Roster: 9 bikes over 4 tiers, stock component table; `MODEL_BIKES` (2 optional rows that need a user model), `VISUALS` (procedural style per bike) |
| `game/data/parts.gd` (`PartData`) | 83 parts, slot order, shop categories, spec limits, sell fractions |
| `garage_catalog.gd` (`GarageCatalog`) | Index + validation + spec building + compatibility rules (pure, no save/cash) |
| `garage_stats.gd` (`GarageStats`) | Display numbers derived from a spec |
| `garage.gd` (`Garage`, group `garage`) | Ownership, loadouts, buy/sell/equip, persistence, `apply_to_bike()` |
| `garage_menu.gd` (`GarageMenu`) | Controller-first shop UI built in code |
| `game/vehicles/bike_visuals.gd` (`BikeVisuals`) | What the bike looks like: procedural mesh or user model, rider mounts (see "Bike visuals") |
| `game/tests/garage_logic_test.gd` | Catalog / economy / persistence / stats (headless) |
| `game/tests/bike_visuals_test.gd` | Roster with / without model bikes, dormant saves, mesh budgets, wheel alignment, mounts (headless) |
| `game/tests/garage_menu_test.gd` | UI flows driven by synthetic pad + keyboard events (headless) |
| `game/tests/garage_ride_test.tscn` | Real physics in the testbed: stability, upgrades, gearing |

## Hook-up (testbed / any level)

`Garage` and `GarageMenu` are plain nodes: no autoload, no scene file.

```gdscript
# testbed.gd -------------------------------------------------------------
var garage: Garage
var garage_menu: GarageMenu
var _garage_dirty := false

# _ready(), BEFORE the existing `_place_spawn()` (it reads com_height from the spec):
	garage = Garage.new()
	garage.name = "Garage"
	add_child(garage)                  # reads SaveGame section "garage"; a new save owns the starter
	garage.apply_to_bike(bike)         # preset + spec + paint + capability flags of the active bike
	hud.refresh_bike_name()            # spec.name is now the roster name, e.g. "Bodgie 500"
	garage.active_bike_changed.connect(func(_id: StringName) -> void: _garage_dirty = true)
	garage.loadout_changed.connect(func(id: StringName) -> void:
		if id == garage.get_active_bike_id():
			_garage_dirty = true)
	garage_menu = GarageMenu.new()
	garage_menu.name = "GarageMenu"
	add_child(garage_menu)             # CanvasLayer 60, PROCESS_MODE_ALWAYS, hidden until open()
	garage_menu.closed.connect(_on_garage_closed)

# _unhandled_input(): (the action does not exist yet - see "Open questions")
	elif event.is_action_pressed(&"open_garage") and not garage_menu.is_open():
		get_tree().paused = true       # the menu pauses nothing itself
		garage_menu.open()             # or open(tab_index); 0 = BIKES

func _on_garage_closed() -> void:
	get_tree().paused = false
	if _garage_dirty:
		_garage_dirty = false
		garage.apply_to_bike(bike)     # rebuilds the sim -> put the bike down again
		hud.refresh_bike_name()
		_place_spawn_height_only()
		reset_bike(_upright_here())
	SaveGame.save_if_dirty()
```

`next_bike` should now cycle owned bikes instead of presets:

```gdscript
	var owned := garage.get_owned_bikes()
	garage.set_active_bike(owned[(owned.find(garage.get_active_bike_id()) + 1) % owned.size()])
	garage.apply_to_bike(bike); hud.refresh_bike_name(); _place_spawn_height_only(); reset_bike(_upright_here())
```

Notes for the wiring:

- `apply_to_bike()` sets `preset` (fresh sim, full SoC, cold motor), then
  `set_spec()`, then `frame_color` / `rider_color` and `rebuild()` if the node
  has them (PlayerBike does). It carries the bike's current `assist` section
  across: rider assists are a difficulty setting, not garage data, and
  `build_spec()` never contains an `assist` key.
- It also sets node metadata: `garage_bike_id`, `garage_flags`,
  `garage_cosmetics`, `garage_loadout`, and moves `power_map` onto a map the
  fitted controller offers. Last it calls `BikeVisuals.refresh(bike)`, which
  shows the bike (procedural or model) and gives the `RiderRig` its mounts.
- Input layer: `garage.get_flags()` → `power_maps: Array[int]` (selectable
  `POWER_MAP_*`; a basic controller has only `[3]`), `regen_adjustable: bool`,
  `left_hand_rear_brake: bool` (stock on the tier-1 bicycle conversions, the
  `lhrb_kit` part on tiers 2-4), `stunt_pegs: bool`.
  `garage.has_flag(&"left_hand_rear_brake")` asks about the active bike.
- `Garage.auto_apply = true` makes the garage call `apply_to_bike()` on the
  node in group `player_bike` at every change instead (resets the sim each
  time; fine while paused in the menu, not mid-ride).
- Pad A / B are handled inside the menu as raw joypad buttons because Godot's
  default `ui_accept` / `ui_cancel` have no joypad bindings in this project.
  Esc closes the menu through `ui_cancel` in `_input`, i.e. before the
  testbed's `_unhandled_input` sees it.

## Public API (`Garage`)

```gdscript
# contract
func get_owned_bikes() -> Array
func get_active_bike_id() -> StringName
func set_active_bike(id: StringName) -> bool
func buy_bike(id: StringName) -> bool
func buy_part(bike_id: StringName, part_id: StringName) -> bool      # shelf only; equip_part() fits it
func equip_part(bike_id: StringName, part_id: StringName) -> bool
func build_spec(bike_id: StringName) -> Dictionary
func apply_to_bike(bike: Node, bike_id: StringName = &"") -> void
signal active_bike_changed(id: StringName)
signal loadout_changed(bike_id: StringName)
# additions
signal inventory_changed
var last_refusal: String                       # why the last bool-returning call said no
func can_buy_bike(id) -> Dictionary            # {ok, reason, code}  code: ok|cash|compat|owned|unowned|unknown|starter
func can_buy_part(bike_id, part_id) -> Dictionary
func can_equip_part(bike_id, part_id) -> Dictionary
func can_unequip(bike_id, slot) -> Dictionary
func can_sell_part(bike_id, part_id) -> Dictionary
func can_sell_bike(id) -> Dictionary
func unequip_slot(bike_id, slot) -> bool       # back to the stock component
func sell_part(bike_id, part_id) -> int        # cash paid (0 = refused)
func sell_bike(id) -> int
func part_sell_value(part_id) -> int
func bike_sell_value(id) -> int
func owns_bike(id) -> bool
func owns_part(bike_id, part_id) -> bool
func get_owned_parts(bike_id) -> Array
func get_loadout(bike_id) -> Dictionary        # {slot: part_id}; stock slots absent
func get_equipped(bike_id, slot) -> StringName # &"" = stock
func is_equipped(bike_id, part_id) -> bool
func part_state(bike_id, part_id) -> StringName  # equipped | owned | available | locked
func get_flags(bike_id := &"") -> Dictionary
func has_flag(flag, bike_id := &"") -> bool
func get_cosmetics(bike_id := &"") -> Dictionary # {frame, rider, accent: Color, pattern: String, wrap: StringName}
func get_stats(bike_id) -> Dictionary
func preview_stats(bike_id, part_id) -> Dictionary  # {before, after, delta, ok, reason}
var catalog: GarageCatalog                     # bikes / parts / parts_for(bike, slot) / build_spec(bike, loadout)
```

Parts are owned **per bike**. Buying never fits; the menu buys and fits in one
confirmation. Money moves only through `Wallet.spend()` / `Wallet.deposit()`
(reasons `bike:<id>`, `part:<id>`, `sell_part:<id>`, `sell_bike:<id>`).

`get_stats()` keys: `peak_power_kw` (electrical), `wheel_power_kw`,
`top_speed_kmh`, `wheel_torque_nm`, `zero_to_40_s` (-1 = never),
`bike_mass_kg`, `total_mass_kg`, `power_to_weight` (W/kg with rider),
`battery_wh`, `range_km` (cruising at 60 % of top speed), `brake_torque_g`,
`brake_decel_g`, `braking_score`, `travel_front_mm`, `travel_rear_mm`,
`grip_road`, `grip_dirt`, `motor_heat_score`, plus `pack_voltage`, `drive`,
`gear_ratio`, `tire_front`, `tire_rear`. They are a steady-state mirror of
`powertrain.cpp` on flat dry asphalt; the ride test keeps them within
-20 / +15 % of the top speed the core delivers (within 3 % on the seven builds it measures).

## Data format

### Bikes (`BikeData.BIKES`)

```gdscript
{
	"id": &"shedline_1500", "name": "Shedline 1500", "tier": 1,
	"preset": 0,                       # EBikeBody3D.PRESET_* the spec starts from
	"price": 3900,                     # 0 = owned from the start (STARTER_BIKE only)
	"class_name_text": "...", "description": "...",
	"paint": {"frame": "#1f7a4d", "rider": "#3a3a3a"},
	"tags": ["bicycle", "hub", "hardtail"],          # PartData.KNOWN_TAGS
	"overrides": {"power.pack_voltage_nominal": 52.0, "bike_mass": 35.5, ...},
	"stock": {"battery": {"name": "52 V 20 Ah pack", "mass": 6.0}, ...},
	"stock_equiv": [&"batt_52v20"],
}
```

- `overrides` are written over the native preset spec (`"section.field"`,
  sections `geo`, `front_susp`, `rear_susp`, `front_wheel`, `rear_wheel`,
  `power`, `rider`; or `bike_mass`).
- `stock` (merged over `TIER_STOCK[tier]`) describes the factory component in
  every slot: `name`, `mass`, and for some slots `attrs` (`max_voltage` on the
  controller) and `flags`. It is bookkeeping for mass and compatibility - it
  does not change the spec.
- `stock_equiv`: catalog parts identical to what the bike ships with; hidden
  from the shop and refused.

**To add a bike:** append a row, pick the nearest preset, override what
differs, give the stock masses that differ from the tier default, then run
the three tests. The ride test rides it stock for 10 s automatically.

### Parts (`PartData.PARTS`)

```gdscript
{"id": &"motor_t1_mid", "slot": &"motor", "name": "3 kW mid-drive conversion kit",
	"price": 1150, "tiers": [1], "desc": "...",
	"mass": 6.0,                                         # or "mass_delta": ...
	"ops": [["set", "power.drive", 1], ["set", "power.gear_ratio", 9.0], ["mul", "power.motor_resistance", 0.8]],
	# optional:
	"bikes": [&"yakka_1000"], "needs_tags": ["moto"], "not_tags": ["hardtail"],
	"drive": "mid", "attrs": {"max_voltage": 72.0},
	"flags": {"power_maps": [0, 1, 2, 3]}, "cosmetic": {...}}
```

**Delta operations** - `[op, path, value]`, applied in list order:

| op | effect | use for |
|---|---|---|
| `set` | field = value | a swapped component with its own number (pack voltage, tyre type, a bicycle fork's travel) |
| `add` | field += value | offsets that stack (`geo.com_height`, `rider.shift_aft`, travel +30 mm) |
| `mul` | field *= value | relative upgrades that must work across bikes (damping x1.2, `gear_ratio` x1.13) |

Enum fields (`*_wheel.tire` 0 slick / 1 dual-sport / 2 knobby, `power.drive`
0 hub / 1 mid) accept only `set` with an in-range int.

**Mass is never written in `ops`** (validation rejects `bike_mass` and
`unsprung_mass` there). Declare it and the catalog generates the ops
(`GarageCatalog.resolved_ops()`):

- `"mass": x` - the part *replaces* the stock component: the spec changes by
  `part - stock`.
- `"mass_delta": x` - an add-on on top of whatever is fitted.
- A number is sprung mass. A dictionary places it:
  `{"sprung": .., "front_unsprung": .., "rear_unsprung": ..}`. Unsprung mass
  is added to that wheel's `unsprung_mass` **and** to `bike_mass` (which
  includes both wheels). So a hub motor is `{"rear_unsprung": 10.5}` and the
  mid-drive kit `6.0`: fitting the kit takes the stock 6.5 kg hub out of the
  rear wheel and puts 6.0 kg in the frame.

**Build order** is `PartData.SLOTS`: battery, controller, motor, sprocket,
fork, shock, tire_front, tire_rear, brakes, brake_control, bars, pegs, wrap.
Later slots see earlier results (the sprocket multiplies the gear ratio the
motor kit set). After the last slot: `SPEC_LIMITS` clamps, the unsprung-share
floor, and the tail scrape point is re-derived from wheelbase / weight bias /
rear radius (mirror of `place_tail()` in `presets.cpp`). The build is rebuilt
from the preset every time, so removing every part returns a bit-identical
spec. Spec keys the garage does not know are passed through untouched.

**To add a part:** append a row. One slot per part; a part for both wheels is
two rows. Prefer `mul` / `mass_delta` when it should fit several tiers,
`set` / `mass` when it is a specific component for one class of frame.

### Compatibility rules

| Rule | Where | Checked |
|---|---|---|
| Tier whitelist (`tiers`), bike whitelist (`bikes`), frame tags (`needs_tags` / `not_tags`) | part | always (`static_refusal`) |
| Identical to stock (`stock_equiv`) | bike | on purchase |
| Controller `attrs.max_voltage` >= pack voltage of the finished build | controller part or stock controller | on buy / equip / unequip of *either* |
| `drive: "mid"` / `"hub"` vs the finished build's `power.drive` | part (sprockets) | on buy / equip, and when the motor changes |

Consequences worth knowing: a 72 V pack needs the 72 V controller fitted
first, and that controller cannot come off (or be sold) while the pack is in;
sprockets need a mid-drive, and a hub motor cannot go back in while a sprocket
is fitted. Hub motors exist only for tiers 1-2; the apex has its own HV
packs and inverter. Every refusal comes with a sentence for the player
(`can_*().reason`, `last_refusal`).

### Validation (fails loudly)

`Garage._ready()` runs `GarageCatalog.validate()` (about 0.1 s, once), prints
one `push_error` per problem and asserts. It checks ids, slots, categories,
tiers, tags, flags, prices, colours, every op (operation, field path against
the real `EBikeBody3D` spec, finite value, enum rules, no hand-written mass),
controllers' `max_voltage`, stock components for every slot, that each bike is
a consistent in-limits build as shipped, that every part fits at least one
bike, and that no single part pushes any bike outside `SPEC_LIMITS`.

### Save format (SaveGame section `garage`, version 1)

```json
{ "version": 1, "active": "yakka_1000",
  "bikes": { "bodgie_500": { "parts": [], "loadout": {} },
             "yakka_1000": { "parts": ["ctrl_t1_60", "batt_72v20"],
                             "loadout": { "controller": "ctrl_t1_60", "battery": "batt_72v20" } } } }
```

Loading never fails: unknown bikes / parts / slots are dropped with a warning,
parts that no longer fit are dropped, a loadout that is no longer consistent
has parts taken off (not deleted) until it is, an unknown active bike falls
back to the starter, and the starter is always owned.

## Economy

Assumed earn rate (to be confirmed against the stunt scorer): a good combo
banks roughly $50-300, a competent player banks about three a minute with
crashes in between → **about $250 per minute, $15,000 per hour**. Starting
cash is $500 (`Wallet.STARTING_CASH`).

| Milestone | Price | At $250 / min |
|---|---:|---|
| First part (52 V pack or 45 A controller) | $240-440 | 1-2 min (or from the starting $500) |
| Yakka 1000 | $1,600 | ~6 min |
| Shedline 1500 | $3,900 | ~16 min |
| Quokka LX6 (tier 2) | $8,500 | ~35 min |
| Southerly 20 (tier 3) | $24,000 | ~1.6 h |
| Thylacine MX60 (tier 4) | $55,000 | ~3.7 h |
| Every bike | $153,500 | ~10 h |
| Every part once | $97,785 | ~6.5 h |

Sell-back: parts 50 %, bikes 60 % plus 50 % of their parts
(`PartData.SELL_FRACTION_*`). The starter cannot be sold.

### Roster

Stats are `GarageStats` estimates of the stock build.

| Tier | Id | Name | Class | Price | Peak kW | Top km/h | Wheel N m | Bike kg | Wh |
|---:|---|---|---|---:|---:|---:|---:|---:|---:|
| 1 | `bodgie_500` | Bodgie 500 | 500 W rear-hub MTB conversion | $0 | 0.8 | 41 | 64 | 28.0 | 624 |
| 1 | `yakka_1000` | Yakka 1000 | 1000 W rear-hub MTB conversion | $1,600 | 1.6 | 49 | 101 | 32.0 | 960 |
| 1 | `shedline_1500` | Shedline 1500 | 1500 W rear-hub MTB conversion, 52 V | $3,900 | 2.5 | 57 | 140 | 35.5 | 1040 |
| 2 | `quokka_lx6` | Quokka LX6 | 6 kW light e-moto, 60 V mid-drive | $8,500 | 7.2 | 78 | 258 | 57.0 | 2280 |
| 2 | `esplanade_8` | Esplanade 8 | 8 kW moped-style cruiser, 72 V | $11,500 | 8.7 | 90 | 248 | 74.0 | 2520 |
| 3 | `currawong_12` | Currawong 12 | 12 kW performance e-moto, 72 V | $17,000 | 13.4 | 99 | 361 | 80.0 | 3240 |
| 3 | `southerly_20` | Southerly 20 | 20 kW performance e-moto, 72 V | $24,000 | 21.3 | 105 | 444 | 88.0 | 3960 |
| 3 | `brickfielder_25` | Brickfielder 25 | 25 kW performance e-moto, 84 V | $32,000 | 26.6 | 121 | 457 | 93.0 | 4200 |
| 4 | `thylacine_mx60` | Thylacine MX60 | 60 kW full-size MX e-moto, 360 V | $55,000 | 64.7 | 138 | 955 | 118.0 | 6480 |

Optional rows (`BikeData.MODEL_BIKES`): in the roster only while their
user-supplied model is installed under `game/assets/models/bikes/<model>/`
(git-ignored, `docs/USER_MODELS.md`). Merged in by tier, then price; a fresh
clone has exactly the nine bikes above. With both, every bike costs $191,300.

| Tier | Id | Name | Model | Class | Price | Peak kW | Top km/h | Wheel N m | Bike kg | Wh | Rider level |
|---:|---|---|---|---|---:|---:|---:|---:|---:|---:|---:|
| 2 | `wombat_rx7` | Wombat RX7 | `ronny` | 7 kW light e-moto, 60 V mid-drive | $9,800 | 8.3 | 80 | 284 | 61.0 | 2280 | 6 |
| 3 | `nullarbor_gt22` | Nullarbor GT22 | `moto_e` | 22 kW hub-steer street e-moto, 72 V | $28,000 | 22.8 | 110 | 406 | 132.0 | 4320 | 15 |

Their geometry overrides are the values measured on the models (wheelbase
1.2475 m and wheel radii 0.3219 / 0.3338 m; wheelbase 1.600 m, radii 0.2953 /
0.2952 m, head angle 62 deg, fork offset 0.03 m), so the drawn axles sit on the
physics wheels. Both scales come from an **assumed** wheelbase
(`scripts/models/bikes/*.json`: 1.26 m and 1.60 m), not a confirmed one. They
take the tier's parts and level gate like any other bike. A save that owns
one keeps it while the model is absent: `Garage` holds the entry dormant
(not listed, not selectable; the active bike falls back to the starter) and
writes it back unchanged, and it returns with its parts when the model is
installed again.

## Bike visuals

`BikeVisuals.refresh(bike)` (called by `Garage.apply_to_bike()` and by
`PlayerBike.rebuild()`, so a bike without a garage is covered too) puts one
of two nodes on the bike and hides PlayerBike's placeholder boxes:

- `ModelBikeVisual` (`ModelBike`) for a `MODEL_BIKES` row whose model is
  installed. Rider mounts come from the model's json with the row's
  hand-tuned `mounts` on top.
- `ProceduralBikeVisual` (`ProcBike`) for everything else: one skinned mesh,
  **one surface, one material, one draw call**, built by
  `ProceduralBikeMesh` from the spec (wheelbase, wheel radii, tyre widths and
  type, head angle, fork offset, travel, com height) and `BikeData.VISUALS`
  (`style` mtb / light / cruiser / perf / mx, `variant`). Six bones: chassis,
  steering, fork lowers, both wheels, swingarm - wheels spin, the fork steers
  and telescopes, the swingarm follows the axle. Without garage metadata the
  style follows the native preset and the paint is `PlayerBike.frame_color`.

| Bike | Style | Triangles | Surfaces |
|---|---|---:|---:|
| `bodgie_500` | mtb, bottle pack | 3,728 | 1 |
| `yakka_1000` | mtb, triangle pack | 3,584 | 1 |
| `shedline_1500` | mtb, box pack in a steel cradle | 3,664 | 1 |
| `quokka_lx6` | light | 6,116 | 1 |
| `esplanade_8` | cruiser | 5,104 | 1 |
| `currawong_12` / `southerly_20` | perf | 5,168 | 1 |
| `brickfielder_25` | perf + hand guards and belly fairing | 5,328 | 1 |
| `thylacine_mx60` | mx | 6,320 | 1 |

What the garage changes on the procedural bike: `cosmetics.frame` / `accent`
are the paint and accent colours, `cosmetics.pattern` (`factory`, `solid`,
`stripe`, `two_tone`, `camo`, `stars`) is drawn by the shader on the painted
panels; flag `scrape_bar` adds the titanium loop and skid block under the
tail; flag `stunt_pegs` adds knurled axle pegs (rear; both axles on the MTBs)
and longer foot pegs; the fitted `bars` part widens (`bars_wide`), raises
(`bars_stunt`) or fattens (`bars_damper`) the bars, and the grips the rider
holds move with them. Tyre type shows as tread (knobs on knobbies). The
budget (8,000 triangles, 3 surfaces) is checked by `bike_visuals_test.gd`.
`BikeVisuals.enabled = false` leaves the placeholder boxes alone;
`BikeVisuals.models_enabled = false` simulates a clone without user models.

Pictures: `game/tests/bike_visual_shots.sh` (needs a GPU; private virtual
compositor) writes every roster bike with the rider mounted to
`build/asset_shots/bikes/`.

### Parts

| Slot | Id | Name | Tiers | Price |
|---|---|---|---|---:|
| battery | `batt_48v20` | 48 V 20 Ah triangle pack | 1 | $320 |
| battery | `batt_52v20` | 52 V 20 Ah pack | 1 | $440 |
| battery | `batt_60v24` | 60 V 24 Ah pack | 1 | $780 |
| battery | `batt_72v20` | 72 V 20 Ah high-discharge pack | 1 | $980 |
| battery | `batt_60v38` | 60 V 38 Ah pack | 2 | $1,400 |
| battery | `batt_72v35` | 72 V 35 Ah pack | 2 | $1,900 |
| battery | `batt_72v45` | 72 V 45 Ah pack | 2,3 | $2,600 |
| battery | `batt_72v55` | 72 V 55 Ah pack | 3 | $3,400 |
| battery | `batt_84v50` | 84 V 50 Ah pack | 3 | $4,600 |
| battery | `batt_84v65` | 84 V 65 Ah endurance pack | 3 | $6,200 |
| battery | `batt_hv_sprint` | HV sprint pack, 360 V 12 Ah | 4 | $5,200 |
| battery | `batt_hv_range` | HV long-range pack, 360 V 22 Ah | 4 | $7,500 |
| battery | `batt_hv_race` | HV race pack, 400 V 18 Ah | 4 | $11,000 |
| controller | `ctrl_t1_45` | 45 A sine-wave FOC, 60 V | 1 | $240 |
| controller | `ctrl_t1_60` | 60 A programmable FOC, 72 V | 1 | $480 |
| controller | `ctrl_m_150` | 150 A FOC, 72 V | 2 | $950 |
| controller | `ctrl_m_220` | 220 A FOC, 84 V | 2,3 | $1,700 |
| controller | `ctrl_m_350` | 350 A FOC, 84 V | 3 | $3,000 |
| controller | `ctrl_m_450` | 450 A race FOC, 96 V | 3 | $4,600 |
| controller | `ctrl_hv_race` | HV race inverter, 200 A | 4 | $9,500 |
| motor | `motor_t1_hub1500` | 1500 W wide-stator hub | 1 | $380 |
| motor | `motor_t1_hub3000` | 3 kW hot-rod hub | 1 | $720 |
| motor | `motor_t1_mid` | 3 kW mid-drive conversion kit | 1 | $1,150 |
| motor | `motor_t2_hub` | 8 kW hub-motor rear wheel | 2 | $1,300 |
| motor | `motor_t2_torque` | Torque-wind mid motor | 2 | $850 |
| motor | `motor_t2_race` | Race mid motor, forced-air | 2 | $1,500 |
| motor | `motor_t3_race` | Liquid-cooled race motor | 3 | $3,200 |
| motor | `motor_t4_factory` | Factory-spec rotor and oil cooling | 4 | $8,000 |
| sprocket | `sprocket_short_2` | Rear sprocket +5 teeth | 1,2,3,4 | $85 |
| sprocket | `sprocket_short_1` | Rear sprocket +3 teeth | 1,2,3,4 | $60 |
| sprocket | `sprocket_tall_1` | Rear sprocket -3 teeth | 1,2,3,4 | $60 |
| sprocket | `sprocket_tall_2` | Rear sprocket -5 teeth | 1,2,3,4 | $85 |
| fork | `fork_t1_air140` | 140 mm air trail fork | 1 | $260 |
| fork | `fork_t1_dc200` | 200 mm dual-crown DH fork | 1 | $640 |
| fork | `fork_revalve` | Fork re-valve and springs | 2,3,4 | $450 |
| fork | `fork_longtravel` | Long-travel fork kit, +30 mm | 2,3 | $900 |
| fork | `fork_cartridge` | Closed-cartridge fork kit | 2,3,4 | $1,400 |
| shock | `shock_revalve` | Shock re-valve and spring | 2,3,4 | $380 |
| shock | `shock_longtravel` | Long-travel shock, +30 mm | 2,3 | $800 |
| shock | `shock_piggyback` | Piggyback reservoir shock | 2,3,4 | $1,250 |
| tire_front | `tire_t1_f_slick` | 2.4 in. street slick | 1 | $45 |
| tire_front | `tire_t1_f_knobby` | 2.6 in. trail knobby | 1 | $55 |
| tire_rear | `tire_t1_r_slick` | 2.4 in. street slick | 1 | $45 |
| tire_rear | `tire_t1_r_knobby` | 2.6 in. trail knobby | 1 | $55 |
| tire_rear | `tire_t1_r_fat` | 3.0 in. moped-rated rear | 1 | $85 |
| tire_front | `tire_lm_f_slick` | Supermoto slick, front | 2 | $110 |
| tire_front | `tire_lm_f_dual` | Dual-sport, front | 2 | $95 |
| tire_front | `tire_lm_f_knobby` | Light knobby, front | 2 | $100 |
| tire_rear | `tire_lm_r_slick` | Supermoto slick, rear (wide) | 2 | $130 |
| tire_rear | `tire_lm_r_dual` | Dual-sport, rear | 2 | $115 |
| tire_rear | `tire_lm_r_knobby` | Light knobby, rear | 2 | $120 |
| tire_rear | `tire_lm_r_paddle` | Soft-terrain knobby, rear (wide) | 2 | $170 |
| tire_front | `tire_fs_f_slick` | Supermoto slick, front | 3,4 | $190 |
| tire_front | `tire_fs_f_dual` | Dual-sport, front | 3,4 | $170 |
| tire_front | `tire_fs_f_knobby` | MX knobby, front | 3,4 | $180 |
| tire_rear | `tire_fs_r_slick` | Supermoto slick, rear (wide) | 3,4 | $230 |
| tire_rear | `tire_fs_r_dual` | Dual-sport, rear | 3,4 | $200 |
| tire_rear | `tire_fs_r_knobby` | MX knobby, rear | 3,4 | $210 |
| tire_rear | `tire_fs_r_paddle` | Soft-terrain knobby, rear (wide) | 3,4 | $280 |
| brakes | `brake_t1_hyd180` | Hydraulic 2-piston, 180 mm rotors | 1 | $160 |
| brakes | `brake_t1_dh203` | 4-piston DH brakes, 203 mm rotors | 1 | $340 |
| brakes | `brake_sintered` | Sintered pads and braided lines | 2,3,4 | $180 |
| brakes | `brake_bigrotor` | Oversize rotors, 4-piston front | 2,3,4 | $650 |
| brakes | `brake_race` | Monobloc race brakes | 3,4 | $1,500 |
| brake_control | `lhrb_kit` | Left-hand rear brake kit | 2,3,4 | $220 |
| bars | `bars_wide` | Wide riser bars | 1,2,3,4 | $70 |
| bars | `bars_stunt` | High-rise stunt bars | 1,2,3,4 | $120 |
| bars | `bars_damper` | Fat bars with steering damper | 1,2,3,4 | $280 |
| pegs | `pegs_wide` | Wide platform pegs | 1,2,3,4 | $90 |
| pegs | `pegs_stunt` | Stunt pegs and axle pegs | 1,2,3,4 | $160 |
| pegs | `pegs_rearset` | Rear-set race pegs | 2,3,4 | $140 |
| wrap | `wrap_harbour_blue` | Harbour Blue | 1,2,3,4 | $60 |
| wrap | `wrap_redback` | Redback | 1,2,3,4 | $90 |
| wrap | `wrap_wattle` | Wattle | 1,2,3,4 | $90 |
| wrap | `wrap_galah` | Galah | 1,2,3,4 | $150 |
| wrap | `wrap_outback_camo` | Outback Camo | 1,2,3,4 | $240 |
| wrap | `wrap_southern_cross` | Midnight Chrome | 1,2,3,4 | $400 |

## Rider-level gates

Purchases need the rider level of `RiderProgression` (see
`game/stunts/README.md`) as well as the cash. The level is checked first:
`can_buy_bike` / `can_buy_part` return `{ok: false, code: &"level", reason:
"Reach rider level 15 to buy ..."}`; the menu shows `LV n` on locked rows.

| Rider level | Unlocks |
|---|---|
| 1 | tier 1 bikes and their parts (the starter bike is never gated) |
| 6 | tier 2 bikes; parts whose lowest tier is 2 (left-hand rear brake kit, hydraulic upgrades for e-motos) |
| 15 | tier 3 bikes and parts; `pegs_waxed`, `scrape_bar_ti` (part key `"level": 15`, fit every tier) |
| 25 | tier 4 flagship and its parts: `fork_pro_mx`, `shock_pro_mx`, the HV packs / inverter, `wrap_works_stripe`, `wrap_circuit_club` |

A part's gate is its optional `"level"` key, else the gate of the lowest tier
it fits. Bikes and parts already owned (older saves) stay owned and usable.

```gdscript
var level_gates := true                         # per Garage; Garage.default_level_gates for new ones
var progression: RiderProgression               # null = the shared instance
func required_level_for_bike(id) -> int
func required_level_for_part(part_id) -> int
func rider_level() -> int
```

New with the gates: slot `scrape_bar` (stock steel bar on every bike,
`scrape_bar_ti` upgrade, flag `scrape_bar`), flag `waxed_pegs` on
`pegs_waxed`, the two pro MX valving parts and two flagship liveries.
What the two flags do (`Garage.apply_to_bike()`, also callable alone as
`apply_part_flags(bike, flags)`): `waxed_pegs` sets the grind controller's
one friction hook to `PartData.WAXED_PEG_GRIND_FRICTION` (0.6, stock 1.0;
`docs/GRIND_RAILS.md`, "Part hook"); `scrape_bar` writes
`geo.scrape_bar = PartData.SCRAPE_BAR_SPEC_VALUE` (1.0, stock 0.0) into the
spec when the native build has that key, and the scrape sparks take the
brighter, denser, whiter bar look from telemetry `tail_scrape_bar` (or from
the flag on a build without the key).

## Tests

```sh
tools/godot --headless --path game --import     # after adding class_names
tools/godot --headless --path game -s res://tests/garage_logic_test.gd
tools/godot --headless --path game -s res://tests/garage_menu_test.gd
tools/godot --headless --path game -s res://tests/bike_visuals_test.gd     # "BIKE VISUALS TEST: PASS"
tools/godot --headless --path game --fixed-fps 120 res://tests/garage_ride_test.tscn
tools/godot --headless --path game --fixed-fps 120 res://tests/garage_ride_test.tscn -- --sweep   # +1 min: every part on every bike
```

All three use their own scratch save (`user://test_garage*.json`) and delete
it. `garage_menu_test.gd -- --shots=/abs/dir` saves screenshots when run with
a real display.

## Open questions / not verified

- No `open_garage` input action exists; the input stream owns the input map.
- Pad feel (repeat rate of the stick in lists, X as "sell") is untested on a
  real controller; flows are tested with synthetic events only.
- Prices assume the earn rate above; nothing has been played end to end.
- Wraps: on the procedural bikes `frame`, `accent` and `pattern` are all
  drawn (see "Bike visuals"); the patterns are simple shader graphics in the
  side projection, not authored liveries. On the model bikes a wrap does
  nothing visible yet: `ronny` is a baked photo texture (not tintable) and
  `moto_e`'s tintable bodywork is not wired to the wrap (its texture is a
  complete livery already).
- The procedural bike does not take the testbed's mud / dust accumulation
  material (`Testbed._apply_dirt_materials` only re-skins the hidden
  placeholder boxes), and other players' bikes (`game/net/net_bike_visual.gd`)
  still draw the boxes.
- The two model bikes' handling numbers (mass, power, suspension) are
  invented around the measured geometry; nobody has ridden them by hand.
- `GarageStats` and `PartData.TIRE_GRIP` mirror core constants
  (`powertrain.cpp`, `surfaces.cpp`); if those change, update the mirrors
  (the ride test catches a drifting top-speed estimate).
