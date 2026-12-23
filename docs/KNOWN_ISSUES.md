# Known issues

Found by the Phase 5 QA runs (scripted play sessions through real input events,
soak runs, LAN sessions, packaged builds) on the Radeon 680M mini PC. Each entry
has the steps to see it and what was measured. Fixed items are listed at the end.

How the runs are made — all of them use their own save folder and, when rendered,
a private `kwin_wayland --virtual` compositor:

```sh
game/tests/e2e_play.sh tokyo kbm realistic               # reports + screenshots in build/e2e/<map>_<device>_<mode>/
game/tests/e2e_play.sh tokyo pad arcade
game/tests/e2e_play.sh oran_park kbm arcade --venues=keys
game/tests/e2e_play.sh oran_park pad realistic --veteran --venues=ride
game/tests/e2e_lan.sh 4 --gpu                            # build/e2e/lan/
game/tests/soak_test.sh all            # and: all --gpu    build/soak/
scripts/test_packaging.sh ; scripts/test_desktop_shortcut.sh --real
```

In the play-session reports a step marked `staged` was reached by placing the
bike (for example at the start of a rail) rather than by riding there; the action
itself is still done with key or pad events.

## Riding

### R1. The jump / bunny hop does not lift the bike  (bike physics)

Hold and release the jump control (Alt, middle click, pad A) on a flat street
at 23–29 km/h on the starter bike, with or without pulling back, hold times
0.35 – 1.2 s, keyboard or pad, Realistic or Arcade.

Measured (Tokyo, 8 attempts per run, 4 runs): airborne 0.00 s, both wheels off
the ground for at most 0.03 s, body rises 0.01 – 0.02 m. On a 25 kW bike
(`brickfielder_25`, Oran Park): both wheels off for at most 0.12 s. No air trick can be
started from flat ground. In the native core the crouch input moves the rider's
rest position and adds no vertical impulse on release. Kickers work: a Spot
Builder "Kicker S" at 26 km/h gives 0.47 – 0.50 s of air and +0.7 – 0.8 m, an
air trick in it scores.

### R2. Rails cannot be mounted in Realistic  (bike physics / grind)

Tokyo, rail `hero_street_mini_flatbar_01` (10.5 m long, 0.45 m high), approach
along the rail at 20–25 km/h and hop 2.0 – 5.0 m before it, on the line or
0.2 – 0.4 m beside it: never locked on in 6 attempts (3 runs, keyboard and pad;
the same on the Oran Park guard rail online). A consequence of R1: nothing
lifts the wheels 0.45 m. In Arcade the same approach locks on at the first
attempt (2.3 s, 10.5 m, 138 points), so the assist carries the bike on; a
Realistic rider cannot score on any street rail, and stays at 0 on the online
board next to Arcade riders (seen in the 4-client run: 138 / 137 / 137 / 0).

### R3. Arcade: the starter bike does not wheelie on the flat  (bike physics / assists)

Arcade, Bodgie 500, flat street, weight fully back (Shift, or right stick) and
full throttle from 4, 13 and 22 km/h: the pitch stays at about 3°, front wheel
light for 0.3 – 0.7 s (Tokyo, keyboard and pad). The first-run screen says
"Lean back to wheelie". It does come up on a slope (Oran Park MX approach:
31° for 2.2 s from 13 km/h). In Realistic the same bike lifts to 32 – 36° and
loops out within 0.7 – 1.2 s unless the rider gets off the throttle; a held
3 s wheelie at walking pace scores nothing because it is slower than the
stunt's minimum speed.

### R4. After a reset the bike can be left facing what it hit  (ride / reset)

Ride into a wall, press R. The bike is upright in the same place with the same
heading (measured: moved 0.0 m); there is no reverse or walk-back, so with the
nose on the wall the ways out are full steering lock with throttle or Backspace
(back to the spawn; on a pad: hold View). The
reset itself is sound: in each Oran Park venue the bike rode 12 – 14 m in the
5 s after a reset.

### R5. Keyboard, Realistic, rendered: two falls in the first 15 s of normal riding  (to confirm by hand)

`game/tests/e2e_play.sh tokyo kbm realistic`: following a lane at 30 km/h with tapped A / D
the bike went down twice (12.7 s at 19 km/h, 18.2 s at 14 km/h; 43 m in 45 s).
The same script headless (physics faster than real time, finer key timing): 81 m
in 20 s, no fall; with the pad or in Arcade: 307 m in 45 s, no fall. It may be
the script's coarse key timing at 60 frames per second rather than the
handling — worth five minutes with a real keyboard.

## Controls and HUD

### C6. Developer text in a distributable build on a map that is not installed  (shell)

A distributable build started on a map that is not installed shows developer
text ("Tokyo assets are not installed (scripts/models/process_user_models.sh
…)") and the debug HUD.

### C8. With the telemetry readout on, the debug text can reach the venue lap panel  (ui)

Settings, HUD, Telemetry readout on, F3 overlay open, inside a venue: the
overlay's text block (top left, up to 520 px tall) and the venue lap panel
(left edge, from 530 px) meet when the overlay is at its longest. Off by
default; the normal HUD has no overlap (see "Fixed" below).

## Saves and menus

Saving held in every session: cash, XP, the bought part,
the last map and the handling mode were the same after quitting and starting
the game again (`report_verify.json`, 13 checks, 0 failed, in all 5 sessions
that ran the relaunch: three rendered, two headless).

## World

### W4. Loading Oran Park leaks about 57 MiB each time  (world streaming / map)

`game/tests/soak_test.sh switch oran_park,oran_park 6` (headless): engine
memory (`Performance.MEMORY_STATIC`) after each reload of the map: 765 → 834 →
888 → 946 → 1004 → 1060 → 1116 MiB, RSS 997 → 1623 MiB, objects +185 per load;
node count and resource count do not grow, so it is data held outside the scene
tree. Tokyo ↔ Oran Park ten times: Tokyo's figure goes 502 → 1015 MiB, RSS
598 → 1590 MiB. Tokyo alone is fine: +1.8 MiB and +140 objects per reload.
A player who changes map or returns to the menu and back many times in one
sitting gains about 100 MiB of RSS per Oran Park visit.

### W5. Menu → ride → menu keeps 133 objects per loop

Ten loops on Tokyo (headless): objects in the main menu 3,596 → 4,793 (+133 per
loop, exactly), engine memory +1.45 MiB per loop, nodes 397 every time, RSS
flat after the first loop (588 → 620 MiB). Small; non-node objects that are
never freed.

### W6. A parked or teleported bike can bank a phantom combo  (stunts)

Hold the bike frozen a few centimetres above the ground for some seconds and
release it (any teleport does this): the scorer reads it as air time —
"BANKED +381 XP +$102" and "AIR +1,272 XP risk x1.75" without a stunt (seen by
the demo recorder on Tokyo; it pauses the scorer while it stages a shot).

### W1. Engine warning from the pedestrian renderer in rendered runs  (pedestrians)

`WARNING: [Physics interpolation] MultiMesh interpolation is being triggered
from outside physics process` from `ai/pedestrians/ped_visuals.gd:245` (called
from `sim/present/npc_presenter.gd:174` in `_process`), 14 – 17 times per
five-minute Tokyo session, 3 on Oran Park. Not printed headless. One
`Interpolated Camera3D triggered from outside physics process` for the main
menu's camera per start.

### W2. No traffic near the Oran Park town spawn  (to confirm)

45 s of riding from the Oran Park spawn: 0 vehicles and 6 pedestrians within
90 m, and the same in two more sessions (0 vehicles, 8 – 10 pedestrians, one
patrol car once). Tokyo in the same step: 4 – 5 vehicles, 2 – 9 pedestrians.
Online, the server sent 127 NPCs on the same map, so cars exist; they are sparse
around the spawn. With no patrol car about, 88 s of wheelies and street riding
in the town raised no wanted level in either Oran Park session.

### W3. Police: a patrol car does not always notice a wheelie in front of it

Tokyo, rendered, Realistic: 75 s of street riding with repeated wheelies and
then four starts 15 m in front of a patrol car raised no star (heat 0 after
88 s). Headless and in the pad session one star came after 4 – 25 s. The
Realistic wheelie on the starter bike is slower than `stunt_min_speed`, which
would explain it (see R3). A chase, once started, works: SEEN state, stars in
the HUD, "ESCAPED" with a $171 bonus at a safehouse, or busted with a $250 fine.

## Multiplayer

### M2. A short `lobby_grace_s` hands the picker role to the next player

When the first player picks a map other than the one their client is on, the
client reloads on it (5 – 9 s here) and is off the server meanwhile. With
`--lobby-grace-s=3` the empty server went back to its lobby and the second
player was made the picker. The default (60 s) is safe; do not set it below
about 20 s.

What worked in the LAN runs (1 server + 4 real clients, keyboard and pad,
3 Arcade + 1 Realistic, first client rendered): map picker for the first player
only, the others taken to the chosen map, own handling picker per player, all
four on each other's roster and receiving each other's bike snapshots
(about 3,000 each in 80 s), online board with four rows and the mode letter,
the spot record for `street_flatbar_01` (10.52 m, 138 XP) visible to every
client, server-side ledger (XP, cash, combos) per player, return to the lobby
when all had left, clean server shutdown, no errors in the server log.

## Quitting and long runs

### Q1. Rendered quits usually end through the exit watchdog  (engine, worked around)

Under `kwin_wayland --virtual` the engine did not shut down by itself after
*Quit* in 3 of 6 rendered starts of the game (the Wayland event-thread hang described in
SHELL.md "Quitting"); the game's exit watchdog ended the process after 4 s,
exit code 137. Saves were complete every time. A packaged build showed the hang
once in 9 runs when quit by its own timer rather than the Quit row (no
watchdog there: the process had to be killed).

### Q2. `ObjectDB instances were leaked at exit`

Printed by headless runs at exit: 2 instances on the testbed and Tokyo, up to
25 on Oran Park. No growth during play (see the soak numbers).

## Soak results

Headless figures are from `soak_test.sh all`, rendered ones from
`soak_test.sh all --gpu` (1920×1080); the rider follows the lane graph, resets
itself and pulls a wheelie every 40 s. Drift = median of the last fifth of the
samples minus the median of the second fifth.

Rides (RSS, video memory and nodes: early → late median; frame times in ms):

| Run | Length | RSS MiB | Video MiB | Nodes | Max orphans | Frame avg | Frame p99 | Worst frame | Errors / warnings | Verdict |
|---|---|---|---|---|---|---|---|---|---|---|
| Tokyo, headless | 20 min, 7.2 km, 8 resets | 617 → 517 | – | 5915 → 5915 | 0 | 6.91 → 6.91 | 12.8 → 12.1 | 81 | 0 / 0 | pass |
| Oran Park, headless | 20 min, 5.5 km, 29 resets | 1118 → 1164 | – | 14850 → 14725 | 61 | 6.90 → 6.90 | 10.6 → 10.3 | 79 | 0 / 2 | pass |
| Tokyo, rendered | 10 min, 3.6 km, 4 resets | 668 → 675 | 666 → 666 | 5915 → 5942 | 0 | 16.67 → 16.67 | 18.5 → 18.4 | 148 | 0 / 39 | pass |
| Oran Park, rendered | 10 min, 2.9 km, 18 resets | 1175 → 1180 | 804 → 808 | 14940 → 15132 | 0 | 16.67 → 16.67 | 19.3 → 19.7 | 31 | 0 / 40 | pass |

Rendered runs are capped at 60 frames per second by vsync, so 16.67 ms is the
cap, not the cost; headless frame times have no rendering in them. No frame-time
drift, no growth in nodes or orphans, video memory flat. The warnings are W1
(pedestrian MultiMesh) and Q2. Oran Park's RSS rises by about 2.9 MiB per
minute headless while new parts of the town stream in; engine memory is flat
(831 → 834 MiB between minute 3 and minute 17).

Loops (first and last sample on the same map, the first loop left out):

| Run | Loads | RSS MiB | Engine memory MiB | Video MiB | Nodes | Objects | Verdict |
|---|---|---|---|---|---|---|---|
| Tokyo ↔ Oran Park ×10, headless | 5.2 – 10.7 s | 1067 → 1590 | 784 → 1015 | – | 5890 → 5859 | 13549 → 14742 | **fail**, W4 |
| Tokyo ↔ Oran Park ×10, rendered | 2.2 – 5.1 s | 1036 → 1428 | 366 → 598 | 853 → 878 | 5790 → 5723 | 13314 → 14470 | **fail**, W4 (+58 MiB engine memory, +98 MiB RSS, +6 MiB video per round trip) |
| Menu ↔ Tokyo ×10, headless | 4.4 – 7.4 s | 588 → 620 | 304 → 317 | – | 397 → 397 | 3596 → 4793 | pass, W5 |
| Menu ↔ Tokyo ×10, rendered | 2.3 – 3.8 s | 754 → 791 | 212 → 227 | 396 → 397 | 405 → 405 | 3579 → 4786 | pass, W5 |

No engine error line in any soak run; orphan nodes 0 at every loop sample.

## Fixed during Phase 5 QA

* CI: the `GDExtension + headless Godot suites` job failed on both Phase 4
  pushes because it ran `python unit tests` without numpy / Pillow
  (`ModuleNotFoundError`). The suite is now tagged `python` and that job skips
  the tag (`scripts/ci.sh`); the Python job runs it as before.
* `scripts/desktop-shortcut.sh final` could install a half-written
  `build/dist/NAME.tmp` or a non-private package; `package.sh` left `NAME.tmp`
  behind on failure; the distributable pack contained the staged
  `export_presets.cfg` with build-machine paths, a manifest naming a car maker
  and a developer tool; `desktop-shortcut.sh list` printed an entry that did
  not exist; `final` deleted the old copy before the new one was complete and
  left a stale menu entry. All fixed, with `scripts/test_packaging.sh` and
  `scripts/test_desktop_shortcut.sh` to keep them so.

* Play-test findings C1 – C5, C7, S1 and two of C6 (fix round after the first QA pass):
  * **C7** the stunt HUD (cash, level, combo panel, stamps) was 0 × 0 and so laid
    out at the left edge; it fills the screen now, the demo recorder's run-time
    correction is gone, and the block ends above the minimap and makes room under
    a long scoreboard (`HudZones`, SHELL.md "HUD zones").
  * **C4** the venue lap panel moved to the left edge (it was drawn over the
    best-combo board); the garage and the full-screen map hide the ride HUD
    instead of showing it through themselves; the event start prompt ends 34 px
    above the speed readout. `shell hud zones` (and `shell_shots.sh`) check the
    rectangles at their fullest.
  * **C5** the venue panel's targets are labelled FREE LAP (they are the venue's
    flying-lap targets; an event starting at the same line has its own, standing
    start, in its prompt) and the panel steps aside while an event runs. The
    1:00 / 1:15 / 1:30 targets seen in the play session were authoring defaults
    of an older events build; the shipped files have measured ones.
  * **C1** controller: R3 + X map, R3 + B garage, hold View back to spawn
    (R3 + Y handling and R3 + Start LAN menu were there already); the prompts
    name them (CONTROLS.md, "Default controller bindings").
  * **C2** Spot Builder on a pad: X is delete only while it is open, B (or
    Start) is Done and the prompt row shows B.
  * **C3** the garage's footer, tab ends and detail panel, the LAN browser and
    the map / handling pickers name the buttons of the device in use; the
    first-run primer shows "R3 + X" / "R3 + Y" on a pad where it showed "-".
    (Before the first input the game still guesses "controller" when one is
    plugged in; the first key press or mouse movement switches.)
  * **S1** the first-run handling choice is the player's default: every slot
    without a choice of its own rides in it.
  * **C6** "Ridden not ridden yet" reads "Not ridden yet". The stale bike name
    after next-bike was the play script reporting the name from before the
    switch; the HUD line follows (checked in `shell hud zones`).
  * Events: tier 1 has its own, estimated, targets for the two stunt sessions
    (EVENTS.md); the "hold Back" hint follows the device in use.

* Scripts that started `kwin_wayland --virtual` used the desktop's `~/.config`
  (rewriting `kwinoutputconfig.json`) and some game launches wrote to the real
  `user://` folder; all go through `scripts/lib/safe_env.sh` now and
  `scripts/check_safe_env.py` (suite `script safety`, also run by `lint.sh`)
  enforces it.

* Multiplayer (fix round after the first QA pass):
  * **M1** clients moved to the server's map during their own load printed 7
    engine error lines at quit: chunk nodes built by worker threads and not yet
    parented were never freed when the scene was replaced mid-load
    (`chunk_streamer.gd`, `chunk_rail_loader.gd`). `e2e_lan.sh 4`: 0 of 4 clients
    with engine errors (was 3 of 4).
  * Short resets (reset key, put-backs, event starts) tripped the server's
    6 m step check because the client flagged a teleport only above 8 m. The
    client now flags every step the server would refuse
    (`NetBikeSource.is_reposition`), an unflagged jump is still a violation and
    flagged teleports are rationed by a small bucket (NETWORK.md).
  * A server started without a rail table no longer logs `spot_unknown_spot`
    against the client: one `rail_table_missing` warning at start-up, results
    quietly ignored.

* Automated runs rumbled a connected controller. The game now gates haptics
  (`game/feedback/haptics_gate.gd`) and every test, soak and recording script
  exports `EBIKE_NO_HAPTICS=1`.

## Not covered

* Riding between the Oran Park venues along the roads. The scripted rider got
  from the town to the pump track pad by road in 2 of 4 attempts (86 – 287 m,
  the venue was entered) but never completed the 4.4 km leg to the circuit or
  the 6.9 km leg to the motocross track: it could not find its way back onto
  the lane network from inside a venue (a lane route to the circuit exists: 81
  lanes, ending 398 m from the pad). That is a limit of the script, not a
  finding about the roads. Each pad was reached with the debug quick travel
  (F6 / F7 / F8, debug builds only) and ridden: venue entered, 20 – 49 m ridden,
  reset and ride on.
* The tutorial ride (the first-run screen was only checked up to "Skip").

* Force feedback, audio output and real controllers (the runs use the Dummy
  audio driver and injected pad events).
* Whether Plasma asks before starting the desktop entry on a real desktop (the
  tests check mode, ownership and `desktop-file-validate` in a throw-away HOME).
* LAN play between separate machines; the runs are on loopback
  (`game/tests/net_netns_test.sh` covers separate network namespaces).
