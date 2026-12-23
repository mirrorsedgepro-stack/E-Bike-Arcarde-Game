# Game audio (`res://audio`)

Everything here is synthesised in code at run time: no audio file is stored or
downloaded. **Nobody has listened to any of it** - it was built and tuned on a
machine without speakers, from levels, spectra and pitch tracks only (see
"Checking it without ears"). Treat every level and timbre as a first guess.

## Hook-up

```gdscript
GameAudio.install(session)     # MapSession._assemble_player does this; nothing else is needed
```

`install()` creates one `GameAudio` node under the scene root (it outlives map
changes) and binds it to the session. The director then finds, by itself and
again twice a second: the bike (group `player_bike`), the session's
`VfxDirector` (its already-unpacked `VfxBikeState` is reused; without one the
director reads `get_telemetry()` itself), the native `EBikeFeedback` node, the
grind players (moved to the SFX bus) and the wailing police units (group
`police_units`). Any of them may be missing.

Silent by design: under `--headless`, with `--audio-driver Dummy`, on a
dedicated server or with `-- --no-audio`, `install()` returns `null`, no node
or player is created, nothing is synthesised and every static call is a no-op.
(`-- --force-audio` overrides that for integration tests.)

## API for menus / shell

| Call | Effect |
|---|---|
| `GameAudio.ui(&"move" / &"accept" / &"back" / &"deny" / &"purchase", volume := 1.0)` | menu click; works with no map loaded and while paused |
| `GameAudio.set_ambience(&"city" / &"suburb" / &"open" / &"none")` | ambient bed, cross-fades over 3 s (a map sets its own on install) |
| `GameAudio.set_map(map_id)` | same, from a map id (`tokyo*` city, `oran_park` suburb, others open) |
| `GameAudio.set_muted(bool)`, `is_muted()` | Master bus mute |
| `GameAudio.set_bus_volume(&"SFX", 0..1)`, `get_bus_volume(bus)` | linear bus volume (plain `AudioServer` calls work just as well) |
| `GameAudio.bike_voice = GameAudio.BikeVoice.AUTO / SAMPLES / NATIVE` | who voices the bike, see below |
| `GameAudio.instance()` | the director or `null`; `.play_oneshot(id, gain, pitch, priority)`, `.get_stats()` |

## Buses (`res://default_bus_layout.tres`, loaded by Godot from its default path)

```
Master ─┬─ Music      (nothing plays here yet)
        ├─ SFX        AudioEffectHardLimiter, ceiling -1 dB: bike, tyres, impacts, UI, sirens, grinds, native synth
        └─ Ambience   beds and detail loops
```

`AudioBuses.ensure()` re-creates a missing bus at run time.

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

Ambience, UI and sirens always come from here.

## Sounds (`AudioBank.SOUNDS`, 35 ids, 1.2 MB of 16 bit mono in memory)

| Group | Ids | Driven by (`AudioRideModel`) |
|---|---|---|
| Motor | `motor_hub` (hum), `motor_mid` (gear whine), `motor_hv` (inverter scream), `motor_regen`, `motor_pwm` | loop picked from the spec: rear hub / mid-drive / pack >= 150 V; pitch = rear wheel spin x gear ratio against kv x volts; level = max(power / peak power, 0.55 x throttle); `power_kw < 0` cross-fades to the regen loop; the PWM layer follows load |
| Tyre roll | `roll_asphalt`, `roll_wet`, `roll_gravel`, `roll_dirt`, `roll_mud`, `roll_sand`, `roll_grass`, `roll_wood` | surface under the rear wheel (wet flag -> `roll_wet` on sealed surfaces), level and pitch by speed, two layers cross-fade on a surface change |
| Skid | `skid_squeal` (dry sealed), `skid_wet` (wet sealed), `skid_scrabble` (loose) | contact-patch slide speed: spin / lock slip plus the slip-angle component, 1.2 -> 9 m/s |
| Wind, chain | `wind`, `chain_rattle` | airspeed^1.5; speed x surface roughness + suspension hits (hub builds 55 %; the spec has no belt flag, so every bike rattles) |
| Impacts | `land_thump`, `land_hard`, `bottom_clunk`, `crash_clatter` | touchdown after > 0.12 s of air, scaled by `landing_impact` / 7 m/s; bottom-out edge; crash edge |
| UI | `ui_move`, `ui_accept`, `ui_back`, `ui_deny`, `ui_purchase` | `GameAudio.ui()` |
| Ambience | `amb_city_bed`, `amb_city_detail`, `amb_suburb_bed`, `amb_birds`, `amb_cicadas` | `AudioAmbience`: place per map id |
| Sirens | `siren_wail`, `siren_yelp`, `siren_hilo` | `AudioSirenBank`: the 3 nearest units with the siren flag inside 240 m; cars wail and yelp within 45 m, trail bikes use the two-tone; no doppler |

The sirens are generic textbook sweeps, not a recording or imitation of any
real force's unit. The NPC visual's own two-tone player (default bus, first
come first served) is turned down to -80 dB for units this director hears, so
a siren is never doubled.

## Budget

* Players: **12 looping + 4 one-shot non-positional, 3 positional (sirens) =
  19**, created once; the count never changes. Loops below -54 dB are stopped,
  not mixed at zero. One-shots go through `AudioVoicePool` (priorities: UI 100,
  crash 90, hard landing 70, landing 60, clunk 40; a full pool drops the less
  important sound).
* Synthesis: lazily per id on the worker pool (`AudioBank.prebuild`), never on
  the main thread except a UI sound clicked before its buffer exists (a few
  ms). Whole set: ~130-200 ms wall on 16 threads, ~0.5 s of CPU single
  threaded (GDScript loops; measured on a busy machine).
* Per frame: one `AudioRideModel.step` + at most 12 volume / pitch writes;
  ~25 us in a tight loop, 45-125 us measured inside real frames on a loaded
  machine. No per-frame sample generation.

## Checking it without ears

```
godot --headless --path game -s res://tests/audio_logic_test.gd      # AUDIO LOGIC TEST: PASS
godot --headless --path game -s res://tests/audio_session_test.gd    # AUDIO SESSION TEST: PASS (real map + bike)
godot --headless --path game -s res://audio/tools/render_audio_preview.gd
python3 game/audio/tools/spectro_summary.py build/audio_preview       # numpy
```

The preview tool writes every sound, a run-up per motor type, a siren pass and
a 20 s ride mix to `build/audio_preview/` (git-ignored) and prints peak / RMS /
DC / brightness; the Python script adds centroid, dominant frequency over time,
band shares and a loop-seam click check. Its mixer is a plain linear resampler:
good for levels and spectra, not a copy of Godot's resampling or limiter.

## Not done

* Other players' bikes and traffic make no sound; no doppler; no music.
* Tail-scrape and brake squeal exist only in the native synth.
* Reverb / occlusion: none.
