# E-Bike Sim

An electric-bike / e-moto riding simulator for Linux mini PCs (developed on a
Ryzen 7 7735HS with Radeon 680M, Arch / CachyOS). An engine-independent C++20
two-wheel physics core drives a Godot 4.8 game through a thin GDExtension.

What is in it:

- **Riding**: a simulated e-bike (battery, controller, motor heat, suspension,
  tyres on ten surface types) with two handling modes, Realistic and Arcade;
  wheelies, jumps, air tricks, grinds, crashes with a ragdoll rider.
- **Maps**: Tokyo streets and a 1:1 Oran Park with a pump track, a race circuit
  and a motocross track, both with traffic, pedestrians and police; a physics
  testbed that needs no downloaded data.
- **A game around it**: main menu, three save slots, tutorial, cash and XP,
  a garage with bikes, parts and wraps, events with medals, a Spot Builder.
- **LAN multiplayer** against a headless dedicated server (UDP 42421, private
  networks only): shared traffic and police, best-combo board, spot records.
- Keyboard + mouse and controllers; a packaged standalone build; about 80
  automated suites and CI.

How to play: [docs/PLAYING.md](docs/PLAYING.md). What is known not to work:
[docs/KNOWN_ISSUES.md](docs/KNOWN_ISSUES.md). Design and budgets:
[docs/ARCHITECTURE.md](docs/ARCHITECTURE.md). The map models and map data are
not in the repository ([docs/ASSETS.md](docs/ASSETS.md),
[docs/USER_MODELS.md](docs/USER_MODELS.md)); without them only the testbed loads.

| Topic | Document |
|---|---|
| Playing, modes, garage, LAN | [docs/PLAYING.md](docs/PLAYING.md) |
| Controls and remapping | [docs/CONTROLS.md](docs/CONTROLS.md) |
| Menus, saves, settings | [docs/SHELL.md](docs/SHELL.md) |
| Packaging, tests, CI | [docs/PACKAGING.md](docs/PACKAGING.md) |
| Performance and quality presets | [docs/PERFORMANCE.md](docs/PERFORMANCE.md) |
| Network protocol and server | [docs/NETWORK.md](docs/NETWORK.md), `deploy/README.md` |
| Known issues | [docs/KNOWN_ISSUES.md](docs/KNOWN_ISSUES.md) |

## Quick start (Arch Linux / CachyOS)

```sh
# 1. Dependencies (or run scripts/setup-arch.sh, which does this and more)
sudo pacman -S --needed base-devel git cmake python godot sdl3 \
    pipewire pipewire-pulse wireplumber vulkan-radeon

# 2. Build the physics core, its tests and the Godot extension
scripts/build.sh

# 3. Ride
godot --path game            # opens the main menu (docs/SHELL.md); or: tools/godot --path game
godot --path game -- --map=tokyo            # straight onto a map (testbed, tokyo, oran_park)
godot --path game -- --join=192.168.1.20    # and join a LAN server (docs/PLAYING.md)
```

`scripts/build.sh` fetches godot-cpp on the first run (needs network), builds
both extension variants into `game/bin/`, runs the native tests with `ctest`,
and imports the Godot project once so the extension is registered. A clean
build takes about three minutes on 16 threads; later builds are incremental.

| Command | What it does |
|---|---|
| `scripts/build.sh` | Release + debug extension, core tests, `ctest`, project import |
| `scripts/build.sh debug` | Only the library the editor / `godot --path game` loads |
| `scripts/build.sh release` | Only the library exported games load (+ tests) |
| `scripts/build.sh clean` | Remove `build/` and the built libraries |
| `scripts/import_project.sh` | (Re)create `game/.godot` after a fresh clone; `build.sh` calls it |
| `scripts/test_headless.sh` | Godot-side integration test, no display needed |
| `godot --path game -e` | Open the project in the editor |

`build.sh` runs the native tests last and exits non-zero if they fail, but the
extension is built and usable either way.

Use `scripts/import_project.sh` rather than a bare `godot --import` on a fresh
checkout: Godot 4.8 crashes on exit the first time it discovers a GDExtension
during an editor scan, and the script avoids that by listing the extension in
`game/.godot/extension_list.cfg` first.

Godot is not required to be installed system-wide: a binary at `tools/godot`
is used when present (`GODOT=/path/to/godot` overrides both).

### Display and renderer

- Wayland is the preferred display server; Godot falls back to X11 by itself
  when no Wayland compositor is reachable. Force one with
  `--display-driver x11` or `--display-driver wayland`.
- The default renderer is Forward+ with a mini-PC preset: MSAA off, FXAA,
  FSR 1 upscaling from 77 % resolution, 2-cascade sun shadows, cheap glow, no
  SDFGI / SSAO / volumetric fog.
- If the frame rate is not good enough: `godot --path game --rendering-method mobile`.
- Quality can be raised or lowered from the command line:
  `godot --path game -- --quality=minipc|balanced|high --scale=0.85`
  (`game/settings/quality.gd`).

### Tests

- `scripts/test_all.sh` — every automated suite (native ctest, python unit
  tests, shellcheck and about 80 headless Godot suites) in parallel with a
  summary table; `--ci` is the subset CI runs (no git-ignored assets, no GPU),
  `--list` shows the plan. Suites are listed in `scripts/tests.manifest`.
  Details, CI and packaging: [docs/PACKAGING.md](docs/PACKAGING.md).
- `game/tests/e2e_play.sh <map> <kbm|pad> <realistic|arcade>` — a whole play
  session driven by input events (menu, ride, stunts, police, garage, save,
  relaunch) with screenshots; `game/tests/e2e_lan.sh` does the same for a
  server and three clients; `game/tests/soak_test.sh` runs the long rides.
  Rendered runs use a private virtual compositor, never the desktop.
- `scripts/record_demo.sh` — records the 30 s demo video to
  `build/demo/ebike_demo.mp4` without opening a window (options:
  [docs/PACKAGING.md](docs/PACKAGING.md), "Recording the demo video").
- All of these go through `scripts/lib/safe_env.sh`: private save and config
  folders, a private compositor config, no controller rumble. The player's
  own files are never read or written; `scripts/lint.sh` enforces it.
- `ctest --test-dir build/template_release` — native core and feedback tests.
- `scripts/test_headless.sh` — the quick core set: loads the testbed without a
  display, rides 20 simulated seconds on scripted inputs and checks the binding
  end to end (telemetry contract, surfaces under the wheels, steering, braking,
  reset), then the stunt, rider and garage suites.
  For a 4 Hz state log run it directly:
  `godot --headless --path game --fixed-fps 120 res://tests/headless_ride.tscn -- --trace`.
- `godot --path game res://tests/render_check.tscn -- --out=/tmp/shots --seconds=8`
  — needs a display: rides the surface lane with vsync off, saves three
  screenshots and prints frame-time statistics.

### Packaged build

```sh
scripts/build.sh release                 # release extension
scripts/package.sh                       # build/dist/ebike-sim-<version>-<commit>-linux-x86_64/ + .tar.zst
scripts/package.sh --with-user-assets    # private build with your local models and maps (do not share)
build/dist/ebike-sim-*/install-desktop.sh --desktop      # menu entry and desktop shortcut
```

`package.sh` prints the command to fetch the Godot export templates when they
are missing (`scripts/fetch_export_templates.sh`, no sudo). The result is a
folder that runs on its own (`./ebike-sim.sh`); `scripts/test_packaging.sh`
checks it. `scripts/desktop-shortcut.sh final` installs the newest private
package under `~/Games/ebike-sim/final` with one desktop entry. See
[docs/PACKAGING.md](docs/PACKAGING.md).

## Controls

DualSense and Xbox pads use the same layout. Keyboard + mouse is a first-class
device: riding keys go through a virtual analog layer before they reach the bike.

| Action | DualSense | Xbox | Keyboard + mouse (default, remappable) |
|---|---|---|---|
| Steer / lean | Left stick X | Left stick X | A / D, ← / → (speed-sensitive) |
| Throttle | R2 | RT | W, ↑ (ramped: 0.18 s Realistic, 0.08 s Arcade) |
| Front brake | L2 | LT | S, ↓ (progressive) |
| Rear brake | L1 | LB | Space (tap = 30 % feather, hold = ramp to 100 %) |
| Rider weight back / forward | Right stick Y | Right stick Y | Shift / Ctrl (or mouse Y in Pro Mouse-Balance) |
| Whip / scrub / side lean | Right stick X | Right stick X | Q / E (or mouse X in Pro Mouse-Balance) |
| Jump / bunny hop / rail pop-off (hold = preload) | ✕ | A | Alt, middle click |
| Stunt modifier (hold) | R1 | RB | F, left click |
| Air tricks (modifier +) | ✕ □ ○ △, right stick | A X B Y, right stick | 1 One-Footer, 2 No-Footer, 3 Nac-Nac, 4 Superman, 5 Can-Can, 6 Seat-Grab, 7 Heel Clicker |
| Wheelie stances (modifier +, front wheel up) | ✕ □ ○ △ | A X B Y | 1 Foot Drag, 2 Knee Knock (again: hop), 3 Side Saddle, 4 Seat Stander. Inputs only so far, see docs/CONTROLS.md |
| Leg out left / right (modifier +, on the ground) | Right stick X | Right stick X | Q / E |
| Power map up / down / cycle | D-pad ↑ / ↓ | D-pad ↑ / ↓ | X / Z, Tab (optional: mouse wheel) |
| Regen more / less | D-pad → / ← | D-pad → / ← | ] / [ |
| Free look | hold R3 + right stick | hold R3 + right stick | Mouse (hold right click in Pro Mouse-Balance) |
| Cycle camera (Chase, Far, Low Wheelie, Helmet, Handlebar, Side) | △ | Y | C |
| Look back | R3 | R3 | V |
| Photo / drone camera | ○ | B | P (W A S D fly, Q / E down / up, Shift fast, wheel FOV) |
| Spot Builder (pad: ○ / B or the pause button leaves it; □ / X deletes inside it) | □ | X | B (click place, right click delete, wheel rotate, G slope align) |
| Reset upright in place | Touchpad click | View | R |
| Reset to spawn | hold Create (0.8 s) | hold View (0.8 s) | Backspace |
| Next bike | L3 | L3 | N |
| Garage | hold R3 + ○ (or Mic) | hold R3 + B (or Share) | G |
| Map (maps with roads) | hold R3 + □ | hold R3 + X | M |
| Pause menu (Resume, Controls, Handling, Quit) | Options | Menu | Esc |
| Debug overlay | hold R3 + Create | hold R3 + View | F3 |
| LAN browser | hold R3 + Options | hold R3 + Menu | F2 |
| Handling: Realistic / Arcade | hold R3 + △ | hold R3 + Y | H |

Button prompts on screen follow the device in your hands (keyboard + mouse, letter
pad or shape pad) the moment you touch it. Keys and mouse buttons are remapped in
Pause → Controls → Key bindings (saved to `user://input_bindings.json`). Full
reference, the virtual analog layer and the Spot Builder: [docs/CONTROLS.md](docs/CONTROLS.md).

Handling is a per-player choice (also offered when joining a server, and in
the garage menu with △ / Y / H): Realistic is the unassisted simulation,
Arcade keeps the bike upright, holds wheelies and levels it in the air. It
is saved with the game and shown after the bike name in the HUD. The join
screens (map picker, handling) use D-pad / stick / arrows, ✕ / A / Enter to
choose and ○ / B / Esc to go back.

All of these are ordinary Godot `InputMap` actions (`steer_left`, `throttle`,
`rear_brake`, …), so they can be rebound in *Project Settings → Input Map* or
at runtime with `InputMap.action_erase_events()` / `action_add_event()`.
The defaults are generated by `game/tools/gen_input_map.gd`; dead-zones and
response curves live in `game/input/rider_input.gd`.

## The testbed

`game/testbed/testbed.tscn` ("Physics testbed" in the menu's map list, or
`godot --path game -- --map=testbed`; the main scene is now the main menu).
The bike spawns at the origin
facing −Z on a 600 m × 600 m dry-asphalt slab.

| Where | What |
|---|---|
| Straight ahead | Surface lane: ten 14 m pads, one per surface type |
| Right (x ≥ 30 m) | Ten 24 m × 280 m surface strips |
| x = −20 m | Wheelie strip with 10 m distance lines |
| x = −40 m | Slalom, cones every 12 m |
| x = −70 m | Kicker, 9 m tabletop, down-slope |
| x = −100 m | Rollers / whoops |
| x = −130 m | Wooden ramp and deck |
| x = −160 m | Wet asphalt with painted zebra stripes |

The HUD shows speed, power, battery, temperatures, power map, regen, lean and
pitch, plus suspension / slip / grip bars and the surface under each wheel.
F3 adds the full per-wheel telemetry.

## Project layout

```
native/
  CMakeLists.txt        top-level build: core, feedback, tests, GDExtension
  core/                 ebike_core — pure C++20 physics, no Godot headers
    include/ebike/api.hpp   the public contract everything else codes against
  feedback/             ebike_feedback — haptics + audio DSP, pure C++
  tests/                headless tests of the core (ctest)
  gdextension/          libebike — godot-cpp binding (EBikeBody3D)
game/                   Godot 4.8 project
  ebike.gdextension     points Godot at game/bin/libebike.*.so
  bike/                 PlayerBike: colliders + placeholder visuals
  input/                RiderInput: actions → BikeInput, dead-zones, curves
  camera/  ui/          chase camera, HUD + debug overlay
  testbed/              the Phase-1 test scene (geometry generated in code)
  settings/             render-quality presets
  tests/                headless integration test
  tools/                input-map generator
  vfx/  feedback/       effects and haptics/audio glue
docs/ARCHITECTURE.md    system design and performance budgets
scripts/                build.sh, test_headless.sh, setup-arch.sh
tools/                  optional local Godot binary (git-ignored)
```

## For people extending it

- **Finding the bike:** `get_tree().get_first_node_in_group("player_bike")`
  returns the `EBikeBody3D`. `get_telemetry()` returns a Dictionary whose keys
  are the `BikeTelemetry` field names from `api.hpp` (per-wheel fields are
  prefixed `front_` / `rear_`). The same Dictionary instance is refreshed in
  place every physics tick: read it, do not keep or modify it.
- **Signals:** `crashed(reason)`, `landed(impact)`, `bottomed_out(wheel, force)`.
- **Surfaces:** give every ground collider a metadata entry `surface`, either
  an int (`EBikeBody3D.SURFACE_MUD`, …) or a name (`"mud"`). Colliders without
  it use the bike's `default_surface`. The lookup is cached per collider; call
  `clear_surface_cache()` after changing a collider's surface at runtime.
- **Tuning / garage:** `get_spec()` returns the whole `BikeSpec` as nested
  Dictionaries; `set_spec()` accepts partial ones, e.g.
  `bike.set_spec({ "power": { "battery_amps_max": 140.0 } })`.
- **Adding native classes:** drop a `.cpp` under `native/gdextension/` and put
  `EBIKE_REGISTER_CLASS(MyClass)` in it (`ebike_registry.h`); the build globs
  the directory, so no CMake or `register_types.cpp` edit is needed.
- **godot-cpp** is pinned to tag `10.0.1-stable`, built against the Godot 4.8
  API (`EBIKE_GODOTCPP_REF` / `EBIKE_GODOT_API_VERSION` in `native/CMakeLists.txt`).

## Phase 0: assets and map data

No third-party texture, sky, sprite, model or map layer is committed. They are
fetched (or generated) into `game/assets/` (`res://assets`, git-ignored) by the
scripts in `scripts/assets/`. From a clean clone:

```sh
sudo scripts/install-deps-sudo.sh        # once; the only step that needs root
scripts/setup-arch.sh --assets           # check tools and Python modules
                                         # (no root at all: scripts/setup-arch.sh --venv)

scripts/assets/fetch_all.sh --dry-run    # show what would be downloaded, and how much
scripts/assets/fetch_all.sh --textures --hdri --vfx        # ~225 MiB of CC0 downloads
scripts/assets/fetch_all.sh --map -- --chunks 7,5,8,6      # 2 km x 2 km of Sydney CBD (~30 MiB)
godot --headless --path game --import    # compress to BC7 / BC5 / BC6H

python3 -m unittest discover -s scripts/assets/tests       # 43 tests, no network
```

| Command | Result |
|---|---|
| `fetch_textures.py` | 19 PBR slots from Poly Haven and ambientCG, packed to albedo + OpenGL normal + ORM, each with an `ORMMaterial3D` |
| `fetch_hdris.py` | four sky HDRIs (midday, sunset, overcast, night) with `Environment` resources |
| `fetch_vfx.py` | Kenney Particle Pack and smoke / dust / mist flipbooks with a `VfxTextureSet` |
| `build_map_data.py` | 16-bit height tiles, surface rasters and per-chunk road / path / building JSON for the 16 km × 16 km world |
| `gen_liveries.py` | procedural Battenburg, chevron and road-marking textures |
| `fetch_models.py check` | licence and triangle-budget check of manually added models |

What stays manual (checklists in [docs/ASSETS.md](docs/ASSETS.md)): LiDAR
elevation from the ELVIS portal (without it the terrain is a labelled 30 m
fallback), and all 3D models and animations (Kenney, Quaternius, Sketchfab,
Mixamo). The full-world map build downloads about 1 GB
(`build_map_data.py --osm-source geofabrik --yes`) and has not been run yet.

Credits and licences: [docs/ATTRIBUTION.md](docs/ATTRIBUTION.md), regenerated
by `scripts/assets/gen_attribution.py`.
