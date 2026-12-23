# Game shell

Everything around the ride: main menu, save slots, map select, loading
screen, settings, first-run flow, tutorial, help, events page, the pause
menu's extra rows and the in-ride map. Code lives in `game/shell/`,
`game/ui/` and `game/settings/game_settings.gd`.

## Starting the game

| Command | Result |
| --- | --- |
| `godot --path game` | main menu (the project's main scene, `res://shell/main_menu.tscn`) |
| `godot --path game -- --map=oran_park --env=dusk` | straight into that map, no menu |
| `godot --path game res://maps/map_launcher.tscn -- --map=<id>` | straight into the map (unchanged) |
| `godot --path game res://maps/map_launcher.tscn` | the launcher's default map (unchanged) |
| `... -- --menu` | main menu, on either scene; wins over `--map=` |

Other flags: `--no-first-run` skips the first-run screens (and with them the
tutorial offer), `--no-exit-watchdog` turns the quit watchdog off (see
Quitting), `--save-dir=<dir>`
keeps all saves in that folder (tests and screenshots use it so the player's
saves are never touched), `--quality=` / `--scale=` still override the saved
graphics settings for that run.

The desktop shortcut's `play.sh` (`scripts/desktop-shortcut.sh`) opens the main
menu when started without arguments; any arguments are passed to the game. A
packaged build (`scripts/package.sh`) starts the main scene, so it opens the
menu too and still accepts `--map=`.

The decision is one function, `Shell.boot_target(args, from_launcher)`.

## Screens

All screens are built in code on `ShellScreen` (`shell_screen.gd`). Mouse,
keyboard and controller all work: D-pad / stick / arrows move, A / Enter
select, B / Esc go back, left / right change an option, LB / RB or Q / E
switch tabs. The prompt row at the bottom shows the glyphs of the device in
use (`ShellPromptBar`, via `InputGlyph`), and the pointer is released through
`MouseCapture.watch_menu`. Menus play the `GameAudio.ui()` sounds: `move` when
the focus moves or an option steps, `accept` on a button, `back` on B / Esc,
`deny` on a greyed row, at the end of a slider and on B where there is nothing
to go back to (`ShellTheme.sound`, which also counts the calls for the tests;
silent in headless runs).

- **Main menu** (`menu_home.gd`, `main_menu.gd`): Continue (last map of the
  last played slot; greyed until there is one), Play, Events, Multiplayer,
  Garage, Settings, Help and tutorial, Save slot N, Quit. The build's
  `BuildInfo.version_string()` is in the bottom right corner. Background: the active bike with its rider on
  a slowly orbited turntable: one bike, one floor disc, one shadowed light.
- **Play / map select** (`map_select.gd`, `map_select_model.gd`): every
  playable map in `MapRegistry` with title, description, size, installed or
  not (with the missing-files note), and the best combo and best laps stored
  in the active slot. Left / right picks day, dusk or night on maps that
  support it. Maps that are not installed are listed greyed and explain why
  instead of launching.
- **Loading screen** (`loading_screen.gd`): preloads the launcher scene on a
  thread (first 30 % of the bar), then follows any `load_progress` signal the
  map emits (Oran Park's chunk streamer) and fades once the map session has
  been up for a few frames. Gives up after 90 s and shows the map anyway.
- **Multiplayer**: the existing LAN browser, with the shell's colours and a
  20 px font through `ShellTheme.control_theme()` (its default 16 px font was
  11 px tall at 1280x720); connecting goes through the loading screen into
  the existing join flow.
- **Garage**: the existing garage menu for the active slot.
- **Settings** (`settings_screen.gd`), four tabs:
  - Graphics: quality preset, in order of quality: Low, Mini PC, Balanced,
    High (`Quality.Preset` 3, 0, 1, 2; calls `Quality.apply`), resolution
    scale (Preset or 50 - 100 %), upscaler (preset default / bilinear / FSR),
    V-Sync, frame rate cap (Off, 30 .. 144; `Engine.max_fps`), fullscreen.
    The engine arguments `--max-fps`, `--fixed-fps` and `--disable-vsync`
    win over the saved cap and V-Sync for that run (benchmarks rely on it).
  - Audio: master, effects, ambience and music volume, one slider per bus of
    `AudioBuses` (`Master`, `SFX`, `Ambience`, `Music`).
  - Gameplay: handling mode, rail highlight (auto / on / off), link to the
    existing controls and key-binding screen.
  - HUD: speed readout, stunt HUD, scoreboard, minimap, button prompts,
    riding hints, rider name tags, telemetry readout (off by default: the
    ride HUD is then speed, bike, handling mode, power map with LIFT CONTROL,
    battery and regen; on adds the bars, wheel loads and frame times).
- **Save slots** (`slot_picker.gd`): three cards with rider level, cash, bike
  count, time ridden, last map and handling. A / Enter makes a slot active,
  Del / X empties one after a confirmation (default answer: keep).
- **First run** (`first_run.gd`): shown once. Page 1 asks Realistic or Arcade
  (cannot be skipped). The answer is the player's default
  (`GameSettings.set_default_handling`, global key `default_handling`): the
  active slot rides in it, and so does every slot that has no handling choice
  of its own yet, whichever slot is picked afterwards. H, the pause menu and
  Settings still change one slot only. Page 2 is a one-screen controls primer for the device
  in use with two buttons: "Ride the tutorial" and "Skip to the menu".
- **Help and tutorial** (`ui/help_screen.gd`, text in `ui/help_content.gd`):
  "How to ride", seven pages: riding, power maps and lift control, Realistic
  and Arcade, wheelies and stances, jumps and air tricks, grinds (with
  pop-off), cameras and tools. Every row shows the buttons of the device in
  use and follows rebinding. "Play the tutorial" starts the tutorial again.
  The same screen is "How to ride" in the pause menu.
- **Events** (`events_screen.gd`): the events of `EventCatalog.menu_rows()`
  grouped by map, with type, description, medal targets, rewards and the
  slot's best. A / Enter starts the event: the map loads behind the loading
  screen and `EventsAdapter.start_pending` then asks the map's
  `EventDirector` (the city maps and the testbed have one) to start it,
  until it accepts or two minutes have passed.
  Events that are locked or on a map that is not installed say why instead.
  All access goes through `EventsAdapter` (`events_adapter.gd`), which loads
  the catalogue by path and returns an empty list when it is absent or
  broken; the page then says there are no events.

## Tutorial

`Shell.launch_tutorial(tree)` loads `res://shell/tutorial_map.tscn`
(`TutorialMap`, a `MapSession` built in code: a flat pad, a kicker, a deck
with a rail; no asset files). `TutorialGuide` shows one step at a time in a
panel at the top, with the buttons of the device in use and a progress bar,
and `TutorialModel` holds the rules (pure, `update(dt, state)`).

| Step | Bike | Done when |
| --- | --- | --- |
| Throttle | tier 1 starter | 23 km/h held for 0.25 s |
| Brakes | | stopped after rolling |
| Steer and lean | | 40 degrees of turn each way, both wheels down |
| Power maps | lent `southerly_20`, in STREET | switched to another map and back |
| Wheelie | | front wheel up for 1 s in total |
| Jump | | 0.22 s with both wheels off the kicker |
| Grind | | 0.6 s on the rail in total |
| The garage | | opened and closed |
| Riding with others | | a card: Main menu, Find a LAN game, Keep riding here |

- The first steps are on the tier 1 starter bike whatever the player owns.
  From the power-map step on the rider is lent a bigger bike, because the
  starter has one map and cannot lift its front wheel (3 degrees with the
  weight back and the throttle pinned), and the tier 2 bikes do not lift it
  in STREET either. Nothing is bought or saved by the loan; "Keep riding
  here" puts the rider back on their own bike.
- The grind lane is a 0.6 m deck with a level rail from its end: riding
  straight off the end locks the pegs on in both handling modes.
- Skipping: Enter (keyboard) or the pause menu's "Skip this step" skips one
  step, "End tutorial" leaves. The back-to-spawn key (Backspace) puts the
  bike back at the step's start. Riding hints are off while the tutorial
  runs.
- `tutorial_done` (global settings) is set when the tutorial ends or is
  left. It is offered once by the first-run flow, which `--no-first-run`
  skips, and can be replayed from Help and tutorial at any time.
- The yard is not a `MapRegistry` map: it never becomes the slot's last map
  and has no ride map and no LAN client.

## In the ride

- **Pause menu** rows: Resume, Map (maps with roads), Garage, Settings,
  Controls, How to ride, Handling, Return to main menu, Quit to desktop.
  Settings and How to ride open over the pause menu; settings apply at once.
- **Prompt row** (top left, `RideControls.RIDE_PROMPTS`): throttle, brakes,
  wheelie, hop, stunt, power map, camera, pause. Glyphs of the device in use.
- **Riding hints** (`ui/ride_hints.gd`, under the prompt row): a short text
  with its buttons when something happens for the first times in a session:
  front wheel up, in the air, lift control stepping in, a loop-out, a crash,
  a rail nearby, pegs on a rail, and what the handling mode changes. Each
  hint shows twice per session at most (the rail hint three times) and they
  can be turned off (Settings, HUD, Riding hints). `RideHints.pick(state,
  shown)` is the pure choice.
- **Venue scenes** now carry `RideControls` like the city maps: Esc pauses,
  P is the drone camera. The venue's own keys became remappable actions:
  next layout `L` (`venue_next_layout`), next start point `O`
  (`venue_next_spawn`; it used to be P).
- **Ride map** (`ride_map.gd`, `ride_map_model.gd`): a minimap bottom right
  and a full map on `M` (`toggle_map`, remappable). Roads come from the road
  graph (Tokyo) or the streamer's `road_polylines` (Oran Park, 3 km around
  the player) and are drawn once into a 1024 px texture; only the markers
  are updated, ten times a second. Markers: you, other online riders,
  safehouses, venues, hero grind spots, named places. Names that would
  overlap are left out. Maps without road data have no ride map.
- `ShellRide.attach(session, host)` is the one hook the maps call
  (`map_gameplay.gd`, `venue_scene.gd`); it adds the ride map and pause rows,
  applies the HUD toggles, records the last map and counts play time.

### HUD zones

`HudZones` (`game/ui/hud_zones.gd`) is the one place that says where each part
of the ride HUD goes, in 1920x1080 canvas units (the canvas is stretched, so
1280x720 is the same layout at two thirds the size):

| Zone | Owner |
| --- | --- |
| top left | button prompt row, riding hints |
| left, middle | venue lap panel (`VenueHud`), its lap flash under it |
| bottom left | bike info lines |
| top centre | wanted stars, then the event run panel and result card |
| centre | toasts, countdown, landing stamp, banked popup |
| bottom centre | event start prompt, ending 34 px above the speed readout |
| top right | scoreboard, 112 px to 340 px at most |
| right, middle | cash, level, combo panel (`StuntHud`): ends 14 px above the minimap and grows upwards; under a long scoreboard it drops the title badge, then feed lines, then the freshness line |
| bottom right | minimap, telemetry bars under it |

The garage and the full-screen map hide the whole ride HUD while they are
open (`HudZones.cover(tree, key, on)`; every HUD root calls
`HudZones.register`), so nothing shows through them. The venue lap panel
steps aside while an event is running (the event panel has the clock and the
targets); its own targets are labelled FREE LAP because they are the venue's
flying-lap targets, not those of the event that starts at the same line.

## Quitting

`Shell.quit_game(tree)` is the one way out (main menu Quit, pause menu Quit
to desktop): it lets every `shell_ride` node record its play time, saves,
frees the pointer, arms the exit watchdog and calls `quit()`. Closing the
window saves and arms the watchdog too.

The watchdog exists because the engine can hang at exit on Wayland. Measured
with `game/tests/quit_probe.sh` under a private `kwin_wayland --virtual`:

| Run | Result |
| --- | --- |
| Quit from the main menu, 12 runs, no watchdog | 0 hung |
| Quit from the pause menu in Tokyo, 12 runs under gdb, no watchdog | 2 hung |
| The same, 12 runs with `--no-exit-watchdog` | 2 hung |
| The same, 24 runs with the watchdog | 0 hung; 2 runs were ended by the watchdog after 4.06 s and 4.07 s |

In both hung runs gdb shows the main thread inside the engine's shutdown,
joining the display server's "Wayland Events" thread, and that thread blocked
in `poll()`; no game script or game thread is on any stack
(`STACKS=1 game/tests/quit_probe.sh --ride=tokyo` writes them to
`build/quit_probe/hang_<n>.txt`). By then the game's own quit path has
finished: the save is written before `quit()` is called. So the hang is in
the engine, not in the game's quit path, and it has only been seen under the
virtual compositor; a real desktop session was not tested.

The watchdog (`ExitWatchdog.arm`, `game/input/exit_watchdog.gd`, Linux with a
display only; it depends on nothing else because the input autoload uses it
and that one is in the dedicated server's pack) starts a
small shell helper before `quit()`. After 4 s it kills the game's process if
that process is still the same one (it compares the start time in
`/proc/<pid>/stat`). A normal exit takes 0.2 to 0.4 s, so the helper usually
finds nothing to do.

## Save slots on disk

```
user://saves/slot_1.json .. slot_3.json    one rider each
user://saves/slot_N.json.bak               previous good copy of that slot
user://saves/index.json                    active slot, last played slot
user://saves/global.json                   settings shared by all slots
user://saves/backup/                       legacy copy, emptied slots, corrupt files
```

- **Migration**: the first start with slots copies the old single save
  (`user://save.json`) into `backup/` and then into slot 1. The original file
  is left where it is and never written again, so older frozen test builds
  keep working with it (and no longer share progress with new builds).
- **Corruption**: an unreadable slot file is copied to `backup/` and the
  slot's `.bak` is loaded instead; with no `.bak` the slot starts empty. An
  unreadable legacy save is kept in `backup/` and slot 1 starts empty.
- **Emptying a slot** moves its files to `backup/`; nothing is deleted.
- Writes go to a temp file first, then replace the slot file.
- Headless runs keep everything in memory, as before. `SaveGame.use_path()`
  (single file) still works for the older tests; `SaveGame.use_slots(dir)`
  is the slot equivalent.

Per slot: progression, wallet, garage, scores, lap times, handling mode, rail
highlight. Global (`global.json`): graphics, audio, HUD toggles, player name,
first-run flag, tutorial flag.

## Tests

```
godot --headless --path game -s res://tests/shell_save_test.gd       slots, migration, corruption
godot --headless --path game -s res://tests/shell_settings_test.gd   settings round trip, buses
godot --headless --path game -s res://tests/shell_menu_test.gd       menus by synthetic key / pad events, map listing, venue keys
godot --headless --path game -s res://tests/ride_map_test.gd         map model and markers
godot --headless --path game --fixed-fps 120 -s res://tests/tutorial_test.gd   tutorial rules, help and hint content, and the tutorial ridden in both handling modes
game/tests/shell_shots.sh                                            rendered PNG of every screen -> build/shell_shots/
RES=1280x720 game/tests/shell_shots.sh                               the same at 1280x720
SCRIPT=tutorial_test.gd game/tests/shell_shots.sh                    PNG of every tutorial step
game/tests/quit_probe.sh [runs] [--ride=tokyo] [--no-exit-watchdog]  repeated rendered quits, counts hangs (not in the manifest)
```

`shell_shots.sh` and `quit_probe.sh` source `scripts/lib/safe_env.sh`: private
save and config folders, a private compositor config, no controller rumble
(see PACKAGING.md). With `--ride=` the rendered run also takes the HUD layout
shots (`24_` .. `28_`: full combo panel under a long scoreboard, venue lap
panel, event prompt, garage and big map over the ride) and checks that the
HUD zones do not overlap.

The first four headless tests are in `scripts/tests.manifest` with the `core`
tag; `tutorial` is there without it.
