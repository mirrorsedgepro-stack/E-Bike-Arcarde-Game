# Feedback layer: controller haptics + procedural audio

Native code lives in `native/feedback/` (static library `ebike_feedback`, pure
C++20, no Godot headers). This file tells the integrator how the Godot wrapper
node should drive it, and is honest about what has never touched real hardware.

```
BikeSim (physics tick) ──BikeTelemetry+BikeInput──┬─► HapticsMixer.update() ─► HapticsFrame
                                                 │        ├─► DualSenseDevice.submit()      (hidraw, adaptive triggers + rumble)
                                                 │        ├─► Input.start_joy_vibration()   (Xbox / generic body rumble, via Godot)
                                                 │        └─► ITriggerRumbleBackend.submit() (Xbox impulse triggers, optional SDL3)
                                                 └─► AudioSynth.set_state()  ··lock-free··►  AudioSynth.render()  (audio thread / _process)
```

## Headers (include root `native/feedback/include`, plus `native/core/include`)

| Header | What |
| --- | --- |
| `ebike/feedback/haptics.hpp` | `TriggerEffect`, `HapticsFrame`, `HapticsConfig`, `HapticsMixer`, `to_xbox()` |
| `ebike/feedback/dualsense.hpp` | report builders (`ds_build_usb_report`, `ds_build_bt_report`, `ds_encode_trigger`, `ds_crc32`), `discover_dualsense()`, `DualSenseDevice` |
| `ebike/feedback/trigger_rumble.hpp` | `ITriggerRumbleBackend`, `NullTriggerRumbleBackend`, `make_sdl3_trigger_backend()` |
| `ebike/feedback/audio_synth.hpp` | `SynthConfig`, `SirenMode`, `AudioSynth` |
| `ebike/feedback/surface_feel.hpp` | `SurfaceFeelTable`, `default_surface_feel()` |

The library never links the physics core; it only reads the POD types in
`ebike/api.hpp`. Surface character comes from its own `SurfaceFeelTable`. To
keep one source of truth for texture strength, copy the core values once at
start-up:

```cpp
auto feel = ebike::feedback::default_surface_feel();
for (int i = 0; i < int(ebike::Surface::Count); ++i)
    feel.s[i].haptic_gain = float(ebike::surface_params(ebike::Surface(i)).haptic_gain);
mixer.set_surface_feel(feel);
synth.set_surface_feel(feel);
```

## Wrapper node: which thread calls what

### Setup (main thread, `_ready` / when the bike spec changes)

```cpp
mixer.set_config(HapticsConfig::from_spec(sim.spec()));   // torque / rpm / power / load references
synth.set_config(SynthConfig::from_spec(sim.spec()));     // + pole pairs: 4 mid-drive, 23 hub (override if known)
ds.open_first();                                          // false if no pad / no permission (last_error() == EACCES)
```

`open_first()` does one short blocking `ioctl` (firmware query). Do it at
start-up and from a ~2 s retry timer while `!ds.is_open()`; not every frame.
After a hot-unplug `is_open()` turns false by itself; call `close()` and resume
the retry timer.

### Physics tick (`_physics_process` / right after `BikeSim::advance`)

```cpp
const auto& tel = sim.telemetry();
const HapticsFrame& hf = mixer.update(tel, input, delta);   // delta = physics step
synth.set_state(tel, input);                                // lock-free publish to the audio side

if (ds.is_open())            ds.submit(hf);                 // never blocks (worker thread paces writes)
else /* Xbox / generic */    { XboxRumble x = to_xbox(hf);  // see "Xbox" below
                               Input::start_joy_vibration(device, x.high, x.low, 0.1); }
```

* Tick rate: anything from 60 to 240 Hz. All smoothing is time-based (`dt`).
  The DualSense writer is capped at 250 Hz and only writes when the report
  changed (plus a 1 s keep-alive), so calling `submit()` every tick is free.
* `HapticsMixer` and `set_state()` are single-threaded: call them from the
  physics thread only. `mixer.reset()` on respawn / scene change.
* On pause, focus loss and scene exit: `ds.submit(HapticsFrame{})` (or
  `ds.close()`, which restores triggers to Off and stops the motors) and
  `Input.stop_joy_vibration(device)`.
* Sirens are driven from game code (any single thread):
  `synth.set_siren(index 0..3, SirenMode::Wail|Yelp|HiLo|Off, gain 0..1, pan -1..1)`.
  The caller does distance attenuation and panning; there is no doppler.

### Audio

`AudioSynth::render(float* interleaved_stereo, int frames, int sample_rate)`
overwrites `frames * 2` floats in [-1, 1]. It takes no locks, never allocates,
and may run concurrently with `set_state()`.

**Option A (simple, start here): `AudioStreamGenerator` pushed from `_process`.**

```gdscript
# scene: AudioStreamPlayer with stream = AudioStreamGenerator
#   mix_rate = 48000 (match the project mix rate -> no resampling), buffer_length = 0.05
@onready var playback: AudioStreamGeneratorPlayback = $Player.get_stream_playback()
func _process(_dt):
    feedback.fill_audio(playback)        # implemented in the C++ wrapper
```

```cpp
void EBikeFeedback::fill_audio(const Ref<AudioStreamGeneratorPlayback>& pb) {
    int frames = pb->get_frames_available();
    if (frames <= 0) return;
    buf_.resize(frames);                                   // PackedVector2Array member, reused
    synth_.render(reinterpret_cast<float*>(buf_.ptrw()), frames, 48000);   // Vector2 = 2 floats (real_t float builds)
    pb->push_buffer(buf_);
}
```

Call `$Player.play()` first. Push **every** rendered frame; at 60 fps a
`buffer_length` of 0.05 s gives three frames of slack. If the game hitches for
longer the generator underruns (audible gap, no crash). Latency of this path
is roughly `buffer fill level + output_latency`, i.e. 30 to 65 ms.

**Option B (lower latency, do it once A works): custom `AudioStreamPlayback`.**
Subclass `AudioStream` + `AudioStreamPlayback` in the GDExtension and call
`synth.render(reinterpret_cast<float*>(buffer), frames, AudioServer::get_mix_rate())`
from `_mix(AudioFrame* buffer, float rate_scale, int32_t frames)`. That runs on
Godot's audio thread, which is exactly what `render()` was written for.
`AudioFrame` is two floats (left, right). Latency is then just `output_latency`.

**Project settings** (`project.godot`, not edited by this library):

```ini
[audio]
driver/mix_rate=48000
driver/output_latency=15
```

On this machine Godot talks to PipeWire through its PulseAudio driver
(`pipewire-pulse`); ALSA via `pipewire-alsa` is the fallback. 48 kHz matches
PipeWire's default graph rate, so there is no second resampler. If 15 ms
crackles on the mini-PC, raise to 20 to 25 ms before touching anything else.
Whether Godot 4.8 ships a native PipeWire driver was not checked.

Cost: about 0.9 % of one core at 48 kHz (measured by `ebike_feedback_tests` on
the build machine, Release, all voices and two sirens active).

## Xbox controllers

* **Body rumble: Godot.** `Input.start_joy_vibration(device, weak_magnitude, strong_magnitude, duration)`
  with `weak = frame.high_rumble`, `strong = frame.low_rumble`, `duration = 0.1`
  re-sent each physics tick (so a stalled game stops rumbling by itself). To
  save calls, only re-send when either value moved by more than ~0.02 or every
  50 ms. `Input.stop_joy_vibration(device)` on pause.
* **Impulse triggers (RT = wheelspin, LT = front lock-up): not available through
  Godot.** `frame.trigger_rumble_left/right` carry the values. The optional
  backend `make_sdl3_trigger_backend()` (build with `-DEBIKE_FEEDBACK_SDL3=ON`)
  sends them with `SDL_RumbleGamepadTriggers`. It is **experimental**: Godot
  4.5+ embeds its own SDL3 joypad driver, so this creates a second SDL instance
  that may contend for the same device. Details in
  `native/feedback/src/sdl3_trigger_rumble.cpp`. Default builds return `nullptr`.
  Suggested fallback while that is unresolved: mix
  `0.5 * max(trigger_rumble_left, trigger_rumble_right)` into the high motor.

## DualSense

* Discovery: `/sys/class/hidraw/*/device/uevent`, Sony `054C`, product `0CE6`
  (DualSense) or `0DF2` (Edge). HID bus `0003` = USB, `0005` = Bluetooth.
* USB: report `0x02`, 48 bytes. Bluetooth: report `0x31`, 78 bytes, sequence
  nibble, tag `0x10`, CRC-32 over `0xA2` + first 74 bytes.
* We set only: haptics-select + vibration flag (legacy `flag0 0x01` or v2
  `flag2 0x04`, chosen from the firmware version like SDL does), the two motor
  bytes, right/left trigger flags and the two 11-byte trigger blocks. LED,
  lightbar, player LEDs, mic and audio fields and their enable bits stay zero,
  so whatever the kernel driver or Steam set remains.
* R2 = throttle (tension, wheelspin buzz), L2 = front brake (bite point,
  lock-up pulse). `DualSenseDevice::Options`:
  * `rumble = false` leaves body rumble to Godot (`start_joy_vibration`) and
    owns only the triggers. Use this if rumble through the kernel driver feels
    better, and **never drive rumble from both paths at once** (both write the
    same motor bytes; last writer wins).
  * `threaded = false` writes inline from `submit()`; a USB hidraw write is a
    synchronous transfer of up to a few ms, so keep the default worker thread.
  * `trigger_encoding = DsTriggerEncoding::Simple` switches to the older raw
    effect modes (`0x01/0x02/0x06`) if the zoned ones (`0x21/0x25/0x26`)
    misbehave on some firmware.
* Steam: with Steam Input enabled for PlayStation controllers, Steam may hide
  or grab the hidraw node and send its own trigger effects. Disable Steam Input
  for the game when testing adaptive triggers.

### udev (permission to open `/dev/hidrawN`)

Without a rule the node is root-only and `open_first()` fails with `EACCES`.

* Steam's `steam-devices` rules (Arch: shipped with `steam`, or the
  `game-devices-udev` package) already grant `uaccess` for both controllers.
  If one of those is installed, nothing else is needed.
* Otherwise install ours (needs root; the build never does this):

  ```sh
  sudo cp native/feedback/udev/70-ebike-dualsense.rules /etc/udev/rules.d/
  sudo udevadm control --reload && sudo udevadm trigger
  # re-plug / re-pair, then:
  ls -l /dev/hidraw*
  ```

## Build, test, listen

```sh
cmake -S native/feedback -B build/feedback        # standalone (also built by native/CMakeLists.txt)
cmake --build build/feedback -j
ctest --test-dir build/feedback                   # ebike_feedback_tests
build/feedback/ebike_audio_demo                   # writes build/feedback/ebike_audio_demo.wav (12 s scripted ride)
```

Options: `-DEBIKE_FEEDBACK_SDL3=ON` (experimental trigger backend),
`-DEBIKE_FEEDBACK_TESTS=OFF`, `-DEBIKE_FEEDBACK_TOOLS=OFF`.

## Verified vs. unverified

Verified by `ebike_feedback_tests` (no hardware involved):

* CRC-32 (`"123456789"` → `0xCBF43926`, seeded variant against zlib), report
  sizes, ids, flag bytes, every field offset, Bluetooth framing and CRC,
  trigger block bytes against independently computed vectors.
* Device plumbing against a pipe: exact bytes written, rate limiting, restore
  report on close and in the destructor, `EAGAIN` back-pressure, `EPIPE`
  unplug handling, sysfs discovery against a fake tree.
* Mixer behaviour (wheelspin, lock-ups, textures per surface, landing decay,
  bottom-out, scrape, crash silence), 0..1 range under hostile input, determinism.
* Synth: silence at rest, level and pitch tracking, bounded output with no NaN
  or denormals at 22.05 to 96 kHz, concurrent `set_state`/`render`, CPU cost.

**Not verified (no controller on the build machine, nobody has listened):**

* Any byte actually reaching a DualSense. The common report layout was
  cross-checked against the Linux `hid-playstation` driver and SDL 3.4, but the
  trigger enable bits (`0x04`, `0x08`) and the trigger effect formats come from
  community documentation only; neither the kernel nor SDL implements them.
* How the trigger effects and rumble levels *feel*; every strength, frequency
  and threshold in `HapticsMixer` is a first guess to be tuned by hand.
* DualSense Edge, Bluetooth, the firmware query, and coexistence with the
  kernel driver, Godot's embedded SDL and Steam Input.
* The udev rules file (written to match Steam's rules; never loaded here).
* The SDL3 trigger backend beyond "compiles, initialises, reports no pad".
* How the audio *sounds*. Levels were balanced from RMS numbers only. Listen
  to `ebike_audio_demo.wav` before trusting any of it.


## Game-side events (v3)

The mixer takes kerb strikes from the telemetry by itself (`kerb_strike_count`
edge: a 70 ms knock on the light motor scaled by `kerb_strike_speed`, 0.35 at
rest to 1.0 at 2 m/s; `kerb_contact`: a light buzz). Two more inputs come from
the game, through `EBikeFeedback.pulse(low, high, seconds)` and
`EBikeFeedback.set_grind(level, roughness)` (`HapticsMixer::pulse` /
`set_grind`); `get_rumble()` returns the current (low, high) for tests.

`res://feedback/feel_events.gd` (`FeelEvents`, added next to the feedback node
in the testbed and in `MapSession`) drives them:

| Event | Source | Haptic |
|---|---|---|
| landing, stomped | `StuntDetector.landed` | low 0.25 / high 0.70, 50 ms |
| landing, clean | | low 0.45 / high 0.35, 100 ms |
| landing, sketchy | | low 0.85 / high 0.55, 220 ms, echo 0.50 / 0.30 after 140 ms |
| grind | `GrindController.get_grind_state()` | level 0.35..1 with speed (full at 12 m/s); roughness 0 (friction 0.05, waxed steel: light motor only) .. 1 (0.22, concrete: both motors, gritty); waxed pegs lower it through `friction_multiplier` |
| rail kink | `GrindController.kink_crossed` | up to low 0.55 / high 0.80, 60 ms at 30 deg |
| scrape bar, bottom-out, raw touchdown, crash | telemetry (unchanged) | |

None of this has been felt on a pad: the numbers are a first guess.
