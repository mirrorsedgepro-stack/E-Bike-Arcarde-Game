# Playing E-Bike Sim

How to start, ride, earn, build a bike and ride with others on your own network.
The full key and button tables are in [CONTROLS.md](CONTROLS.md); what does not
work yet is in [KNOWN_ISSUES.md](KNOWN_ISSUES.md).

## Starting

| You have | Start with |
|---|---|
| A packaged build (`build/dist/ebike-sim-…/`) | `./ebike-sim.sh`, or the **E-Bike Sim** desktop / menu entry ([PACKAGING.md](PACKAGING.md)) |
| The source tree | `scripts/build.sh` once, then `tools/godot --path game` |

The first start asks two things:

1. **How the bike should handle.** *Realistic* is the raw bike: you hold the
   wheelie with throttle, rear brake and body weight and level the jumps yourself;
   stunts earn more XP. *Arcade* adds balance, wheelie and air assists. You can
   change it at any time (H while riding, the pause menu, the garage, Settings).
2. **Ride the tutorial or skip to the menu.** The tutorial is a two-minute ride on
   a closed course that teaches the controls one at a time; it is also under
   *Help and tutorial* later.

## Main menu

| Row | What it does |
|---|---|
| Continue | Back to the last map of the active save slot |
| Play | Map select: Tokyo, Oran Park and the physics testbed; time of day where the map has presets. A map whose data is not installed is listed as such |
| Events | Timed runs, sessions and deliveries per map, with your best and medal |
| Multiplayer | Servers found on your network, or type an address |
| Garage | Bikes, parts and wraps without loading a map |
| Settings | Video quality, audio, controls and remapping, handling |
| Help and tutorial | The tutorial and the controls pages |
| Save slot | Three slots; each has its own cash, XP, bikes and handling choice |
| Quit | Saves and exits |

Menus work with the keyboard (arrows, Enter, Esc), the mouse and a controller
(d-pad or stick, A, B). The prompt row at the bottom follows the device you last
touched.

## Riding

Keyboard and mouse:

| | |
|---|---|
| Throttle / front brake | W / S |
| Steer | A / D |
| Rear brake | Space |
| Weight back / forward | Shift / Ctrl |
| Jump (hold to crouch, release) | Alt or middle click |
| Stunt modifier (hold) | F or left click, then 1–7 in the air, 1–4 with the front wheel up |
| Reset where you are / back to the spawn | R / Backspace |
| Camera / look back | C / V |
| Map | M |
| Garage / next owned bike | G / N |
| Handling Realistic ↔ Arcade | H |
| Spot Builder | B |
| Photo camera | P |
| Pause | Esc |

Controller: left stick steers, right trigger throttle, left trigger front brake,
LB rear brake, right stick up / down moves your weight, A jumps, RB is the stunt
modifier, View (Back) resets and held for a moment takes you back to the start,
Start pauses. Hold the right stick down (R3) and press X for the map, B for the
garage, Y to switch Realistic / Arcade. The complete list, the virtual analog layer
for keys and the remap screen are described in [CONTROLS.md](CONTROLS.md).

Things worth knowing on the first ride:

* **Wheelie**: roll at walking pace, lean back and open the throttle. In
  Realistic you have to catch it — ease the throttle or tap the rear brake before
  it goes over. A coaching card explains each kind of crash the first times.
* **Stunts pay when the combo is banked.** A combo grows while you chain
  stunts and is banked when you ride normally for a moment; crash first and it is
  lost. Banked combos give cash and XP; the best one goes on the board top right.
* **Grinds**: rails and ledges that can be ground are marked on the map. Land on
  one with both wheels (or pegs) and keep the balance.
* **Police**: stunts, speeding, red lights, footpaths and collisions seen by a
  patrol car raise your wanted level (stars, top of the screen). Get out of
  sight and stay there, or reach a safehouse (green house icons on the map) to
  end the chase with a bonus. Stopped next to a unit means busted and a fine.
* **Battery and heat** are simulated: the power map (Z / X / Tab) trades range
  and motor temperature for punch.

### Maps

* **Tokyo** — city streets with traffic, pedestrians, signals, police, street
  rails and five events.
* **Oran Park** — a 1:1 town with three venues reached by road: the pump track,
  the race circuit and the motocross track. Each venue has a pad at its gate;
  ride onto it to enter. Events start from rings in the world or from the Events
  menu.
* **Testbed** — surface lanes, a wheelie strip, kickers, whoops and a foam pit
  for practice. Always available, also without the map data.

### Spot Builder

B opens it while riding (offline): choose a piece (kickers, rails, boxes),
aim, rotate, place. Pieces are saved per map. Controls are shown in the prompt
row and listed in [CONTROLS.md](CONTROLS.md#spot-builder).

## Cash, XP and the garage

You start with $500 and the Bodgie 500, a zip-tied 0.8 kW commuter. Banked
combos, events and police escapes pay cash; stunts and events give XP, and levels
unlock parts and bikes.

G (or the pause menu, or the main menu) opens the garage:

* **Bikes** — buy, select, sell. N cycles through the bikes you own while riding.
* **Battery, controller, motor, gearing, suspension, tyres, brakes, pegs / bars**
  — each part shows what it changes (power, top speed, range, weight, grip) before
  you buy; bought parts can be fitted, removed and sold.
* **Wraps** — colours and liveries.

Everything is saved to the active slot when you buy, when a combo is banked,
when you leave a map and when you quit.

## Events

*Events* in the main menu, or the rings in the world. Sixteen ship with the
game: sprints, circuit and motocross laps, pump-track laps, grind challenges,
stunt sessions and parcel deliveries on Tokyo, Oran Park and the testbed. Each
has bronze, silver and gold targets and keeps your best. Details: [EVENTS.md](EVENTS.md).

## Riding with others (LAN)

Multiplayer is for your own network only. One machine runs the dedicated
server; everybody else joins it.

1. On the machine that hosts (see `deploy/README.md` for a permanent install):

   ```sh
   tools/godot --headless --path game res://server/server_main.tscn -- --name="Shed" --map-select=first_player
   ```

   It listens on UDP port **42421** and announces itself on the local network.
2. On each player's machine: *Multiplayer* in the main menu. The server appears
   in the list by name; select it. If it does not appear (other subnet, firewall),
   enter the host's address. From a terminal: `./ebike-sim.sh -- --join=192.168.1.20`
   (append `:port` for a port other than 42421).
3. The first player on an empty server chooses the map for everyone; players who
   arrive meanwhile see who is choosing. Later players are taken to that map.
   When the last player has been gone for a minute the server returns to its
   lobby and the next player chooses again.
4. Everybody picks their own handling mode; the board shows it next to each name
   (R / A).

Online you see the other riders and their bikes, share the server's traffic,
pedestrians and police, compete on the best-combo board and on the per-spot
grind records, and your progression is kept by the server as well.

The server only accepts connections from private (LAN) addresses and must not
be exposed to the internet: do not forward port 42421 on your router.
[NETWORK.md](NETWORK.md) has the protocol and the server options.
