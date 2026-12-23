# Performance: mini-PC iGPUs

Target: 60 fps locked at 1080p on a Radeon 680M (Ryzen 7 7735HS) in the worst
real scenes, 99 % of the frames under 14 ms, and a ladder of presets for
weaker iGPUs (Radeon 780M is faster; Intel Iris Xe / UHD are the ladder's
lower rungs).

Everything below was measured on the 680M at 1920 × 1080, vsync off, in a
private `kwin_wayland --virtual` compositor, `performance` governor and power
profile. Conditions are stated with each table: this machine is shared with
other work and several numbers of the "before" column were taken while it
was busy.

## 1. Measure

```bash
scripts/perf_bench.sh                      # 4 scenarios x 3 runs, rendered -> build/perf/latest.json
scripts/perf_bench.sh --ci                 # headless, CPU only, generous thresholds -> build/perf/ci.json
scripts/perf_bench.sh oran_flight --runs 1 --quality low
scripts/perf_bench.sh --legacy --out build/perf/legacy.json     # A/B: old paths still in the code
```

`game/tests/perf_bench.tscn` runs one scenario per process with the whole
game stack (MapSession + MapGameplay + LivingWorld + HUD):

| scenario | what |
|---|---|
| `tokyo_day` | living Tokyo at midday, the bike moved at 40 km/h along a fixed lane path |
| `tokyo_dusk_pursuit` | the same ride at dusk; three stars are reported, the units get 12 s to arrive, then 20 s are sampled with the heat kept at three stars |
| `oran_town` | Oran Park town centre (rails, dressing, traffic), the same kind of ride |
| `oran_flight` | Oran Park, a camera flight at 110 km/h over four chunk borders (2.5 km) |

The ride is on rails (frozen bike body moved along the lane graph, fixed
camera rig): the same frames every run. Per run it prints one `PERF {json}`
line: frame time avg / p50 / p95 / p99 / max and the frames over 14 and
16.7 ms, the sim tick and its main-thread share, script time per frame and
per physics tick (two marker nodes bracket every other node's callbacks),
draw calls, primitives, GPU time, video memory, streamer slices, and
`hitches`: the first frames over 16.7 ms, each split into script time,
physics-server time and render time, with the streamer ops of the four
frames before. `scripts/perf_bench.sh` takes the median of the runs.

Other switches of the scene (after `--`): `--probe` (switches every script's
processing off in turn and prints what it gains; best headless on a quiet
machine), `--shot=FILE.png`, `--npc-off`, `--quality=`, `--scale=`,
`--sim-thread=on|off`, `--max-p99=` / `--max-avg=` / `--max-sim-main=`
(exit 1 when exceeded).

Headless Godot sleeps 6.9 ms per frame when no window can draw
(`low_processor_usage_mode_sleep_usec`), so every headless "frame time" reads
6.9 ms; the scene sets the sleep to zero for the CPU variant. The engine
monitors `TIME_PROCESS` / `TIME_PHYSICS_PROCESS` are the maximum of the last
second, not the last frame: the bench does not use them.

Run the rendered benchmark ALONE. The script prints the load average and
warns above 2: with ten busy cores the same build measured 8 - 11 ms average
in Tokyo instead of 5.

The rendered runs use their own home, `build/perf/home` (kept between
invocations: the shader and pipeline caches stay warm; your settings and
saves are not read), a private virtual compositor from
`scripts/lib/safe_env.sh`, `EBIKE_NO_HAPTICS=1`, and the allocator settings
of the player launchers (`MALLOC_ARENA_MAX=2`,
`MALLOC_MMAP_THRESHOLD_=262144`; `PERF_RAW_MALLOC=1` runs without). When that
home is new, one short unmeasured run per map fills the caches first
(`build/perf/runs/warm_<map>.log`).

## 2. Results

### 2.1 Now (`scripts/perf_bench.sh`, median of 3 runs; load average 1.1 - 3.7 at the start of eleven runs, 6.1 at one)

MINI_PC preset (FSR 0.77), 1920 × 1080, vsync off. Frame times in ms. The
machine was not idle (other test runs came and went), so averages are 0.2 -
0.4 ms above the idle numbers of section 2.2.

| scenario | avg | p95 | p99 | max | frames > 16.7 ms | draw calls | video mem | sim tick (thread) | sim on main, avg / p99 |
|---|---|---|---|---|---|---|---|---|---|
| `tokyo_day` | 5.17 | 6.62 | 7.45 | 23.9 ¹ | 1 of 3,900 | 491 | 656 MiB ³ | 3.17 | 0.06 / 0.55 |
| `tokyo_dusk_pursuit` (3 stars, 4 units) | 5.48 | 6.79 | 7.42 | 13.9 | 0 ² | 642 | 659 MiB ³ | 3.06 | 0.08 / 0.58 |
| `oran_town` | 4.39 | 6.35 | 7.33 | 12.0 | 0 | 407 | 794 MiB ³ | 2.78 | 0.04 / 0.41 |
| `oran_flight` (4 borders, 110 km/h) | 4.31 | 5.69 | 6.45 | 11.9 | 0 of 19,300 | 411 | 850 MiB ³ | 2.39 | 0.03 / 0.37 |

Worst single run: p99 7.70 ms, max 24.0 ms (Tokyo day ¹). Every frame over
16.7 ms of the twelve runs: four in the three Tokyo day runs (¹), one in one
pursuit run (²), none in the six Oran Park runs (max 11.7 - 12.1 ms in the
flight, 11.8 - 15.1 ms in town). Node callbacks (all scripts): 1.5 - 1.9 ms
per frame plus 0.6 - 0.7 ms per 120 Hz physics tick. Streamer in the flight:
main-thread slices p50 1.84 - 1.89, p99 2.2 - 2.3, max 2.3 - 2.7 ms; its
management step (anchor change included) at most 0.9 - 1.2 ms (2.7 - 3.0 ms
before the anchor change was spread, section 3.3); 35 display changes over
the three anchor changes, never more than one in a frame; longest worker job
211 - 247 ms; ground under the camera in every frame.

¹ The rail ride runs into a car at 8.8 s and the rider is thrown: one frame
of 21.4 - 24.0 ms in every run (render 19 - 19.5 ms in two runs, physics server
15.4 ms in the third; scripts 2 - 4 ms). The ragdoll is prewarmed at load
(`RiderRagdoll.prewarm`) and the frame is still there: what is paid is not
only the first ragdoll. One run had a second frame of 17.3 ms three seconds
later (render 12.5 ms, cause not known). Section 6.
² One of the three pursuit runs had one frame of 16.9 ms at 19.0 s (render
13.1 ms, scripts 3.0 ms, no physics): cause not known.
³ 75 - 90 MiB more than the last table (565 / 568 / 709 / 757). Most of it
is not from this round's code: a copy of the committed tree before it
measured 779 MiB (town) and 836 - 838 MiB (flight) in the same environment on
the same night; the working tree adds 12 - 15 MiB on top (not traced). The
old numbers were taken in a different environment (the user's own data home);
which part of the environment makes the difference was not found.

### 2.2 The same build with the old paths (`--legacy`: inline sim tick, masked terrain cells, combined building files)

Same day, same conditions (load 0.2 - 2.3), median of 3.

| scenario | avg | p95 | p99 | max | sim on main, avg / p99 | new p95 / p99 for comparison |
|---|---|---|---|---|---|---|
| `tokyo_day` | 5.03 | 8.56 | 9.62 | 22.6 | 0.58 / 4.12 | 6.20 / 6.88 |
| `tokyo_dusk_pursuit` | 5.04 | 8.73 | 9.78 | 11.9 | 0.59 / 4.14 | 6.41 / 6.99 |
| `oran_town` | 4.30 | 7.71 | 9.10 | 16.4 | 0.53 / 3.83 | 5.85 / 6.75 |
| `oran_flight` | 4.07 | 7.14 | 8.55 | 16.7 | 0.48 / 3.45 | 5.56 / 6.41 |

The average barely moves (the tick is one frame in four to eight); p95 and
p99 drop by 2.3 - 2.8 ms, which is the tick. Flight: terrain bodies in the
loaded area 5,507 -> 3,828, video memory 790 -> 757 MiB, longest worker job
926 -> 681 ms. This A/B does not undo the paint worker, the minimap meshes,
the spawn spreading or the HUD fix.

### 2.3 Before the pass (other tools, for the record)

| item | before | after | conditions |
|---|---|---|---|
| Tokyo dusk, 3-star pursuit, parked at the spawn (`sim_tokyo_shots --env=dusk --pursuit`) | avg 6.10, p95 10.13, p99 11.49, max 13.97 ms; INTEGRATION.md had 9.1 - 10.7 / 15.6 - 16.6 / 17.1 - 17.5 ms on the busy machine under `powersave` | riding: avg 5.06, p95 6.41, p99 6.99, max 11.7 ms | before: load 0.1 - 0.6; after: 2.1 |
| sim tick on the main thread, rendered | mean 2.4 - 2.5 ms, p99 3.7 - 3.9 ms every tick | hand-over 0.03 - 0.06 ms per frame average, p99 0.4 - 0.5 ms | idle |
| car paint after loading | about 0.1 s per (model, paint), one per frame, on the main thread | no frame over 16.7 ms in the 8 s after the first second, warm or cold cache not separated ³ | idle |
| Oran Park spawn, worker time for 25 chunks (`world_render_check`) | 3,173 ms, of it terrain cells 1,546 ms | 1,584 ms, terrain cells 20 ms | before: load rising to 7; after: idle |
| Oran Park spawn block | 1,051 ms | 786 ms | same |
| terrain bodies, dense town chunk | 195 - 214 | 64 | |
| terrain surface vs raster, 6,000 points | 1.00 % differ (0.64 % on open terrain) | 0 | `world_stream_test` |
| border flight 110 km/h, worst frame | 46.4 ms, 2 frames over 16.7 ms (`world_render_check`; another stream measured 8.6 - 9.8 ms before the minimap existed) | 16.5 - 22.7 ms, 1 - 2 frames over 16.7 ms | before: busy; after: idle |
| town ride, frame after a chunk border | 38 - 62 ms every time (5,448 draw calls: minimap) | none (max 9.9 - 13.1 ms) | idle |
| first heat star | 12 - 14 ms of script in one frame (HUD theme overrides) | 0.01 ms | idle |
| rider's chunk bubble moves (60 - 70 NPCs wake) | 15 - 25 ms of script in one frame | 3 - 8 ms spread over about ten ticks | busy machine both times |

³ The worker bake and the disk cache were not timed separately; the cache
was warm for every run of this section.

### 2.4 CPU costs measured alone (headless, idle machine)

| | measured | budget in its test |
|---|---|---|
| WorldSim tick, grid city / Tokyo, one rider (`sim_world_test`) | 0.90 / 0.73 ms mean, p99 1.19 / 0.89 ms | 1 ms |
| Oran Park, one rider (`oran_sim_test`) | 0.74 ms mean, p99 1.16 ms | |
| Oran Park, eight riders in eight bubbles, 926 awake agents | 3.96 ms mean, p99 5.53 ms | 12 ms |
| local rider rig tick (`rider_body_test`) | 47.8 - 48.3 µs | 60 µs |
| stunt detector, worst case (`stunt_perf_test`) | 7.3 µs per tick | 15 µs |
| `StuntHud._process` | 100 µs per frame | |

The same tests read 2.2 - 3.3 ms (sim tick), 9 - 17 ms (eight riders),
64 - 75 µs (rig) and 15 - 20 µs (stunts) while other jobs used all cores:
their budgets are wall-clock assertions and fail on a loaded machine without
any code being slower. Inside the rendered game the tick itself takes
2.4 - 3.0 ms on its thread (it shares cores and power budget with the
renderer); nothing waits for it.

## 3. What was changed

### 3.1 The world sim runs on its own thread

`WorldSim.tick()` (traffic, pedestrians, police; 30 Hz) cost 2.4 - 2.9 ms
inside the rendered game, on the main thread, in every fourth physics frame:
those frames were the p95. It now runs on a dedicated thread owned by
`WorldSimHost`; the main thread hands over the rider's state, collects the
packed NPC records of the finished tick and never waits
(docs/INTEGRATION.md section 2.1 has the rules for code that talks to the
sim). Heat signals are recorded on the sim thread and re-emitted on
`host.mirror` on the main thread.

* Default: on with a display, off headless (tests, tools). `-- --sim-thread=on|off`.
* The dedicated server does not use the host: same code, same thread model
  as before. The per-agent traffic logic was NOT moved to C++ (1,660 lines
  whose results the traffic tests pin down bit for bit; the thread removes
  its cost from the frame, and headless the tick is 0.7 - 0.9 ms for one
  rider and 4.0 ms for eight riders in eight bubbles on this machine).
* With the thread the traffic around the rider depends on wall-clock timing
  (which tick a rider state lands in), so a threaded run is not repeatable
  frame for frame; the inline run is. `sim_tokyo_play_test` runs both ways:
  inline it is the same ride every time, threaded its scripted rider meets
  different cars, and the head-on contact phase retries when another car
  pulls in between at low speed.
* New NPCs reach the presentation six per tick (180 / s), not all at once:
  when the rider's 3 × 3 chunk bubble moves, 60 - 70 agents wake in one tick
  and building their proxies and visuals in one frame cost 15 - 25 ms.

### 3.2 Car paint

One 2048² body texture per (model, paint) was blended in GDScript on the main
thread, one per frame after loading: about 0.1 s each, for seconds.
`TrafficCarVisual` now returns the material at once and bakes the texture on
a `WorkerThreadPool` thread; the result is cached as PNG in
`user://cache/paint/` (keyed by model, colour and a hash of the source
textures), so later starts only decode. `NpcVisual.prewarm_step` additionally
builds and draws one visual of every type that is not on the street at the
start (police units, van, bus) at 1 : 100 for a quarter second, so their
meshes, materials and pipelines exist before the first pursuit.

### 3.3 Oran Park streaming

* **One file per building LOD** (`tools/split_oran_park_lods.py`, stage of
  `tools/build_oran_park_chunks.py`): a FAR chunk loads only its `lod2`
  silhouette, a FULL chunk gets `lod0` and `lod1` in two gated uploads. All
  256 chunks split in 0.5 s on 16 cores (byte-exact subsets of the combined
  files). docs/WORLD_STREAMING.md section 3.1.
* **Terrain surfaces per hit, in C++**: a mixed terrain cell is one height
  field with a 64 × 64 surface grid as collider meta; the bike's ground query
  reads the cell at the hit position. 64 terrain bodies per chunk instead of
  about 200, no masking loops on the worker, exact surfaces.
  docs/WORLD_STREAMING.md section 6.1.
* **The anchor change is spread over frames.** The flight had one frame of
  17 - 30 ms 80 m past the second and the third border (x = 1080 and
  x = 2080: the hysteresis of the streamer's anchor). That is the frame in
  which the streamer moves its anchor: about a dozen chunks changed what they
  display, the LRU overflowed, three jobs started, and the dressing and rail
  nodes of the chunks that left the skyline (100 - 250 MultiMesh nodes per
  chunk) were freed in one go; the script side took 6 - 7 ms and the renderer
  paid the rest in the same frame (render 9 - 14 ms). Only from the second
  border on, because only then do chunks that were once FULL leave the
  skyline. It was NOT the minimap (the last version of this page said so; the
  minimap builds its road meshes on workers and does not follow the anchor).
  Now: one display change and one job start per frame
  (`ChunkStreamer.changes_per_frame`, `job_starts_per_frame`), unloaded
  dressing and rail nodes freed one at a time under 0.3 ms per frame
  (`ChunkDressingLoader` / `ChunkRailLoader.free_budget_ms`). Same night,
  same environment, load 2 - 5: the committed tree 17.0 and 17.5 ms at
  x = 2080 (one frame over 16.7 ms each run), this tree 10.6 - 13.6 ms in six
  runs, no frame over 14 ms. docs/WORLD_STREAMING.md section 3.3.
* **Leaving a map gives its memory back.** `WorldSim.dispose()` breaks the
  reference rings of the sim (agents, directors, police units, heat) when the
  host stops: 57 MiB of engine memory per Oran Park load and 133 objects per
  menu round trip were never freed. The last streamer to leave the tree
  releases the shared world materials (about 310 MiB of textures) and the
  surface rasters. docs/KNOWN_ISSUES.md W4 / W5.
* **The 35 - 45 ms frame a tenth of a second after a chunk border was the
  minimap**, not the streamer: `RideMap` redrew its road texture with one
  `draw_polyline` per road, and the canvas renderer does not batch polygons:
  5,400 draw calls in one frame. The roads are now a few meshes (built as the
  chunks' lines arrive, one chunk per frame): 10 - 20 draw calls.

### 3.4 Smaller things found with the hitch list

* `HeatHud`: `add_theme_color_override` on a label in the tree costs 2 - 4 ms;
  the five stars did it in the frame of the first heat star (14 ms). The
  labels are white and tinted with `self_modulate` now.
* `SignalHeads`: the lamp MultiMesh no longer takes part in physics
  interpolation (it never moves; the engine warned on every refresh).
* Fallback traffic cars (no user models installed) are the procedural
  `TrafficCarMesh` cars: one shared material, paint and lights per instance.
* The NPC siren player sits on the `SFX` bus (the audio director voices
  sirens and turns it down).

## 4. Quality ladder

`game/settings/quality.gd` (`Quality.LADDER`). `--quality=low|minipc|balanced|high`
on the command line, `GameSettings` in the menus. `Quality.apply()` sets the
viewport and then calls `apply_quality(preset)` on the groups `map_session`
(Oran Park: skyline, LOD distances, sun shadow range, building shadows,
texture limit, dressing density) and `quality_listener` (`NpcPresenter`: draw
caps; `VfxDirector`: particle cap), so a preset switches at runtime.

| | MINI_PC_LOW (3) | MINI_PC (0, default) | BALANCED (1) | HIGH (2) |
|---|---|---|---|---|
| 3D scale (FSR 1) | 0.6 | 0.77 | 0.9 | 1.0 |
| anti-aliasing | FXAA | FXAA | FXAA | MSAA 2× |
| shadow filter | hard | soft very low | soft low | soft medium |
| sun shadow distance (streamed map) | 50 m | 80 m | 110 m | 150 m |
| building shadows (LOD0) | off | on | on | on |
| skyline (far ring) | 5 × 5 | 5 × 5 | 7 × 7 | 7 × 7 |
| building LOD0 distance | 150 m | 220 m | 300 m | 400 m |
| terrain detail scale | 0.6 | 0.8 | 1.0 | 1.3 |
| world textures | 1024² | 2048² | 2048² | 2048² |
| dressing (trees, lights, signs) | low | medium | high | ultra |
| NPC vehicles drawn / distance | 24 / 180 m | 40 / 260 m | 40 / 260 m | 48 / 300 m |
| pedestrians drawn | 80 | 160 | 160 | 200 |
| particle cap | 1500 | 2200 | 2500 | 3000 |

Preset values are stable (saves and tables index with them): MINI_PC_LOW was
appended as 3. The 1k texture set needs no second data set: at load
`WorldMaterials.set_texture_limit(1024)` rebuilds each shared 2048² texture
from its own mip level 1 (same compressed format).

Measured:

| preset | `oran_town` avg / p99 / max | GPU time | primitives | video mem | `tokyo_dusk_pursuit` avg / p99 / max | GPU time | video mem |
|---|---|---|---|---|---|---|---|
| MINI_PC_LOW | 3.49 / 5.83 / 11.0 ms | 2.2 ms | 389k | 554 MiB | 4.48 / 6.59 / 8.3 ms | 3.3 ms | 545 MiB |
| MINI_PC | 4.18 / 6.82 / 9.8 ms | 2.9 ms | 420k | 709 MiB | 5.19 / 7.25 / 9.0 ms | 4.0 ms | 565 MiB |
| BALANCED | 5.05 / 7.81 / 15.7 ms | 3.6 ms | 489k | 761 MiB | 5.39 / 7.41 / 13.9 ms | 4.6 ms | 580 MiB |
| HIGH | 4.80 / 7.35 / 10.9 ms | 3.8 ms | 586k | 798 MiB | 5.74 / 7.75 / 13.9 ms | 5.0 ms | 632 MiB |

One run of 15 s each, idle machine, 680M. No frame over 16.7 ms in any of
them. HIGH pays once at the start: the first frames with the MSAA pipelines
took 1.2 s (Oran Park) and 2.6 s (Tokyo). The 680M holds 60 fps on every
preset with a margin of 2× at p99; the ladder matters for the GPUs below it:
MINI_PC_LOW saves 24 % of the GPU time and 155 MiB of video memory in Oran
Park against MINI_PC (the 1k textures are most of the memory).

Which preset for which GPU (rule of thumb from the numbers above; only the
680M was measured):

| GPU | preset |
|---|---|
| Radeon 780M / 890M, Arc iGPU (Meteor Lake and later) | BALANCED |
| Radeon 680M / 660M | MINI_PC (default) |
| Iris Xe (96 EU), Radeon Vega 8 | MINI_PC_LOW |
| UHD (24 - 32 EU), 4 GB machines | MINI_PC_LOW with `--scale=0.5`, then `--rendering-method mobile` |

## 5. Rules that keep it fast

* Nothing that talks to the sim from a node callback reads `host.sim`
  directly: `host.post()`, `host.mirror`, `host.stats` (INTEGRATION.md 2.1).
* No per-frame `add_theme_*_override`, no `draw_polyline` / `draw_polygon`
  in bulk (not batched): `self_modulate`, meshes, MultiMesh.
* A MultiMeshInstance3D that is added at runtime and never moves gets
  `physics_interpolation_mode = OFF` (1.4 - 4.7 ms per node otherwise). So
  does one whose instances are written in `_process` with positions that are
  already interpolated (`PedVisuals`: the engine warned on every write and
  would have interpolated a second time).
* Nothing reacts to a streaming event with work for every chunk in one frame:
  one chunk's change per frame, and nodes are freed a few at a time
  (`queue_free()` on a chunk root with 200 children is a hitch).
* A RefCounted graph with back references (agent -> director -> agents) is
  never freed by dropping the last outside reference: whoever owns it clears
  the links (`WorldSim.dispose()`).
* GPU resources created on worker threads go through the streamer's upload
  gate (`_gpu_begin` / `_gpu_end`), one unit per drawn frame.
* A first-use cost belongs in the loading frames: prewarm it
  (`NpcVisual.prewarm_step`) instead of paying it in the ride.
* New benchmark numbers go into `build/perf/latest.json` with the load
  average next to them; a number taken on a busy machine is not a number.

## 6. Open

* **Exit hang under the virtual compositor.** Two or three of twelve rendered
  benchmark runs do not exit after `get_tree().quit()`: the result is
  written, the sim thread is joined (`WorldSimHost.stop()` returns), then the
  main thread waits forever in the engine's shutdown, joining the Wayland
  display driver's "Wayland Events" thread (stack taken with gdb). It happens
  with the sim thread on or off, in Tokyo and Oran Park, and was not seen
  headless: an engine / display-driver matter, not the game's threads.
  `scripts/perf_bench.sh` kills such a run after 150 s and keeps its
  numbers. Whether it also happens on a real desktop session (the game not
  closing on quit) was not tested.
* **The frame of the first crash**: 21 - 24 ms when the rider is thrown for
  the first time in `tokyo_day`, in every run. The ragdoll itself is prewarmed
  at load (`RiderRagdoll.prewarm`: bodies, joints, solver) and that did not
  remove the frame: two runs of three pay it in the renderer (19 ms), one in
  the physics server (15 ms). What else is first used in that frame (crash
  effects, the doll's meshes in view, the bike body switching mode) is not
  separated yet (`game/rider`, `game/vfx`).
* **Single frames of 17 ms in Tokyo** (one in three runs of each Tokyo
  scenario, render 12.5 - 13 ms, no streamer, scripts normal): not
  reproducible on demand, cause not known; the machine was not idle.
* **`buildings materials`** is still the largest worker stage of a chunk job,
  70 - 213 ms per job now; the longest whole job of a run takes 211 - 381 ms
  (was 0.7 s). It is worker time: it delays a teleport, not a frame.
* **Video memory** reads 75 - 90 MiB higher than in the previous table in
  every scenario (footnote ³ of 2.1); not explained.
* **RSS after many map loads.** Engine memory is flat over map switches now;
  the process's RSS still creeps (glibc keeps freed memory in its arenas:
  +40 - 50 MiB per Oran Park load without the launchers' allocator settings,
  +7 - 10 with them, flattening). docs/KNOWN_ISSUES.md W4.
