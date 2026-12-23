# Game shell

Everything around the ride: main menu, save slots, map select, loading
screen, settings, first-run flow, the pause menu's extra rows and the in-ride
map. Code lives in `game/shell/`, `game/ui/ride_map*.gd` and
`game/settings/game_settings.gd`.

## Starting the game

| Command | Result |
| --- | --- |
| `godot --path game` | main menu (the project's main scene, `res://shell/main_menu.tscn`) |
| `godot --path game -- --map=oran_park --env=dusk` | straight into that map, no menu |
| `godot --path game res://maps/map_launcher.tscn -- --map=<id>` | straight into the map (unchanged) |
| `godot --path game res://maps/map_launcher.tscn` | the launcher's default map (unchanged) |
| `... -- --menu` | main menu, on either scene; wins over `--map=` |

Other flags: `--no-first-run` skips the first-run screens, `--save-dir=<dir>`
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
`MouseCapture.watch_menu`.

- **Main menu** (`menu_home.gd`, `main_menu.gd`): Continue (last map of the
  last played slot; greyed until there is one), Play, Multiplayer, Garage,
  Settings, Save slot N, Quit. Background: the active bike with its rider on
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
- **Multiplayer**: the existing LAN browser; connecting goes through the
  loading screen into the existing join flow.
- **Garage**: the existing garage menu for the active slot.
- **Settings** (`settings_screen.gd`), four tabs:
  - Graphics: quality preset (calls `Quality.apply`), resolution scale
    (Preset or 50 - 100 %), upscaler (preset default / bilinear / FSR), V-Sync,
    fullscreen.
  - Audio: master, effects and music volume. The `SFX` and `Music` buses are
    created at start if the project has none; players left on `Master` are
    routed to `SFX`. Nothing plays on `Music` yet.
  - Gameplay: handling mode, rail highlight (auto / on / off), link to the
    existing controls and key-binding screen.
  - HUD: speed readout, stunt HUD, scoreboard, minimap, input prompts, rider
    name tags.
- **Save slots** (`slot_picker.gd`): three cards with rider level, cash, bike
  count, time ridden, last map and handling. A / Enter makes a slot active,
  Del / X empties one after a confirmation (default answer: keep).
- **First run** (`first_run.gd`): shown once. Page 1 asks Realistic or Arcade
  (cannot be skipped), page 2 is a one-screen controls primer for the device
  in use.

## In the ride

- **Pause menu** rows: Resume, Map (maps with roads), Garage, Settings,
  Controls, Handling, Return to main menu, Quit to desktop. Settings opens
  over the pause menu and applies at once.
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
first-run flag.

## Tests

```
godot --headless --path game -s res://tests/shell_save_test.gd       slots, migration, corruption
godot --headless --path game -s res://tests/shell_settings_test.gd   settings round trip, buses
godot --headless --path game -s res://tests/shell_menu_test.gd       menus by synthetic key / pad events, map listing, venue keys
godot --headless --path game -s res://tests/ride_map_test.gd         map model and markers
game/tests/shell_shots.sh                                            rendered PNG of every screen -> build/shell_shots/
```

All four headless tests are in `scripts/tests.manifest` with the `core` tag.
