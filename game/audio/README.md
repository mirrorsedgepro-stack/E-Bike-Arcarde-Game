# Game audio (`res://audio`)

Everything here is synthesised in code at run time: no audio file is stored or
downloaded. **Nobody has listened to any of it.** It was built, analysed and
retuned on a machine without speakers, from levels, spectra, seams and pitch
tracks only (see "Measured" and "Checking it without ears"). The numbers below
say the mix is not clipped, not clicky, not aliased and not top-heavy; they do
not say it sounds good. Timbre, the music and the overall feel still need a
pass by ear.

## Hook-up

```gdscript
GameAudio.install(session)     # MapSession._assemble_player and Testbed._ready do this
GameAudio.install()            # MainMenu._ready: creates the director with no map (menu music, UI sounds)
```

`install()` creates one `GameAudio` node under the scene root (it outlives map
changes) and, given a host, binds it to that map. The director then finds, by
itself and again twice a second: the bike (group `player_bike`), the host's
`VfxDirector` (its already-unpacked `VfxBikeState` is reused; without one the
director reads `get_telemetry()` itself), the native `EBikeFeedback` node, the
grind players (moved to the SFX bus), the wailing police units (group
`police_units`), the traffic cars (group `npc_proxies`), other players' bikes
(group `remote_bikes`) and the rider's heat level (group `pursuit_client`).
Any of them may be missing. The host needs no particular type: `vfx`,
`feedback` and `map_def` are read when present (the testbed has no `map_def`
and gets the "open" ambience).

Silent by design: under `--headless`, with `--audio-driver Dummy`, on a
dedicated server or with `-- --no-audio`, `install()` returns `null`, no node
or player is created, nothing is synthesised and every static call is a no-op.
(`-- --force-audio` / `GameAudio.force_enabled` override that for tests.)

## API for menus / shell

| Call | Effect |
|---|---|
| `GameAudio.ui(&"move" / &"accept" / &"back" / &"deny" / &"purchase", volume := 1.0)` | menu click; works with no map loaded and while paused |
| `GameAudio.set_music(&"menu" / &"ride" / &"pursuit" / &"none" / &"auto")`, `get_music()` | music state; `auto` (the default) picks it from the game, see "Music" |
| `GameAudio.set_ambience(&"city" / &"suburb" / &"open" / &"none")` | ambient bed, cross-fades over 3 s (a map sets its own on install) |
| `GameAudio.set_map(map_id)` | same, from a map id (`tokyo*` city, `oran_park` suburb, others open) |
| `GameAudio.set_muted(bool)`, `is_muted()` | Master bus mute |
| `GameAudio.set_bus_volume(&"Master" / &"Music" / &"SFX" / &"Ambience", 0..1)`, `get_bus_volume(bus)` | linear bus volume (plain `AudioServer` calls work just as well; `GameSettings` uses those) |
| `GameAudio.bike_voice = GameAudio.BikeVoice.AUTO / SAMPLES / NATIVE` | who voices the bike, see below |
| `GameAudio.instance()` | the director or `null`; `.play_oneshot(id, gain, pitch, priority)`, `.get_stats()` (loops, one-shots, sirens, cars, bikes, music state, duck, heat, cost) |

## Buses (`res://default_bus_layout.tres`, loaded by Godot from its default path)

```
Master ─┬─ Music      menu / ride / pursuit loops
        ├─ SFX        AudioEffectHardLimiter, ceiling -1 dB: bike, tyres, impacts, UI, sirens, traffic, grinds, native synth
        └─ Ambience   beds and detail loops
Master: AudioEffectHardLimiter, ceiling -0.3 dB (safety net under the sum of the three)
```

The four bus volumes are the player's sliders (`GameSettings`: Master / SFX /
Ambience 100 %, Music 80 % by default; the layout file carries the same 0 / 0 /
0 / -1.94 dB). **The balance is therefore not in the bus volumes** but in what
plays into them, so that every slider at 100 % is a sane maximum:

| Trim | Where | Value |
|---|---|---|
| bike layers | `AudioRideModel.LEVEL` | motor 0.50, PWM 0.05, regen 0.30, roll 0.32, skid 0.40, wind 0.50, chain 0.38 |
| ambience | `GameAudio.AMBIENCE_TRIM` | 0.32 (-10 dB) on the place gains of `AudioAmbience.PLACES` |
| music | `AudioMusic.TRIM` | menu 0.70, ride 0.43, pursuit 0.46 |
| sirens | `GameAudio.SIREN_DB` | -10 dB at <= 14 m |
| UI, one-shots | `GameAudio.UI_LEVEL`, `SHOT_LEVEL` | 0.70, 0.85 |
| traffic, other riders | `AudioTraffic.CAR_DB`, `BIKE_DB` | -8 dB at <= 8 m, -8 dB at <= 4 m |

`AudioBuses.ensure()` re-creates a missing bus (at its default volume) and
both limiters at run time.

## Who voices the bike

The project already has a real-time DSP synth (`native/feedback`, node
`EBikeFeedback`) for motor / tyres / wind / chain / impacts. Two bike voices
at once would be wrong, so `GameAudio.bike_voice` arbitrates:

* `AUTO` (default): the native synth when the node exists with
  `audio_enabled`; the sample loops below otherwise. The director moves the
  synth's player to the SFX bus and sets its `volume` to 0 while the tree is
  paused (it would otherwise hold its last note).
* `SAMPLES` (`-- --bike-audio=samples`): the loops; `audio_enabled` is set false.
* `NATIVE` (`-- --bike-audio=native`): never the loops.

Ambience, UI, sirens, traffic and music always come from here. The ride model
runs in every mode (the music ducks under its load and events); in the native
modes its loops are simply not played. **The native synth was not analysed or
changed in this pass**: every measurement below is of the sample loops.

## Sounds (`AudioBank.SOUNDS`, 36 ids, 1.24 MB of 16 bit mono in memory)

| Group | Ids | Driven by (`AudioRideModel`) |
|---|---|---|
| Motor | `motor_hub` (150 Hz hum + 900 Hz slot buzz), `motor_mid` (700 Hz gear whine over a 160 Hz tone), `motor_hv` (900 Hz inverter tone + octave), `motor_regen`, `motor_pwm` | loop picked from the spec: rear hub / mid-drive / pack >= 150 V; pitch 0.4 .. 2.2 = rear wheel spin x gear ratio against kv x volts; level = max(power / peak power, 0.55 x throttle), turned down by up to 28 % towards the top of the pitch range; `power_kw < 0` cross-fades to the regen loop; the PWM layer follows load |
| Tyre roll | `roll_asphalt`, `roll_wet`, `roll_gravel`, `roll_dirt`, `roll_mud`, `roll_sand`, `roll_grass`, `roll_wood` | surface under the rear wheel (wet flag -> `roll_wet` on sealed surfaces), level by speed, pitch 0.7 .. 1.35, two layers cross-fade on a surface change |
| Skid | `skid_squeal` (dry sealed), `skid_wet` (wet sealed), `skid_scrabble` (loose) | contact-patch slide speed: spin / lock slip plus the slip-angle component, 1.2 -> 9 m/s |
| Wind, chain | `wind`, `chain_rattle` | airspeed^1.5; speed x surface roughness + suspension hits (hub builds 55 %; the spec has no belt flag, so every bike rattles) |
| Impacts | `land_thump`, `land_hard`, `bottom_clunk`, `crash_clatter` | touchdown after > 0.12 s of air, scaled by `landing_impact` / 7 m/s; bottom-out edge; crash edge |
| UI | `ui_move`, `ui_accept`, `ui_back`, `ui_deny`, `ui_purchase` | `GameAudio.ui()` |
| Ambience | `amb_city_bed`, `amb_city_detail`, `amb_suburb_bed`, `amb_birds`, `amb_cicadas` | `AudioAmbience`: place per map id; the bed gives way by up to 40 % as the wind comes up |
| Sirens | `siren_wail`, `siren_yelp`, `siren_hilo` | `AudioSirenBank`: the 3 nearest units with the siren flag inside 240 m; cars wail and yelp within 45 m, trail bikes use the two-tone |
| Traffic | `npc_car` (60 Hz engine hum + tyre roll) | `AudioTraffic` + `AudioNearestPool`, see "Other road users" |

The sirens are generic textbook sweeps, not a recording or imitation of any
real force's unit. The NPC visual's own two-tone player is turned down to
-80 dB for units this director hears, so a siren is never doubled.

## Music (`AudioBank.MUSIC`, `AudioMusicLib`, `AudioMusic`)

Three loops, synthesised like everything else (sines with one or two weak
overtones, filtered-noise percussion), 22.05 kHz 16 bit mono:

| Id | Tempo, key | Length | What plays |
|---|---|---|---|
| `music_menu` | 80 BPM, A minor (Am F C G) | 8 bars, 24.0 s | pad, sparse arp with echo, long bass notes, a soft kick on the one |
| `music_ride` | 110 BPM, D minor (Dm Bb F C) | 16 bars, 34.9 s | bass in 8ths, arp with echo, pad, kick / snare / hats, a lead line in the second half |
| `music_pursuit` | 140 BPM, E minor (Em C Em D / Em C G D) | 16 bars, 27.4 s | galloping 16th bass, four-on-the-floor, 16th arp, pad |

**Memory: 3.63 MB** for the three (1.01 + 1.47 + 1.15), built on worker
threads: about 1.5 s of CPU each (2 - 2.5 s wall for all three in parallel on
a loaded machine), never on the main thread. The menu loop is queued when the
director is created with no map, ride and pursuit when a map binds; until a
loop exists its track stays at zero and then fades in. With the Music bus
muted or at zero nothing is built or played.

**State** (`AudioMusic`, pure logic): `auto` plays `menu` while no map is
bound, `ride` in a map and `pursuit` while the rider is wanted. The heat level
is polled 4 times a second from the map's `PursuitClient.get_pursuit_view()`
(group `pursuit_client`; single player and online), falling back to
`WorldSimHost.mirror.view` (group `world_sim_host`). `host.sim` is never
touched. Hysteresis: pursuit starts after 0.5 s of heat > 0 and ends after 6 s
of heat = 0, so a flickering heat level does not flap the music.
`GameAudio.set_music()` overrides `auto` with a fixed state or `none`.

**Cross-fade**: equal power, 2.5 s (1.0 s into pursuit), one player per track;
a track that has faded out is stopped and restarts from its top.

**Ducking** is smoothed gain automation on the three music players (not on
the Music bus: that volume is the player's slider). The dip is the largest
of: engine load (up to 4 dB at full power), a siren close by (up to 7 dB;
full inside 15 m, none beyond 90 m), an impact (`hit()`: crash 10 dB held
0.8 s, hard landing 5 dB) and the pause menu (5 dB). Attack ~0.08 s, release
~0.9 s. The music players sit under the always-processing director, so the
menu loop plays with no map and while the tree is paused.

## Other road users (`AudioTraffic`, `AudioNearestPool`)

Positional `AudioStreamPlayer3D` voices on the SFX bus, pooled and created
once, never one per NPC:

| Who | Found by | Voices | Radius | Sound |
|---|---|---|---|---|
| traffic cars, vans, buses, police cars | group `npc_proxies`, `npc_type` 0 / 1 / 2 / 4 / 5, `speed` (or `linear_velocity`) | nearest 5 | 55 m | `npc_car`, pitch 0.75 .. 1.6 and level by speed (vans x0.86, buses x0.72 pitch) |
| other players' bikes | group `remote_bikes`, `linear_velocity`, `throttle` (optional), `get_spec()` (optional) | nearest 4 | 70 m | the motor loop of their drive type, pitch 0.5 .. 2.0 by speed, level by throttle (silent parked) |

Everything is duck typed (no class from `game/net` is referenced). Attenuation
is inverse distance from 8 m (cars) / 4 m (bikes) with Godot's linear fade to
silence at the radius and a distance low-pass (`attenuation_filter_cutoff_hz`
3.5 kHz). Doppler is computed by hand at 15 Hz from the source's and the
listener's velocity (clamped to +-20 %); the engine's own doppler tracking is
off. Sirens have no doppler.

Selection: every 0.5 s the bikes are ranked at once and a scan of the car
proxies starts, 32 per frame (300 proxies = 10 frames), so no frame pays for
the whole crowd. A source that holds a voice is ranked as if 15 % closer and
keeps it out to 110 % of the radius: two cars at the same distance do not
trade the voice. Voices follow their node at 30 Hz. Paused or with no map,
all of them stop.

Not voiced: pedestrians, police trail bikes (siren only), helicopters,
roadblocks.

## Budget

* Players: **12 looping + 4 one-shot + 3 music non-positional, 3 siren + 5 car
  + 4 remote-bike positional = 31**, created once; the count never changes
  (`GameAudio.MAX_PLAYERS`). Loops below -54 dB are stopped, not mixed at
  zero. One-shots go through `AudioVoicePool` (priorities: UI 100, crash 90,
  hard landing 70, landing 60, clunk 40; a full pool drops the less important
  sound).
* Memory: 1.24 MB of effects + 3.63 MB of music = 4.9 MB of sample data.
* Synthesis: lazily per id on the worker pool (`AudioBank.prebuild`), never on
  the main thread except a UI sound clicked before its buffer exists (a few
  ms). The 36 effects: ~140-150 ms wall on 16 threads (measured on a busy
  machine, load average 5-8; ~2 s of CPU summed under that load, ~0.5 s on a
  quiet one). Music: see above.
* Per frame (all measured on a machine at load average 5-8, so read them as
  upper bounds): one `AudioRideModel.step`, one `AudioMusic.step`, at most 12
  + 3 volume / pitch writes, up to 32 traffic candidates, up to 5 or 4
  position writes. In a real Tokyo session, in a tight loop: **38 us per
  `advance()`** (ride model 6.4, music 3.2, ambience 4.4, traffic 4.0, the
  rest bookkeeping); the same call inside real frames averages 80-100 us
  (cold caches). What this pass added is about 12 us of that (the ride model
  now also runs when the native synth voices the bike: +4.7; music 3.2;
  traffic 4.0). No per-frame sample generation anywhere.

## Measured (the retune, before -> after)

`tools/spectro_summary.py` on the preview render. "At max" means the loop's
spectrum moved up by the highest pitch scale the game plays it at.

| What was wrong | Before | After |
|---|---|---|
| `motor_mid` at max pitch: energy in the harsh 2-5 kHz band / centroid | 69 %, 2706 Hz (strongest line 366 -> 2860 Hz over the range) | 8 %, 1367 Hz (280 -> 1540 Hz) |
| `motor_hv` at max pitch: 2-5 kHz / above 5 kHz / centroid | 56 % / 38 % / 4684 Hz | 14 % / 2 % / 2132 Hz |
| `motor_hub`: lowest partial at standstill (inaudible on small speakers) | 32 Hz | 60 Hz |
| motor pitch range | 0.32 .. 2.5 | 0.4 .. 2.2, level -28 % at the top |
| `roll_wet` at max pitch: above 5 kHz / above 8 kHz | 69 % / 37 % | 15 % / 1 % |
| `roll_asphalt`, `roll_grass` at max pitch: above 5 kHz | 42 %, 62 % | 8 %, 11 % |
| tyre-roll pitch range | 0.6 .. 1.77 | 0.7 .. 1.35 |
| `skid_wet` at max pitch: above 5 kHz | 42 % | 21 % |
| `chain_rattle`: energy in 2-5 kHz | 82 % | 30 % |
| `motor_pwm`: above 8 kHz, layer level | 19 %, 0.10 | 3 %, 0.05 |
| `siren_hilo`: spectral click at the tone change (ratio to the rest of the loop) | 3.26 (8 ms linear gaps) | 0.02 (15 ms phase-continuous glide) |
| sirens: 2-5 kHz share, level at 10 m | 5-10 %, -11.3 dBFS RMS | 2-5 %, -15.0 dBFS |
| ambience bed, parked in the city | -19.7 dBFS (louder than the bike at a 25 km/h cruise; the loudest layer for 9.0 s of the 20 s ride) | -29.6 dBFS (loudest for 0.0 s) |
| flat out at 100 km/h (high-voltage bike), sum of the bike layers + bed | -12.3 dBFS RMS | -15.1 dBFS |
| UI accept | -21.1 dBFS | -19.0 dBFS |
| 20 s ride mix: peak / RMS / samples over the SFX limiter ceiling | 0.921 / -16.1 dBFS / 0 | 0.752 / -19.6 dBFS / 0 (with music: 0.725 / -19.0 / 0 over the Master ceiling) |

What was already fine and still is: no sound has a DC offset above 0.0001, a
sample at full scale or a flat top; every loop seam is below the largest step
inside its own loop (step ratio <= 0.74, slope ratio <= 0.88; click ratio
<= 0.47 except `chain_rattle` 1.58, whose content is clicks); nothing is
generated from naive saws or squares, the share of energy in the top 10 %
below Nyquist is <= 1.05 % (`roll_gravel`) and nothing folds above the mixer's
Nyquist at any pitch the game uses.

Motor pitch against rpm (run-ups, strongest spectral line), monotonic for all
three: hub 0 -> 38 km/h, pitch 0.40 -> 1.79, 68 -> 272 Hz; mid 0 -> 65 km/h,
0.40 -> 1.82, 76 -> 1288 Hz; high-voltage 0 -> 114 km/h, 0.40 -> 1.90, 424 ->
1732 Hz. Load at a steady 60 % of top speed (mid-drive): coast -37.5 dBFS,
half throttle -24.4, full -19.4, regen -23.1 (a different loop, 814 Hz
centroid). **Level tracks load; timbre barely does** (centroid 849 -> 895 Hz
from coast to full throttle): the only load-dependent colour is the quiet PWM
layer.

Loudness relations after the retune (dBFS RMS / dB(A), every slider at its
default):

| Scene | Level |
|---|---|
| parked, city bed / suburb bed | -29.6 / -32.2, -32.0 / -31.5 |
| mid-drive cruise at 25 / 50 km/h (bike + bed) | -24.5 / -26.2, -21.3 / -22.2 |
| mid-drive full throttle at 50 km/h | -18.0 / -18.8 (motor -19.7, roll -26.3, wind -28.2) |
| high-voltage bike, 100 km/h: coast / cruise / full throttle | -17.1, -16.5, -15.1 (wind -19.2, roll -22.1, motor -36.0 / -25.0 / -19.5) |
| siren at 10 / 50 / 150 m; three at 10 / 30 / 60 m | -15.0, -27.7, -43.7; -14.2 |
| crash, hard landing (1.15 s / 0.55 s RMS; peaks 0.81) | -23.3, -24.6 |
| UI move / accept / back / deny / purchase | -22.3, -19.0, -18.7, -15.0 (-23.7 dB(A)), -20.0 |
| music menu / ride / pursuit | -20.8 / -26.8, -24.8 / -29.9, -24.2 / -28.7 |
| music under a close siren, under a crash | -31.2, -34.8 |
| car at 50 km/h, 5 / 15 / 40 m; five cars 6 .. 45 m | -24.3, -31.7, -48.7; -24.4 |
| another rider at full throttle, 5 / 20 / 50 m | -22.0, -36.3, -52.2 |

In the 20 s ride the motor is the loudest layer for 11.8 s, the skid for
2.5 s, the music for 3.5 s (coasting and airborne), the ambience never.

Known weak spots the numbers show: the music is bass-and-low-mid heavy (9-21 %
of its energy below 150 Hz, 50-75 % in 150-500 Hz, 16-28 % in 500 Hz - 2 kHz,
nothing above 5 kHz; 4.6-6 dB quieter A-weighted than flat), so it will sound
dull rather than harsh; the tyre-roll hiss on asphalt / wet / grass still has
41-48 % of its energy in 2-5 kHz at top speed (broadband noise, at layer level
0.32); `skid_squeal` is a loud narrow tone by nature (80 % in 500 Hz - 2 kHz).

## Checking it without ears

```
scripts/test_all.sh --only="audio"                                    # audio logic / audio session / audio testbed
godot --headless --path game -s res://tests/audio_logic_test.gd      # AUDIO LOGIC TEST: PASS
godot --headless --path game -s res://tests/audio_session_test.gd    # AUDIO SESSION TEST: PASS (real map + bike)
godot --headless --path game -s res://tests/audio_testbed_test.gd    # AUDIO TESTBED TEST: PASS (testbed scene)
godot --headless --path game -s res://audio/tools/render_audio_preview.gd
python3 game/audio/tools/spectro_summary.py build/audio_preview [--json report.json]    # numpy
```

The preview tool writes to `build/audio_preview/` (git-ignored): every sound
and music loop, a run-up and a load-step render per motor type, a siren pass,
the 20 s ride mix with and without music, one stem per layer, and three
tables (`sounds/manifest.json`, `motor_tracks.csv`, `balance.csv`). The Python
script prints, per sound: peak, RMS, crest factor, dB(A), DC, clipping, band
shares, the near-Nyquist share, loop-seam step / slope / spectral-click ratios
and the same band shares at the top of the pitch range; then motor pitch
tracking and load steps, which stem carries the ride, and the loudness table.
It flags CLIP, DC, SEAM, HARSH, NYQUIST and FOLDS; the current render has no
flag.

Limits of the method: the offline mixer is a plain linear resampler and a
clamp, not Godot's resampler or limiter; positional gains are the inverse
distance law and the linear fade only (the distance low-pass and panning are
not modelled); dB(A) is a frequency weighting, not a loudness model; and
"harsh" is a band share, not a judgement.

## Not done

* Nobody has listened: timbre, the music's arrangement and the whole balance
  are measured, not heard.
* The native `EBikeFeedback` synth (the default bike voice when the extension
  has it) was not analysed.
* The motor's timbre hardly changes with load (level does).
* Music is mono, three fixed loops, no stingers for busted / escaped, no
  per-map variation.
* Helicopters, police trail bikes and pedestrians make no engine / rotor /
  voice sound; sirens have no doppler.
* Tail-scrape and brake squeal exist only in the native synth.
* Reverb / occlusion: none.
