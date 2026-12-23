# System Architecture & Mini-PC Optimization Specification

E-bike simulator: physics-driven two-wheel handling, stunts and police pursuit in a
1:1 scale 16 km × 16 km recreation of Oran Park, NSW (§6.0; the condensed Sydney of earlier
drafts is superseded), built on Godot 4.8 with a C++20 physics core, tuned
for integrated-GPU mini-PCs (reference machine: Ryzen 7 7735HS / Radeon 680M).

**How to read this document**

| Tag | Meaning |
|---|---|
| **[P0]** | Phase 0 scope: setup and asset retrieval (scripts in `scripts/assets/`, documented in `docs/ASSETS.md`). |
| **[P1]** | Phase 1 scope: being implemented now (core physics, controls, feedback, testbed). |
| **[P2]** | Designed here, built in Phase 2 (stunts, economy, roster, garage). |
| **[P3]** | Designed here, built in Phase 3 (world importer, venues, traffic, pedestrians, police). |
| **TARGET** | A budget we intend to hold. Nothing in this document is a measurement; no profiling has been done yet. |
| **VERIFY** | A Godot/driver behaviour or setting name that must be confirmed against 4.8 before relying on it. |
| **OPEN** | A contract question for the lead (collected in §11.3). |

The physics-core contract is `native/core/include/ebike/api.hpp`. Where this document
and that header disagree, the header wins and this document is wrong.

---

## 1. Goals, hardware target and performance budgets

### 1.1 Goals and non-goals

| Goals | Non-goals |
|---|---|
| Bike handling that comes from a real model: tyre forces, suspension, steering DOF, rider mass, powertrain limits | A rigid-body "capsule with a bike mesh" arcade controller |
| Stable 60 FPS at 1080p output on a Radeon 680M (reference); the same on a 780M and on Intel Arc iGPUs, a lower tier on Iris Xe (§1.2) | Ray tracing, SDFGI/VoxelGI, 4K, 120 FPS |
| Deterministic, engine-independent core that is tested headless | Networked multiplayer / rollback (determinism makes it possible later; not planned) |
| Every VFX, haptic and audio cue driven by physics telemetry | Hand-triggered, animation-driven effects |
| A true-scale 16 km × 16 km Oran Park (Western Sydney) built from open data: real roads, real elevation, real footprints (§6.0) | Survey-grade accuracy, hand-modelled landmarks, real brands, real police insignia |
| Arch Linux / CachyOS first | Windows, macOS, consoles, Steam Deck verification (should work; not a target) |

### 1.2 Target machine

| Item | Value | Consequence |
|---|---|---|
| CPU | AMD Ryzen 7 7735HS, 8C/16T (Zen 3+) | Plenty of cores; single-thread time on the main thread is the CPU limit |
| GPU | Radeon 680M (RDNA2 iGPU, RADV) | Fill-rate and memory-bandwidth bound; no dedicated VRAM |
| Memory | 22 GB usable, shared with the GPU | Every texture byte is also a RAM byte; bandwidth is shared with the CPU |
| Storage | NVMe | Chunk streaming can assume fast sequential reads |
| OS | CachyOS / Arch, kernel 7.3, Mesa RADV | Wayland session by default |
| Engine | Godot 4.8 stable (`godot` 4.8-1), built-in Jolt Physics | Forward+ renderer on Vulkan; Mobile renderer as fallback |
| Input | SDL3 3.4 (Godot's joypad driver is SDL3-based since 4.5) | Xbox rumble through Godot; DualSense triggers through our own hidraw path |
| Audio | PipeWire 1.6 with `pipewire-pulse` | Godot talks PulseAudio protocol to PipeWire |
| Toolchain | cmake 4.5, g++ 16, godot-cpp 10.0.1-stable at API level 4.8 | See §9 |

**Other supported iGPUs.** The budgets in this document are written for the 680M. The
same build must also run on the machines below; none of them has been measured, so every
entry is a **TARGET** and the tier assignment is a starting point for the auto-detect in
§1.8, not a promise.

| iGPU | Driver | Relative to the 680M (expectation, not measured) | Starting tier |
|---|---|---|---|
| Radeon 680M (RDNA2, 12 CU) | RADV | reference | Medium |
| Radeon 780M (RDNA3, 12 CU) | RADV | somewhat faster with fast dual-channel memory; same budgets, more headroom | Medium (High to be tried) |
| Intel Arc iGPU (Meteor Lake / Lunar Lake / Arrow Lake, Xe-LPG / Xe2) | ANV | same class as the 680M–780M | Medium |
| Intel Iris Xe (Tiger / Alder / Raptor Lake, 80–96 EU) | ANV | clearly slower, roughly half | Low: Mobile renderer, lower 3D scale, particle cap 1,500 |

Intel-specific cautions (**VERIFY** each on real hardware before calling Intel supported):

1. **Driver package.** ANV comes from `vulkan-intel`, not `vulkan-radeon`. The root
   installer currently installs only the Radeon ICD; an Intel machine without
   `vulkan-intel` falls back to llvmpipe, which `scripts/setup-arch.sh` warns about.
2. **Memory configuration decides everything.** A single-channel or slow-DDR4 Iris Xe
   machine loses a large part of its GPU throughput. The settings screen must show the
   detected GPU and the tier it picked, and the benchmark of §1.11 is the arbiter.
3. **Texture formats.** BC7 / BC5 / BC6H (what the asset pipeline produces) are supported
   by every desktop Intel and AMD iGPU in scope, so there is one texture set for all.
4. **Shader and pipeline compilation.** Expect longer first-use hitches on ANV; the
   pre-compilation pass of §6.6 / risk 11 matters more there. Ship with the pipeline
   cache enabled and warm it on the loading screen.
5. **Resolution scaling.** FSR 1 is vendor-neutral and stays the default; MSAA 2× may
   have to go on Iris Xe. Do not assume the 680M's 0.77 scale: let the tier set it.
6. **Kernel / Mesa age.** Arc iGPUs need a recent kernel and Mesa (the `xe` or `i915`
   kernel driver, depending on the generation). On a rolling distribution this is a
   non-issue; it is on LTS installs.
7. **Shared memory.** Iris Xe machines are often 8–16 GB in total. The 1 GiB texture
   budget of §8.2 must scale with the tier (Low: 1024² hero and road sets, via the
   `--res 1K` switch of the asset fetcher or a size limit at import).

### 1.3 Frame budget (TARGET, 60 FPS = 16.67 ms)

Physics runs at 120 Hz, so a rendered frame contains two physics ticks.

**CPU, main thread (TARGET ≤ 12.0 ms, leaving 4.6 ms headroom)**

| System | Per frame | Notes |
|---|---:|---|
| Bike core, 2 ticks × 2 sub-steps | 0.3 ms | Includes ~14 Jolt ray casts per tick (§3.2) |
| Jolt world step, 2 ticks | 1.5 ms | Jolt runs its jobs on worker threads; this is the main-thread wait |
| AI (traffic, pedestrians, police), main-thread part | 1.5 ms | Decisions run in `WorkerThreadPool`; this is apply + kinematic moves (§7.5) |
| Chunk streaming, instantiation slice | 1.5 ms | Hard time-slice, see §6.6 |
| Scripts: input, HUD, camera, VFX/haptics/audio drivers, scoring | 1.5 ms | GDScript; hot loops move to C++ if they exceed this |
| Scene update, culling, animation, render command generation | 4.0 ms | Scales with visible instance count; see draw-call budget |
| Audio synth push | 0.2 ms | The DSP itself is ~0.3 ms per 512-frame block |
| Headroom | 1.5 ms | |

**CPU, other threads**

| Thread | Budget | Work |
|---|---:|---|
| Render thread | ≤ 8 ms | Draw submission, Vulkan command recording |
| WorkerThreadPool | ≤ 4 threads busy on average | Chunk decode, AI batches, Jolt jobs, occlusion rasteriser |
| Audio thread | ≤ 10 % of one core | Godot mixer; our synth pushes into it |
| Haptics I/O thread **[P1]** | negligible | Blocking hidraw writes at 60–120 Hz |

**GPU (TARGET ≤ 14.5 ms at the Medium tier, 2.1 ms headroom)**

| Pass | Budget | Lever if exceeded |
|---|---:|---|
| Directional shadow cascades | 2.0 ms | Fewer splits, shorter shadow distance, smaller atlas |
| Depth pre-pass | 1.2 ms | Triangle budget, occlusion culling |
| Opaque (lit, lightmapped) | 6.0 ms | 3D render scale; material complexity |
| Sky, transparents, particles, decals | 2.5 ms | Particle cap and alpha-clip policy (§8.5) |
| Post: glow, tonemap, upscale + sharpen | 1.8 ms | Glow quality, FSR 1 instead of FSR 2 |
| UI / HUD | 0.5 ms | |
| On-demand screen-reading effects (heat haze, lens droplets) | 0.5 ms | Only active while triggered |

### 1.4 Resolution strategy

Output is always the display's native 1920×1080 so the HUD stays sharp; only the 3D
buffer scales (`rendering/scaling_3d/scale` and `rendering/scaling_3d/mode`).

| 3D scale | Internal resolution | Pixels vs native | Use |
|---:|---|---:|---|
| 1.00 | 1920×1080 | 100 % | High tier, light scenes (venues, bush) |
| 0.77 | 1478×832 | 59 % | **Default (Medium)**, FSR 1 upscale |
| 0.67 | 1286×724 | 45 % | Low tier, or dense CBD under pursuit |

- **FSR 1** (spatial, cheap) is the default upscaler. It needs anti-aliased input:
  MSAA 2× is the planned pairing (**VERIFY** cost on the 680M; fall back to FXAA).
- **FSR 2** (temporal) reconstructs far better at 0.67 but has a fixed cost that is
  significant on an iGPU. It is offered at the High tier only and must be measured
  before it becomes a default. 0.77 and 0.67 are FSR's "Ultra Quality" and "Quality"
  ratios, which is why those two values were chosen.
- **Dynamic scale [P3]:** a controller steps the scale between 0.67 and 0.77 (5 %
  steps, 0.5 s hysteresis) from the measured GPU time. Changing the scale at runtime
  through `Viewport.scaling_3d_scale` is expected to be cheap. **VERIFY** that it does
  not reallocate in a way that hitches.

### 1.5 Memory budget (TARGET; shared memory)

The iGPU has no VRAM of its own: "VRAM" is system RAM handed to the GPU through
GTT, and all of it competes with the CPU for the same dual-channel DDR5 bandwidth. The
budgets are therefore deliberately small compared with the 22 GB installed.

| Pool | Budget | Contents |
|---|---:|---|
| GPU textures | 1.0 GiB | Material library, lightmaps, UI. Itemised in §8.2 |
| GPU geometry | 0.4 GiB | Meshes, MultiMesh buffers |
| GPU render targets | 0.3 GiB | Colour/depth at internal res, shadow atlases, glow mips, upscaler history |
| **GPU total** | **1.7 GiB** | Monitored with `Performance.RENDER_VIDEO_MEM_USED` |
| World streaming (CPU side) | 0.6 GiB | Collision shapes, lane graph, chunk metadata (§6.6) |
| Engine, scripts, audio, pools | 0.7 GiB | |
| **Process total** | **≤ 3.5 GiB** | Leaves the desktop, browser and page cache alone |

### 1.6 Geometry budgets per view (TARGET)

| View | Draw calls | Triangles | Notes |
|---|---:|---:|---|
| Main camera | ≤ 1,500 | ≤ 1.2 M | After frustum + occlusion culling |
| Shadow cascades (all) | ≤ 800 | ≤ 0.6 M | Shadow meshes use lower LODs; small props do not cast |
| Reflection probes | 0 at runtime | 0 | Baked/`UPDATE_ONCE` only |
| Player bike + rider | ≤ 40 | ≤ 45 k (bike ≤ 25 k, rider ≤ 20 k) | Hero asset; LOD0 only within 15 m. Asset budget from the Phase 0 brief, enforced by `fetch_models.py check` |
| One traffic vehicle (LOD0 / LOD2) | 4 / 1 | 5 k / 800 | Phase 0 brief: < 5 k (was 15 k in the first draft of this table) |
| Police car, helicopter (LOD0) | 4 | 8 k | Proposal |
| One pedestrian (skinned / VAT) | 2 / instanced | 6 k / 600 | §7.2 |

Repeated objects (vegetation, street furniture, far traffic, far pedestrians) go through
`MultiMeshInstance3D` explicitly; we do not rely on automatic batching.

### 1.7 Lighting and shadow plan

| Feature | Decision | Why |
|---|---|---|
| Sun | One `DirectionalLight3D` with PSSM shadows | Only real-time shadowed light in the open world |
| Cascades | **2 splits** (Low/Medium), **4 splits** (High) | Godot offers Orthogonal, PSSM 2 and PSSM 4; there is no 3-split mode, so "2–3 cascades" is realised as 2 with a tuned split, or 4 |
| Shadow atlas | 2048 (Low/Medium), 4096 (High); max distance 80–120 m | `rendering/lights_and_shadows/directional_shadow/size` |
| Indirect light | `LightmapGI` baked per chunk + light probes for dynamic objects | Zero runtime GI cost |
| Reflections | One `ReflectionProbe` per chunk, update once; sky fallback | |
| SDFGI, VoxelGI | **Off, never** | Far outside the iGPU budget |
| SSAO | Off by default; High tier only | Lightmaps already carry AO; ORM carries material AO |
| SSR, SSIL, volumetric fog | Off | Fill-rate |
| Glow | On, low quality, HDR threshold ≈ 1.0 so only emissives bloom | Needed for lightbars, sparks, brake glow (§8.6) |
| Local lights | Unshadowed omni/spot only; ≤ 8 visible; see VFX light budget | |

Baked lighting has to coexist with streaming and the floating origin: lightmaps are baked
per chunk in chunk-local space, so translating a chunk does not invalidate them.
**VERIFY** that `LightmapGI` data instanced from a streamed sub-scene behaves when the
chunk root is translated (expected to work; the lightmap UVs are in mesh space).

### 1.8 Quality tiers

| Setting | Low | **Medium (default)** | High |
|---|---|---|---|
| Renderer (`rendering/renderer/rendering_method`) | `mobile` | `forward_plus` | `forward_plus` |
| 3D scale / upscaler | 0.67 bilinear | 0.77 FSR 1 | 1.0 native, or 0.77 FSR 2 |
| Anti-aliasing | FXAA | MSAA 2× | MSAA 2× or temporal via FSR 2 |
| Sun shadows | 2 splits, 2048, 60 m | 2 splits, 2048, 90 m | 4 splits, 4096, 120 m |
| SSAO | off | off | on (low) |
| Live particle cap (§8.5) | 1,500 | 2,400 | 3,000 |
| Skid marks | mesh ribbon | 256 decals | 256 decals |
| Heat haze / lens droplets | off / flat sprites | on | on |
| Traffic / pedestrians (§7) | 30 / 30 | 60 / 80 | 80 / 120 |
| Full-detail chunk ring | 3×3 | 3×3 | 3×3 (LOD1 ring 7×7) |

The renderer cannot be switched while running; the Low tier is selected at launch
(`--rendering-method mobile`, or a launcher option that writes `override.cfg`). The
Mobile renderer limits the number of lights and decals affecting a single mesh, which is
why the Low tier replaces decal skid marks with a ribbon mesh.

### 1.9 Thermal and power

- The 7735HS runs at 35–54 W depending on firmware limits; an iGPU game loads CPU and GPU
  on the same heat-sink, so sustained load is what matters, not peaks.
- **Frame cap:** V-Sync on plus `application/run/max_fps = 60`; menus and the garage cap
  at 30. An uncapped menu is the classic way to cook a mini-PC.
- **Power profile:** `power-profiles-daemon` is installed on the target. The game does not
  change it; the docs recommend `powerprofilesctl set performance` (or `balanced` for a
  quieter fan) and the HUD debug overlay shows the active profile.
- **Thermal test (exit criterion in §10):** 30 minutes of continuous riding must hold the
  frame-time budget, not just the first two minutes.

### 1.10 Wayland and X11

| Topic | Note |
|---|---|
| Display driver | Godot supports both (`--display-driver wayland` / `x11`; project setting `display/display_server/driver.linuxbsd`). Which one 4.8 picks by default for an exported game is a **VERIFY** item; the launcher script will set it explicitly. |
| Presentation | V-Sync is effectively enforced by Wayland compositors. Use the `mailbox` mode only if input latency measurements justify it. |
| Controller input | Independent of the display server (SDL3 + evdev/hidraw). |
| MangoHud | Vulkan layer; works on both. |
| Fullscreen | Exclusive fullscreen does not exist on Wayland; use borderless fullscreen at native resolution. |

### 1.11 How to measure

| Tool | What it answers |
|---|---|
| Godot `Performance` monitors (`TIME_FPS`, `TIME_PROCESS`, `TIME_PHYSICS_PROCESS`, `RENDER_TOTAL_DRAW_CALLS_IN_FRAME`, `RENDER_TOTAL_PRIMITIVES_IN_FRAME`, `RENDER_VIDEO_MEM_USED`) | Per-frame CPU split, draw calls, triangles, GPU memory |
| Custom monitors (`Performance.add_custom_monitor`) | Core step time, rays per tick, live particles, loaded chunks, AI agents per LOD |
| `RenderingServer.viewport_set_measure_render_time` + `viewport_get_measured_render_time_cpu/gpu` | CPU vs GPU render time without an external tool |
| Editor Visual Profiler | GPU time per pass (matches the table in §1.3) |
| `mangohud godot --path game` | Frame-time graph, CPU/GPU load, temperatures, RAM/VRAM |
| `perf record -g` / `perf top` on the running game | Hot spots in the core and binding (build `RelWithDebInfo`) |
| `native/tests` benchmarks | Core cost per sub-step with no engine attached |
| `pw-top` | PipeWire quantum and xruns (§5) |

Every budget in this document gets a custom monitor or a test so it can be checked by a
script rather than by eye.

---

## 2. Project layout, module boundaries, threading, data flow

### 2.1 Repository layout

```
ebike-sim/
├── native/
│   ├── CMakeLists.txt       top-level native build (core, feedback, tests, gdextension)
│   ├── core/                ebike_core: pure C++20 physics library, NO Godot headers
│   │   ├── include/ebike/api.hpp   frozen public contract
│   │   └── src/
│   ├── feedback/            ebike_feedback: haptics mixer, DualSense hidraw output-report
│   │   └── udev/            encoder, procedural audio DSP. Pure C++. udev rule(s) here
│   ├── gdextension/         libebike: thin godot-cpp binding (EBikeBody3D etc.)
│   └── tests/               headless tests of core (+ feedback), run by ctest
├── game/                    Godot 4.8 project: testbed, input, HUD, vfx, bin/ (built .so)
│   └── assets/              res://assets: fetched textures, HDRIs, VFX, models, map data
│                            (git-ignored except READMEs; filled by scripts/assets) [P0]
├── docs/                    this document, ASSETS.md (Phase 0), ATTRIBUTION.md (generated)
├── scripts/                 install-deps-sudo.sh (root installer), setup-arch.sh (checks), build.sh
│   └── assets/              Phase 0 asset pipeline: fetchers, ORM packer, map-data builder,
│                            manifests, unit tests (§9.6)
├── assets_cache/            raw downloads, DEM tiles, Overpass responses (git-ignored)
└── tools/                   local Godot binary (git-ignored)
```

### 2.2 Module boundaries

| Module | May depend on | Must not depend on | Owns |
|---|---|---|---|
| `ebike_core` | C++ standard library | Godot, SDL, OS APIs, threads, wall-clock time | Bike dynamics, tyre/surface model, powertrain, telemetry |
| `ebike_feedback` | `api.hpp` types, libc, hidraw | Godot | Telemetry → haptic effects; DualSense report encoding; audio synthesis |
| `gdextension` | core, feedback, godot-cpp | Game rules | `EBikeBody3D` (extends `RigidBody3D`, wraps `ebike::BikeSim`), Jolt ground query, spec ⇄ Dictionary conversion |
| `game/` (GDScript, scenes, shaders) | The extension's classes | Physics maths | Input mapping, camera, HUD, VFX, world, AI, scoring, garage |

Rules that keep the boundaries honest:

1. Physics behaviour is only changed in `native/core` and is proven in `native/tests`.
   The binding contains no forces, no tuning constants, no "fixes".
2. Everything downstream of physics consumes `BikeTelemetry` only. VFX, haptics, audio
   and scoring never reach into sim internals.
3. `api.hpp` is additive: fields and functions may be added, never renamed or removed
   without updating every consumer.
4. Godot-side code reads telemetry through `EBikeBody3D.get_telemetry()`, a Dictionary
   whose keys are the `BikeTelemetry` field names; per-wheel fields are prefixed
   `front_` / `rear_` (`rear_slip_ratio`, `front_susp_velocity`, `rear_surface` as int).

**Why CMake rather than SCons:** the core and feedback libraries must build and test with
no Godot anywhere near them (CI, `ctest`), and godot-cpp ships a CMake build. One build
system then covers all four native targets; godot-cpp comes in through `FetchContent`
pinned to a tag, so a clean checkout needs no submodules.

### 2.3 Threading model

| Thread | Runs | Rules |
|---|---|---|
| Main | `_process`, `_physics_process`, `_integrate_forces` (bike core), scene tree, GDScript | The only thread that touches the scene tree |
| Jolt job threads | The physics step's internal jobs | Managed by the engine |
| Render thread | Draw submission | Enabled with `rendering/driver/threads/thread_model` (**VERIFY** the 4.8 enum name for the separate-thread option) |
| `WorkerThreadPool` | Chunk load/decode, AI decision batches, occlusion rasterisation | No scene-tree access; results are handed to the main thread through queues |
| `ResourceLoader` threads | `load_threaded_request` for chunk resources | Poll with `load_threaded_get_status` |
| Audio thread | Godot's mixer, pulling from `AudioStreamGenerator` | Our synth pushes from the main thread in P1 (§5) |
| Haptics I/O **[P1]** | Blocking hidraw `write()` of DualSense output reports | Owns the file descriptor; receives the latest report through a lock-free slot |

**Physics is not moved to its own thread in Phase 1.** `physics/3d/run_on_separate_thread`
stays off: the bike core runs inside `_integrate_forces`, issues ray casts through
`PhysicsDirectBodyState3D.get_space_state()`, and reads surface metadata from collider
objects. All of that is trivially safe on the main thread. Moving the step off-thread is
a Phase 3 experiment gated on measurements (**VERIFY** where 4.8's Jolt integration
invokes force-integration callbacks when the server is wrapped in a thread).

### 2.4 Data flow

```mermaid
flowchart LR
    PAD[Gamepad<br/>SDL3 via Godot Input] --> MAP[InputMap actions<br/>game/input]
    MAP --> RI[Rider input shaping<br/>dead-zones, curves, stunt modifier]
    RI -->|ebike::BikeInput| BODY[EBikeBody3D<br/>_integrate_forces, 120 Hz]
    BODY -->|advance dt=1/120, substeps=2| SIM[ebike::BikeSim<br/>240 Hz core]
    SIM -->|IGroundQuery rays| JOLT[(Jolt space<br/>colliders + surface meta)]
    SIM -->|lin_vel, ang_vel| BODY
    BODY -->|pose integration, chassis collisions| JOLT
    SIM -->|BikeTelemetry| TEL{{Telemetry<br/>Dictionary / struct}}
    TEL --> VIS[Visuals<br/>wheel, fork, swingarm, rider pose]
    TEL --> VFX[VFX arbiter<br/>particles, decals, lights]
    TEL --> HAP[Haptics mixer<br/>ebike_feedback]
    TEL --> AUD[Audio synth<br/>ebike_feedback]
    TEL --> SCORE[Stunt detection<br/>scoring, cash]
    TEL --> HUD[HUD]
    HAP -->|hidraw output report| DS[DualSense]
    HAP -->|Input.start_joy_vibration| XB[Xbox pad]
    AUD -->|AudioStreamGenerator| PW[Godot mixer → PulseAudio API → PipeWire]
    SCORE --> HEAT[Heat system P3]
```

Telemetry is sampled once per rendered frame for presentation (visuals, VFX, HUD, audio
parameters) and once per physics tick for anything that must not miss a one-tick event
(stunt detection, impact haptics). Events such as `bottomed` are latched by the binding
until the next presentation read so a 120 Hz spike is never lost at 60 FPS (**OPEN**:
whether the latch lives in the binding or in the consumers; §11.3).

---

## 3. Two-wheel physics architecture

### 3.1 Conventions (from `api.hpp`, identical to Godot)

| Quantity | Convention |
|---|---|
| Axes | right = +X, up = +Y, forward = −Z |
| Units | SI, radians, `double` everywhere in the core. Spec fields suffixed `_deg` are degrees |
| Lean | > 0 leaning right |
| Steer | > 0 bars turned right |
| Pitch | > 0 nose up (wheelie) |
| Wheel index | 0 = front, 1 = rear; spin > 0 rolling forward |
| Slip ratio | (ωR − v) / \|v\|; + wheelspin, − braking |
| Suspension velocity | > 0 compressing |
| Body origin | Nominal bike + rider centre of mass |
| Tail point | `tail_x/y/z` in body frame, +z = behind |

### 3.2 Hosting model **[P1]**

```
Godot physics tick (120 Hz)
└─ EBikeBody3D._integrate_forces(state)            custom_integrator = true
   ├─ read state: transform, linear_velocity, angular_velocity → ebike::ChassisState
   ├─ BikeSim::advance(dt = 1/120, substeps = 2, input, ground_query, chassis)
   │    └─ per sub-step (1/240 s): 3 rays per wheel + tail probe through IGroundQuery,
   │       then the force pipeline of §3.4, semi-implicit Euler on all DOFs
   ├─ write back ONLY chassis.lin_vel / chassis.ang_vel to the body state
   └─ cache telemetry for consumers
Jolt then integrates the pose with those velocities and resolves chassis-vs-world contacts.
```

| Decision | Justification |
|---|---|
| `custom_integrator = true` | Jolt must not add its own gravity or damping; the core owns every force. Jolt still performs collision response for the chassis shape. |
| 120 Hz tick, 240 Hz sub-steps | Radial tyre stiffness is 180 kN/m against roughly 9 kg unsprung mass: a natural frequency near 22 Hz that also has to survive bump-stop rates of 250 kN/m. 240 Hz gives about 10 samples per cycle; 120 Hz for Jolt keeps collision cost down and halves the number of pose hand-overs. |
| Velocity-only write-back | The core integrates its own copy of the pose across the two sub-steps for accuracy, but the authoritative pose is Jolt's, so chassis contacts (walls, cars, the ground in a crash) are resolved by one solver only. |
| `SimConfig::body_contacts = false` in the Godot host | Jolt owns chassis collision. The core only *detects* tail contact for telemetry. In headless tests it is `true` and the core resolves frame/tail/bar contact itself. |
| Rays, not a wheel collider | A tyre contact patch on triangle meshes produces noisy normals; three rays per wheel (centre and fore/aft) give a filtered patch plane and catch kerb and jump-lip edges. Cost: (3 + 3 + 1) × 2 sub-steps ≈ 14 rays per tick. |
| `IGroundQuery` interface | Analytic terrain in tests (flat, slope, sine bumps, step, jump) and Jolt ray casts in the game run the *same* core code. |
| Determinism | Fixed step, no wall-clock, no threads, no engine types in the core: same inputs give bit-identical outputs. This is what makes headless handling tests meaningful. |

**Surface lookup [P1]:** the collider hit by a ray carries a metadata entry `surface`:
an int (a value of `ebike::Surface`) or a short name (`dry_asphalt`, `wet_asphalt`,
`paint_metal`, `pump_tarmac`, `hardpack`, `gravel`, `mud`, `sand`, `grass`, `wood`).
Colliders without it resolve to a default. The result is cached per collider, so
changing a collider's surface at runtime requires `EBikeBody3D.clear_surface_cache()`.
One collider therefore has exactly one surface; §6.4 covers what that means for terrain.

### 3.3 Degrees of freedom

| DOF | Count | Integrated by | Notes |
|---|---:|---|---|
| Chassis position + orientation | 6 | Jolt (pose), core (velocities) | Sprung mass: frame + rider point-mass |
| Suspension travel, front and rear | 2 | Core | Unsprung mass is a real DOF, so wheel hop, pack-down and hub-motor weight penalties emerge |
| Wheel spin, front and rear | 2 | Core | `spin_inertia`; drive, brake and tyre torques |
| Steering angle | 1 | Core | `steer_inertia`, `steer_damping`, trail from head angle + fork offset: self-aligning and capable of a real tank-slapper |
| Rider centre-of-mass offset | 3 | Core (servo, `agility` rad/s) | Fore/aft, lateral, vertical (crouch/preload) within `RiderSpec` limits |
| Powertrain | states | Core | Motor and controller temperature, state of charge |
| Tyre relaxation | 2 per wheel | Core | First-order lag of slip over the relaxation length |

### 3.4 Force pipeline per sub-step

```
1. Rider servo        input.body_lat/body_fore/crouch → rider CoM offset (2nd-order, agility)
2. Assist layer       lean target from input.steer → steering torque request
                      low-speed stability, wheelie assist, air control   (all scale to zero)
3. Ground sensing     3 rays per wheel → contact point, normal, surface; tail probe
4. Tyre radial        tire_stiffness/tire_damping on penetration + surface sinkage
5. Suspension         spring (preload, progression), compression/rebound damping, bump stop
                      → unsprung mass acceleration, force on chassis
6. Powertrain         throttle, power map, regen → motor torque under voltage/current/thermal
                      limits → wheel torque;   brakes → brake torque, rotor heat
7. Tyre slip          slip ratio, slip angle (with relaxation length), camber from lean
8. Tyre forces        Pacejka-style longitudinal and lateral curves scaled by
                      SurfaceParams × tire_surface_grip, camber thrust, friction ellipse,
                      rolling resistance, sinkage drag
9. Steering dynamics  trail × lateral force + gyroscopic + assist torque → steer DOF
10. Aero              ½·ρ·CdA·v²
11. Integrate         semi-implicit Euler: wheel spin, suspension, steer, rider, chassis
12. Telemetry, crash detection (low-side, high-side, loop-out, endo, impact)
```

The **assist layer** (`AssistSpec`) sits on top of the physics and is the only place
where "arcade" lives: `balance` (lean-angle steering controller gain),
`low_speed_stability` (feet-down righting below about 2 m/s), `max_lean_deg`,
`wheelie_assist`, `air_control`. Every one of them is a gain that can be set to zero,
which leaves the raw simulation: stick → steering torque, and the rider must
counter-steer. Difficulty presets are therefore data, not code paths.

### 3.5 Surface physics matrix

`SurfaceParams` per `ebike::Surface`, looked up with `surface_params()`. The numbers
below are **design targets**; the authoritative values are the table in
`native/core/src`, and a test should print it so this section can be regenerated
rather than hand-synchronised.

| Surface | μ long | μ lat | slide ratio | stiffness | Crr | sinkage (m) | roost | haptic gain | Character |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---|
| `DryAsphalt` | 1.10 | 1.05 | 0.80 | 1.00 | 0.012 | 0 | 0 | 0.10 | Reference grip, sharp peak |
| `WetAsphalt` | 0.75 | 0.70 | 0.65 | 0.90 | 0.014 | 0 | 0.05 | 0.08 | Lower peak, bigger drop once sliding |
| `PaintMetal` | 0.55 | 0.45 | 0.55 | 0.90 | 0.010 | 0 | 0 | 0.05 | Lane paint, storm grates: sudden loss |
| `PumpTarmac` | 1.15 | 1.10 | 0.82 | 1.00 | 0.010 | 0 | 0 | 0.04 | Smooth, fast, predictable |
| `Hardpack` | 0.85 | 0.80 | 0.80 | 0.70 | 0.025 | 0.005 | 0.35 | 0.30 | Clay MX dirt: grippy until it breaks |
| `Gravel` | 0.60 | 0.55 | 0.85 | 0.45 | 0.040 | 0.015 | 0.55 | 0.60 | Fire trail: soft build-up, drifts well |
| `Mud` | 0.45 | 0.40 | 0.90 | 0.35 | 0.080 | 0.060 | 0.90 | 0.45 | Ruts, heavy drag |
| `Sand` | 0.50 | 0.45 | 0.95 | 0.30 | 0.120 | 0.080 | 1.00 | 0.35 | Front tucks, needs speed to float |
| `Grass` | 0.55 | 0.50 | 0.75 | 0.50 | 0.050 | 0.010 | 0.25 | 0.40 | Slippery when leaned |
| `Wood` | 0.80 | 0.75 | 0.70 | 0.90 | 0.015 | 0 | 0 | 0.25 | Ramps: fine dry, abrupt at the limit |

**Tyre interaction** (`tire_surface_grip(TireType, Surface)`, multiplier on μ; design targets):

| Tyre | Dry asph. | Wet asph. | Paint/metal | Pump | Hardpack | Gravel | Mud | Sand | Grass | Wood |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| `Slick` | 1.00 | 0.85 | 0.80 | 1.00 | 0.65 | 0.60 | 0.40 | 0.50 | 0.50 | 0.90 |
| `DualSport` | 0.92 | 0.95 | 0.90 | 0.92 | 0.90 | 0.90 | 0.75 | 0.80 | 0.85 | 0.95 |
| `Knobby` | 0.80 | 0.85 | 0.80 | 0.82 | 1.10 | 1.10 | 1.15 | 1.10 | 1.10 | 0.90 |

`tire_width` additionally reduces sinkage (flotation) on `Mud` and `Sand`.
`roughness_amp`/`roughness_freq` add small-scale height noise so gravel chatters the
suspension without needing geometry.

**Wetness.** The enum has one wet surface (`WetAsphalt`). Rain in Phase 3 is implemented
by the host retagging colliders (`dry_asphalt` → `wet_asphalt`) and clearing the surface
cache; paint and metal are always treated as the slippery case. A continuous wetness
input to the core does not exist today (**OPEN**, §11.3).

### 3.6 Powertrain model

All parameters are in `PowertrainSpec`. The model per sub-step:

| Stage | Relation |
|---|---|
| Torque constant | Kt = 60 / (2π·`motor_kv`) N·m/A |
| Back-EMF | motor rpm / `motor_kv`; available phase current falls as back-EMF approaches the sagged pack voltage (field-weakening is not modelled) |
| Phase-current limit | torque ≤ Kt × `phase_amps_max` (low-speed thrust limit) |
| Battery-current limit | electrical power ≤ V_sag × `battery_amps_max` (high-speed power limit) |
| Voltage sag | V_sag = V_oc(SoC) − I_batt × `pack_resistance` |
| Wheel torque | motor torque × `gear_ratio` × `efficiency` (ratio 1 for a direct hub) |
| Regen | Negative torque on closed throttle, limited by `regen_amps_max` and `regen_level` 0–3 |
| Heat | I²R in motor (`motor_resistance`) and controller (`ctrl_resistance`) into thermal masses, cooled by `motor_cooling`/`ctrl_cooling` towards `ambient_temp` |
| Derating | `thermal_derate` falls from 1 at `motor_temp_derate_start` to 0 at `motor_temp_limit`; the controller cuts at `ctrl_temp_limit` |
| Power maps | `PowerMap::{Eco, Street, Race, Full}` scale the current limits and shape the throttle curve |

Worked example with the default-constructed `PowertrainSpec` (60 V, kv 60, 380 A phase,
110 A battery, ratio 7.6, 0.34 m wheel): Kt = 0.159 N·m/A → 60 N·m at the motor →
about 414 N·m at the wheel → about 1.2 kN of thrust; the battery limit is 6.6 kW before
sag, and sag at full current is 110 A × 0.045 Ω ≈ 5 V. Hub motors differ in exactly the
ways riders notice: ratio 1, so high phase current and heat at low speed, and the motor
mass sits in `wheel[1].unsprung_mass`, which the suspension DOF turns into worse
bump compliance.

### 3.7 Roster: four tiers

Presets come from `make_preset(BikePreset)`. Descriptions are class-style on purpose: no
real model names, logos or liveries ship in the game. Figures are design targets; the
presets in the core are authoritative.

| Tier | `BikePreset` | Class | Peak power | Bike mass | Drive | Top speed | Character |
|---:|---|---|---:|---:|---|---:|---|
| 1 | `DiyHub1000W` | DIY hub conversion on a heavy MTB frame | ~1 kW | ~32 kg | `RearHub` | ~45 km/h | Weak brakes, heavy rear wheel, overheats on hills, flexy fork |
| 2 | `LightEmoto6kW` | Light e-moto, 60 V mid-drive | 6–8 kW | ~58 kg | `MidDrive` | ~80 km/h | Wheelies on throttle, short wheelbase, the stunt all-rounder |
| 3 | `Emoto20kW` | 72 V performance e-moto | 12–25 kW | ~85 kg | `MidDrive` | ~110 km/h | Needs throttle control; real suspension |
| 4 | `Apex60kW` | Full-size MX e-moto, 80 hp class | ~60 kW | ~118 kg | `MidDrive` | ~130 km/h | Loops out on a careless throttle hand; roost cannon |

### 3.8 Upgrades as data **[P2]**

An upgrade is an edit to a `BikeSpec`, applied with `BikeSim::set_spec()` (live, in the
garage or on the stand). No upgrade adds code.

| Upgrade family | Fields touched |
|---|---|
| Controller | `battery_amps_max`, `phase_amps_max`, `ctrl_resistance`, `ctrl_cooling`, `regen_amps_max` |
| Battery | `pack_voltage_nominal`, `pack_capacity_ah`, `pack_resistance`, `bike_mass` |
| Motor | `motor_kv`, `motor_resistance`, `motor_thermal_mass`, `motor_cooling`, mass |
| Gearing | `gear_ratio` |
| Suspension | `spring_rate`, `progression`, damping, `travel` |
| Brakes | `brake_torque_max` (and rotor thermal constants when exposed) |
| Tyres | `tire`, `tire_width`, `tire_stiffness` |
| Weight / geometry | `bike_mass`, `com_height`, `steer_damping` (steering damper), `fork_flex` |
| Scrape bar | `tail_x/y/z` |

The garage stores a base preset plus an ordered list of deltas (`{field, op, value}`) in
a Godot `Resource`; the effective spec is rebuilt and validated (range clamps) before it
is handed to the core. Trade-offs are physical: a bigger hub motor raises unsprung mass,
a bigger pack raises `bike_mass` and moves `com_rear_bias`.

### 3.9 Stunt detection from telemetry **[P2]**

A `StuntTracker` (GDScript first, C++ if it shows up in profiles) consumes telemetry at
the physics rate. Thresholds are tuning defaults.

| Stunt | Detection | Scored on |
|---|---|---|
| Wheelie | `rear_grounded && !front_grounded` for ≥ 0.3 s and `pitch_angle` > 10° | Distance (∫ `forward_speed`), time in the balance band (45–70°), speed |
| Scrape wheelie | Wheelie with `tail_contact` and `tail_scrape_speed` > 2.8 m/s (10 km/h) | Scrape distance, bonus multiplier while sparks fly |
| Stoppie | `front_grounded && !rear_grounded` ≥ 0.3 s and `pitch_angle` < −8° | Distance, peak angle |
| Air | `airborne` with `air_time` > 0.4 s | Air time, height gained |
| Scrub | Airborne, \|`lean_angle`\| > 35° within 0.3 s of take-off and low apex for the take-off speed | Lean, how much height was shaved |
| Whip | Airborne, \|`drift_angle`\| > 30° then back under 10° before touchdown | Peak angle, recovery |
| Flip / spin | Integrated pitch or yaw passes ±360° while airborne | Rotations |
| Drift / burnout | \|`rear_slip_ratio`\| > 0.25 or \|`drift_angle`\| > 12° on asphalt for ≥ 0.5 s | Time, angle |
| Clean landing | `landing_impact` low for the air time, no `bottomed`, wheels within 15° of the slope | Multiplier on the airborne stunts |
| Leg tricks **[P2 design]** | Stunt modifier + direction while airborne or in a wheelie selects a rider pose (no-footer, one-hander, can-can) | Hold time; must be released before landing |

Leg tricks are animation with physical consequences: the rider skeleton is posed by IK
(hands on grips, feet on pegs as the default targets; a trick releases targets), and
while a trick is held the rider's control authority drops (smaller body-shift range,
no rear brake with a foot off the peg). Landing with a trick held, or any
`crashed` flag, triggers a **ragdoll bail**: the rider skeleton switches to physical
bones with the chassis velocity plus a separation impulse, the bike continues as a
plain rigid body, and the player is reset after the ragdoll settles. This needs inputs
the core does not have yet (**OPEN**, §11.3).

### 3.10 Scoring, cash, banking and forfeits **[P2]**

| Rule | Behaviour |
|---|---|
| Combo pot | Stunt points accumulate in an unbanked pot with a multiplier that grows with variety and chaining (cap ×8) |
| Banking | The pot converts to cash when the bike has been stable (both wheels down, no slide, no stunt) for 1.0 s |
| Forfeit | A crash before banking loses the whole pot; a sketchy landing (`bottomed` or high `landing_impact`) halves the multiplier instead |
| Pursuit hold **[P3]** | While heat > 0 nothing banks. The pot keeps growing and pays out, times an escape bonus, only on escape |
| Escape bonus **[P3]** | ×1.25 / ×1.5 / ×2 / ×3 / ×4 for heat 1–5 at the moment of escape |
| Busted **[P3]** | Pot lost plus a fine (percentage of cash, rising with heat); the bike is impounded until the fine is paid |
| Venue events | Race circuit, pump track and MX track pay fixed purses for times and scores; no heat inside venues |
| Cash sinks | Upgrades, bikes, repairs after crashes, fines |

---

## 4. Input and haptics architecture

### 4.1 Action map **[P1]**

| Action | DualSense | Xbox | Feeds | Notes |
|---|---|---|---|---|
| Steer / lean | Left stick X | Left stick X | `BikeInput.steer` −1..1 | With assists on this is a lean target; with assists off it is steering torque |
| Rider weight lateral | Right stick X | Right stick X | `body_lat` | |
| Rider weight fore/aft | Right stick Y | Right stick Y | `body_fore` (+ = forward) | Stick up = forward; the sign is flipped from Godot's axis |
| Throttle | R2 | RT | `throttle` 0..1 | Adaptive-trigger resistance on DualSense |
| Front brake | L2 | LT | `front_brake` 0..1 | |
| Rear brake | L1 | LB | `rear_brake` 0..1 | Digital button on both pads: shaped by a 120 ms attack / 80 ms release ramp |
| Stunt modifier | R1 (hold) | RB (hold) | Game layer | While held, face buttons and the right stick select tricks instead of shifting weight |
| Tricks | R1 + △ ○ ✕ □ / right stick | RB + Y B A X / right stick | Game layer **[P2]** | |
| Preload / crouch | ✕ (hold, release to pop) | A | `crouch` 0..1 | **Proposed binding**: the design brief does not assign one (**OPEN**) |
| Power map up / down | D-pad up / down | D-pad up / down | `power_map` (Eco, Street, Race, Full) | |
| Regen less / more | D-pad left / right | D-pad left / right | `regen_level` 0..3 | |
| Reset / respawn | Touchpad click | View | Game layer | |
| Pause | Options | Menu | Game layer | |
| Camera look-back | R3 | R3 | Game layer | |

### 4.2 Input pipeline and remapping

- All bindings are Godot `InputMap` actions (`steer_left`/`steer_right`, `throttle`, …);
  gameplay code never reads raw buttons or axes.
- Shaping happens in one place (`game/input`): radial dead-zone, per-axis response curve,
  trigger dead-zone and the rear-brake ramp, then the `BikeInput` struct is filled once
  per physics tick.
- **Remapping:** the settings screen rewrites `InputMap` events at runtime
  (`InputMap.action_erase_events` / `action_add_event`) and persists them to
  `user://input.cfg`. Analog actions accept only axes, the modifier only buttons.
- Keyboard bindings exist for development only; they are not a supported way to play.
- Device type (DualSense vs Xbox vs generic) is detected from the joypad name/GUID to
  pick glyphs and the haptics backend.

### 4.3 Haptics backends

| Device | Rumble | Triggers | Path | Status |
|---|---|---|---|---|
| DualSense, USB | Both motors, in our report | Adaptive triggers | hidraw output report **0x02** | **[P1]** |
| DualSense, Bluetooth | Both motors | Adaptive triggers | hidraw output report **0x31** with sequence tag and trailing CRC-32 | **[P1]**, higher risk (§10.2) |
| Xbox pads | Dual motor | none | `Input.start_joy_vibration(device, weak, strong, duration)` | **[P1]** |
| Xbox impulse triggers | — | Trigger motors | Optional SDL3 backend (`SDL_RumbleGamepadTriggers`) | Experimental, off by default |
| Anything else | Dual motor if Godot reports it | none | Godot | Best effort |

The encoder in `native/feedback` is the source of truth for report layouts. The mixer
produces a device-independent `HapticFrame` (two rumble channels, two trigger effects);
backends translate it. On DualSense both rumble and triggers travel in the same report,
so Godot's vibration call is not used for that device, to avoid two writers fighting.

**Known hazard:** SDL's own DualSense driver may also write output reports (rumble, LED)
to the same device. If it does, its reports can reset our trigger effects. Mitigations in
order: never call Godot vibration for a DualSense; resend the trigger state every report;
if needed, disable SDL's enhanced PS5 reports through the corresponding SDL hint
(**VERIFY** the hint name and that Godot lets us set it).

### 4.4 Haptics mapping (telemetry → effect)

| Telemetry | DualSense | Xbox | Scaling |
|---|---|---|---|
| `wheel_torque`, `throttle` | R2 resistance rises with delivered torque | — | Light on tier 1, firm wall on tier 4 |
| `rear_slip_ratio` > 0.15 | R2 vibration, frequency rising with slip | High-frequency motor | Wheelspin is felt in the throttle finger |
| `thermal_derate` < 1 | R2 goes slack as power is cut | Slow low-frequency pulse | "The motor is cooking" without looking at the HUD |
| `front_brake`, `front_load` | L2 progressive resistance | — | |
| `front_locked` / `front_grip_usage` > 0.95 | L2 buzz at 25–40 Hz | High-frequency pulses | Lock-up warning |
| `rear_brake` rising edge, then rear brake torque × `rear_wheel_speed` (**rear-brake bite**) | Left grip actuator: one 25 ms high-frequency click at pad contact, then a fine "pad drag" grain while the 120 ms ramp builds and the wheel is turning | High-frequency motor: one short pulse, then a faint buzz | See the note below |
| `rear_locked` | Short high-frequency rumble | Same | Replaces the bite grain the moment the wheel locks |
| Surface: `haptic_gain` × speed × load, `roughness_freq` | High-frequency rumble texture | High-frequency motor | Gravel chatters, pump tarmac is silent |
| `front_/rear_susp_velocity`, `bottomed`, `bottom_out_force` | Low-frequency thump | Low-frequency motor | |
| `landing_impact` | Low-frequency hit, decaying | Same | Scaled by impact speed |
| `tail_contact`, `tail_scrape_speed` | High-frequency grind, both triggers tick | High-frequency motor | |
| `motor_rpm`, `phase_current` | Faint low-frequency hum under load | Same, lower | Off below a current threshold |
| `crashed` | Full hit, then silence | Same | |
| `regen_level`, negative `motor_torque` | R2 light pulsing on closed throttle | — | |

**Rear-brake bite.** The rear brake is a digital L1 / LB press (§4.1), and L1 has no
adaptive-trigger motor, so the cue cannot be trigger resistance. It is rendered on the
rumble actuators in two parts. (1) *Contact click:* on the press edge, a single 25 ms
burst at high frequency on the left actuator, which sits under the hand that pressed L1;
its amplitude scales with wheel speed (nothing to bite on at standstill) and with the
bike's brake strength, so tier 1 cable brakes feel dull and the apex bike's hydraulic
caliper snaps. (2) *Pad drag:* while the input ramp of §4.1 rises and the wheel still
turns, a low-amplitude grain proportional to delivered rear brake torque × wheel speed,
fading to nothing as the wheel stops; `rear_brake_fade` (hot pads) thins it out. If the
wheel locks, the `rear_locked` rumble takes over, which is the message "you went past the
bite". The L2 trigger is deliberately left alone: it belongs to the front brake, and a
tick there would be read as front-brake feedback. On Xbox pads the same two parts go to
the high-frequency motor. Status: designed here; the mixer source is a Phase 2 item for
`native/feedback`.

Mixing rules: each channel takes the maximum of its sources after per-source gain, then a
limiter; a global intensity slider and a "triggers off" toggle are mandatory settings.

### 4.5 udev permissions

Writing hidraw reports requires access to `/dev/hidraw*`, which a normal user does not
have by default. `native/feedback/udev/` holds a rule that tags the DualSense hidraw
nodes (USB and Bluetooth) with `uaccess` for the logged-in user. Rule files using
`uaccess` must sort before `73-seat-late.rules`, hence a `70-` prefix.

- `scripts/setup-arch.sh` prints the rule and the install commands; it installs it only
  with `--udev`.
- Many systems already have equivalent rules (the target has `steam-devices`). The game
  must therefore **probe** (try to open the node) rather than assume, and degrade to
  Godot rumble with a one-line hint in the settings screen when access is denied.
- No part of the game runs as root, ever.

---

## 5. Audio architecture

### 5.1 Voices

| Voice | Source | Driven by | Phase |
|---|---|---|---|
| Motor whine | Synth: harmonic stack on electrical frequency | `motor_rpm`, `phase_current`, `motor_torque` sign | P1 |
| Inverter / PWM whine | Synth: narrow high partials, level with current | `phase_current` | P1 |
| Reduction / chain whine (mid-drive) | Synth: mesh frequency = rpm × teeth | `motor_rpm`, `wheel_torque` | P1 |
| Tyre roll | Filtered noise, band and level per surface | `speed`, `rear_surface`, wheel `load` | P1 |
| Tyre slip / scrub | Noise + resonator | `slip_ratio`, `slip_angle`, `grip_usage` | P1 |
| Wind | Filtered noise, ∝ v² | `speed` | P1 |
| Suspension, bottom-out, landing | One-shot bursts | `bottomed`, `landing_impact` | P1 |
| Tail scrape | Metallic noise | `tail_contact`, `tail_scrape_speed`, `tail_surface` | P1 |
| Regen | Descending whine | negative `power_kw` | P1 |
| Traffic, sirens, helicopter, ambience, pedestrians | Samples on `AudioStreamPlayer3D` | World state | P3 |
| UI, cash, stunt stingers | Samples | Scoring | P2 |

### 5.2 Signal path and latency (TARGET)

```
BikeTelemetry ─► ebike_feedback synth (C++, 48 kHz stereo float)
              ─► AudioStreamGeneratorPlayback.push_buffer()        [main thread, each frame]
              ─► Godot audio bus "Bike" (limiter) ─► Master
              ─► Godot PulseAudio driver ─► pipewire-pulse ─► PipeWire graph ─► device
```

| Stage | Latency | Setting |
|---|---:|---|
| Generator queue | 35–50 ms | Keep about 2.5 frames queued so one late frame does not underrun; `AudioStreamGenerator.buffer_length` ≈ 0.1 s as the ceiling |
| Godot output buffer | ~15 ms | `audio/driver/output_latency` (default 15) |
| PipeWire quantum | 5–21 ms | 1024/48000 by default; the launcher may request less with `PIPEWIRE_LATENCY=256/48000` or `PULSE_LATENCY_MSEC` |
| **Total, Phase 1** | **≈ 60–85 ms** | Acceptable for a continuous motor tone; marginal for impacts |

- `audio/driver/mix_rate` is set to 48000 to match PipeWire's default graph rate and
  avoid a resampler.
- Godot reaches PipeWire through the PulseAudio API. A native PipeWire driver in 4.8 is
  a **VERIFY** item; nothing here depends on it.
- **Planned upgrade [P2]:** replace the generator with a custom `AudioStream` /
  `AudioStreamPlayback` implemented in the extension, so the synth is pulled on the
  audio thread and the generator queue disappears (target ≈ 25–35 ms). Telemetry then
  crosses threads through a small lock-free parameter block.

### 5.3 Budgets (TARGET)

| Item | Budget |
|---|---|
| Synth CPU | ≤ 0.3 ms per 512-frame block (≈ 3 % of one core) |
| Sample voices | ≤ 32 simultaneous `AudioStreamPlayer3D`, nearest/loudest first |
| Audio memory | ≤ 150 MB; long ambiences streamed (Ogg Vorbis), short one-shots as WAV |
| Underruns | Zero in a 30-minute session (`pw-top` ERR column, plus a counter on the generator) |

---

## 6. World: Oran Park 1:1, 16 km × 16 km **[P3]**

Nothing in this section exists in Phase 1. Phase 1 uses a hand-built testbed scene.

### 6.0 Lead decisions of 2026-12-23: Oran Park at 1:1 is the primary map

These decisions supersede parts of §6.1–6.10, which are kept below as the record of the earlier design. Where
a later subsection disagrees with this one, this one holds. The data pipeline, file formats and measurements
are in [ORAN_PARK.md](ORAN_PARK.md).

1. **Primary multiplayer map = Oran Park, NSW, at true scale.** A 16 km × 16 km square centred on Oran Park
   Town Centre (lat −33.9996, lon 150.7440), in GDA2020 / MGA zone 56 (`EPSG:7856`): 1 Godot unit = 1 grid
   metre, east → +X, north → −Z. It covers Oran Park, Harrington Park, Gregory Hills, Narellan, Cobbitty and
   the edges of Camden, Bringelly and Leppington. **The condensed Sydney (§6.3) is dropped as the plan**; its
   tool (`build_map_data.py`) stays as an optional small-area importer. The grid of §6.1 is unchanged
   (256 chunks of 1 km, same indices, same `chunk_id` as `game/net/net_protocol.gd`), and "0 = harbour surface"
   no longer applies: heights are real elevations (about 42–170 m in this square).
2. **Terrain3D on clients, with all 256 regions loaded; no Terrain3D on the server.** Clients use Terrain3D
   (`region_size 512`, `vertex_spacing 1.953125`, chunk `(cx, cz)` = region `(cx − 8, cz − 8)`), fed from the
   EXR / r16 tiles. At the measured 3.33 MiB per region that is about **850 MiB** for the whole map. This is the
   main min-spec concern: it fits the 22 GB reference machine but not comfortably an 8 GB mini PC next to the
   §1.5 budgets. Proposed option, supported by the data without a rebuild: full-resolution regions only within
   a few kilometres of the players, and the same node grid decimated 4× (128² samples, 7.8 m) for distant
   regions, about 0.2 MiB each; this needs either Terrain3D's runtime `add_region` / `remove_region` (cost
   still to **VERIFY**, §6.10 caveat 1) or a plain low-poly mesh for the far field. The **headless ARM64 server
   does not load Terrain3D at all**: it uses the 65 × 65 height fields (`server/heightfields/`, 3.2 MiB for the
   map), the building collision chunks and the lane graph, 51 MiB in total.
3. **No floating origin.** Terrain3D ignores its node transform (§6.10, observed), the largest coordinate is
   8 km, and the bike core computes in doubles. §6.8–6.9 are therefore **not** implemented. The cost is the one
   computed in §6.8: at 4–8 km from the origin a single-precision ray-hit position is quantised to about
   0.5 mm (1 mm beyond 8.2 km, which the map never reaches), i.e. up to roughly 88 N steps through a 180 kN/m
   tyre. **This is an accepted risk that still has to be measured** (risk 10, Phase 3 exit criterion 5): ride
   the same test at the map centre and at a corner and compare tyre-force noise. Fallbacks if it is felt:
   filter the hit height over the three-ray patch (already planned), or resolve contact height in the core in
   doubles from the height field instead of from the float ray hit.
4. **Per-hit surface for terrain.** The terrain is one collider per chunk whose surface changes under the
   wheel, so the "one `ebike::Surface` per collider" rule cannot hold for it. For terrain hits the surface
   comes from the Terrain3D control map (clients) or the per-chunk surface raster `surface/s_XX_YY.png` /
   `.s8` (anything without Terrain3D), looked up at the hit position. Road, kerb and footpath meshes keep the
   old rule: the chunk loader builds one static body per surface id and tags it (ORAN_PARK.md §5.3).

What already exists (built and measured, ORAN_PARK.md): the OSM extract and layers, the left-hand-traffic lane
graph (75,601 lane edges, 272 clockwise roundabouts, 94.8 % of car lane-km strongly connected), terrain tiles,
road meshes, 55,270 buildings as visual and collision chunks, shared materials, and a reference chunk loader.
What does not: LiDAR elevation (the build uses the 30 m fallback), Terrain3D integration, streaming, vegetation,
the three venues (anchors are proposed), bridges and tunnels.

### 6.1 Grid and coordinates

- 256 chunks of 1,000 m × 1,000 m, indexed `(cx, cz)`, 0–15 each. `cx` grows east (+X),
  `cz` grows south (+Z); north is −Z, matching "forward = −Z".
- World-space origin of chunk `(cx, cz)`: `(cx·1000 − 8000, 0, cz·1000 − 8000)` in
  *global* coordinates. Scene coordinates differ by the floating-origin offset (§6.9).
- Heights are metres above the game's sea level (0 = harbour surface).

### 6.2 Data sources and licensing

| Data | Source | Licence | Obligation |
|---|---|---|---|
| Roads, buildings, land use, traffic signals, surfaces | OpenStreetMap: Geofabrik Australia extract cut to a Sydney bounding box, or Overpass for small windows | ODbL 1.0 | Credit "© OpenStreetMap contributors" visibly (credits screen and map screen). Share-alike applies to any *derivative database* we distribute |
| Elevation, preferred | NSW Spatial Services 5 m DEM and 1 m / 2 m LiDAR-derived DEMs through the national ELVIS portal (interactive order, links by e-mail: a manual step, checklist in `docs/ASSETS.md` §4) | Creative Commons Attribution (confirm the version on each tile's metadata) | Attribute the State of New South Wales (Spatial Services) with the wording the metadata requires |
| Elevation, fallback | Copernicus GLO-30 (AWS Open Data, no login; fetched automatically in Phase 0) | Free use under the Copernicus DEM licence | Reproduce the required DLR/Airbus/Copernicus credit line. A 30 m *surface* model: only good enough to exercise the pipeline |
| Elevation, fallback | SRTM 1-arc-second | Public domain (NASA/USGS) | Citation requested, not required |
| Bathymetry / coastline | OSM coastline; harbour floor is authored | ODbL | As above |
| Textures, models | Authored or CC0 libraries (Poly Haven, ambientCG, Kenney, Quaternius); CC0 / CC BY models from Sketchfab | Per asset | Manifests in `scripts/assets/` are the ledger; `docs/ATTRIBUTION.md` is generated from them; process in `docs/ASSETS.md` |

**ODbL position.** Rendered meshes are plausibly a "Produced Work" (attribution only), but
the baked lane graph is close to a "Derivative Database", which would have to be offered
under ODbL. The low-risk plan: publish the importer and the intermediate derived database
openly, so share-alike is satisfied whichever way it is read. This is a legal question
for the project owner, not something an engineering spec can settle; it is in the risk
register (§10.2). No Google/Apple/Nearmap imagery or data is used at any stage.

### 6.3 The condensing projection

> **Superseded by §6.0 (decision 1).** The primary map is not condensed. Kept as the description of the
> optional `condensed` preset of the Phase 0 tool.

Greater Sydney is roughly 70 km across; the game is 16 km. A uniform scale would shrink
streets to footpaths, so the world is built by **window-and-stitch**:

1. Each zone has one or more *source windows* (real-world rectangles in GDA2020 / MGA
   zone 56, EPSG:7856) and a *destination polygon* in the 16 km square.
2. Each window is mapped by a similarity transform (uniform scale *s*, rotation,
   translation). Street-level zones keep *s* near 1 so road geometry stays rideable;
   long-distance zones are shortened by choosing fewer windows, not by squashing them.
3. Road **centre-lines** follow the transform; road **cross-sections** are regenerated at
   true width (a 3.3 m lane stays 3.3 m).
4. Heights are scaled by *s* times an exaggeration factor of at most 1.5, then road
   grades are clamped to 18 % by smoothing along each way.
5. **Seams** between windows are 150 m blend bands: heightmaps are cross-faded,
   and roads crossing a seam are joined by generated connectors (or authored by hand
   where a landmark approach matters, for example the harbour bridge deck).

| Zone | Key | Real-world source | Scale *s* | Cells | Flavour |
|---|:-:|---|---:|---:|---|
| CBD | C | City centre grid | 1.0 | 13 | Street canyons, heavy traffic, occlusion-culled |
| Harbour approaches | A | Bridge approaches, foreshore, north-shore edge | 0.7 | 16 | Bridge crossing, foreshore paths, stairs |
| Harbour water | H | — | — | 13 | Water; ferries as set dressing |
| Inner West laneways | I | Terrace suburbs | 1.0 | 27 | Tight lanes, parked cars, rear-lane shortcuts |
| Eastern Suburbs | E | Ridge roads down to the coast | 0.6 | 30 | Steep coastal hills, fast descents |
| Bondi coast | B | Beach, promenade, cliff walk | 0.8 | 9 | Sand riding, promenade crowds |
| Western arterials | W | Selected arterial and industrial stretches | 0.3 (stitched) | 57 | Multi-lane roads, long sight lines, highest speeds |
| Bush and fire trails | F | National-park fringe windows | 0.8 | 53 | Gravel fire trails, sandstone, single-track |
| Ocean | O | — | — | 32 | Water, far terrain only |
| Venues | R, M, P | Authored | 1.0 | 6 | See below |

**Proposed zone map** (north at the top; one character per 1 km chunk):

```
cx →  0 1 2 3 4 5 6 7 8 9 A B C D E F
cz 0  F F F F F F F F F A A A H H O O
   1  F F M F F F F F A A A H H H O O
   2  F F F F F W W A A H H H H E O O
   3  W W F F W W W A H H H A A E E O
   4  W W W W W W I A A H A C C E E O
   5  R R W W W I I I A A C C C E E O
   6  R R W W W I I I I C C C C E B O
   7  W W W W W I I P I C C C E E B O
   8  W W W W I I I I I I C E E E B O
   9  W W W W W I I I I I E E E E B O
   A  W W W W W W I I I E E E E B O O
   B  W W W W W W W I I E E E E B O O
   C  F F W W W W W W W E E E B O O O
   D  F F F F W W W W F F E E B O O O
   E  F F F F F F F F F F F B O O O O
   F  F F F F F F F F F F F O O O O O
```

**Embedded venues** (authored geometry dropped into the generated world, heat-free):

| Venue | Key | Chunks | Design |
|---|:-:|---|---|
| Paved race circuit | R | (0–1, 5–6), 2 km × 2 km | About 3.5 km lap, *inspired by* Western Sydney's permanent circuit: flowing, a long straight, a tight infield. Original layout, name and signage |
| MX track | M | (2, 1), in the northern bush | Rutted red-brown clay, tabletops, a rhythm section, berms. `Hardpack` with `Mud` ruts |
| Pump track | P | (7, 7), an Inner West park | Smooth tarmac rollers and berms, `PumpTarmac`; about 60 m × 40 m, sharing its chunk with the park |

### 6.4 Offline importer pipeline

Python driving GDAL and osmium; deterministic; one command rebuilds the world from the
raw downloads. **Stage 1 exists since Phase 0** as `scripts/assets/build_map_data.py`
(§9.6): download, reproject to EPSG:7856, apply the zone transforms, and write height
tiles, a surface raster and per-chunk JSON (roads, paths, lane metadata, intersection
graph, buildings, land use). The mesh, collider and bake stages below are Phase 3 and
consume that neutral output; they will live next to it.

**Terrain representation changed.** The terrain rows of the next table describe the
original plan (pre-decimated meshes and one `HeightMapShape3D` per chunk). The project
owner has since chosen **Terrain3D** as the terrain system; §6.10 describes how it
replaces those rows and what stays. The tile format was chosen so that either route can
be fed from the same files.

```
raw/osm.pbf ─┐                                   ┌─► terrain: height tiles, LOD meshes, collision
raw/dem/*.tif┼─► 1 reproject ─► 2 window+stitch ─┼─► roads: meshes, colliders, lane graph
zones.toml  ─┘      (EPSG:7856)   (§6.3)         ├─► buildings: extruded shells, occluders
                                                 ├─► vegetation and props: MultiMesh transforms
                                                 └─► 3 bake: lightmaps, HLOD, impostors ─► chunks/
```

| Stage | Detail |
|---|---|
| **Heightmap tiling** *(implemented, Phase 0)* | Per chunk **513 × 513** samples at 1.953 m (shared edge row/column with neighbours), stored as 16-bit with a per-chunk offset and scale (sub-centimetre steps). Venue and steep-coast chunks may use **1025 × 1025** (0.977 m). Terrain is flattened and cross-fall-corrected under roads before tiling |
| **Terrain render LOD** | Pre-decimated meshes per chunk rather than a clipmap: LOD0 ≈ 60–120 k triangles (error ≤ 0.1 m), LOD1 ≈ 8–15 k, LOD2 ≈ 1–2 k, each with skirts to hide cracks. Static meshes are the cheapest thing an iGPU can draw: no per-vertex texture fetch, no per-frame CPU work, and they bake into lightmaps |
| **Terrain collision** | `HeightMapShape3D` at the full 513² (or 1025²) grid, inner ring only. Jump faces, kerbs, berms and stairs are never represented by the height field: they are mesh colliders |
| **Road meshes** | OSM ways → centre-line splines → swept cross-sections from `lanes`, `width`, `highway` class; 1 m longitudinal tessellation on curves, up to 8 m on straights. Road colliders are separate `ConcavePolygonShape3D` bodies 3–5 cm above the terrain collider so wheel rays hit the road first |
| **Lane graph** | Directed lane segments with **left-hand traffic**: on a two-way road the lane left of the centre-line travels with the way direction. Nodes carry stop lines, signal phase groups, give-way rules and turn connectors. Stored as a compact binary graph per chunk with cross-chunk link ids |
| **Intersections** | Polygonised from way end-caps; connector lanes as short Béziers; signals from `highway=traffic_signals`, otherwise priority from road class |
| **Surface tagging** | OSM `surface`/`highway`/`landuse` → `ebike::Surface`, written as the `surface` metadata of each collider (table below) |
| **Buildings** | Footprints extruded to `height` or `building:levels` × 3.2 m (zone-dependent default when missing); facade materials from a per-zone palette via texture arrays; roofs flat or simple hip. CBD towers get hand-placed hero meshes later |
| **Vegetation, props** | Scattered from land use and tree nodes: eucalypts, street trees, bins, bollards, parked cars. Output is transform lists per mesh type → `MultiMesh` |
| **Bake** | Lightmap per chunk, one reflection probe, occluders (CBD), HLOD merge and impostor capture (§6.7) |

| OSM tags | `ebike::Surface` | Notes |
|---|---|---|
| `highway=*` with `surface=asphalt` or untagged urban roads | `DryAsphalt` (`WetAsphalt` when raining) | |
| Road markings, crossings, `man_made=manhole`, tram tracks, grates | `PaintMetal` | Generated as thin separate colliders |
| `surface=concrete`, skate/pump facilities | `PumpTarmac` | Also used for sandstone paving and rock platforms until a rock surface exists (**OPEN**) |
| `surface=dirt/earth/compacted`, `highway=track` grade 1–2 | `Hardpack` | |
| `surface=gravel/fine_gravel/unpaved`, fire trails | `Gravel` | |
| `surface=mud`, wetland, MX ruts | `Mud` | |
| `natural=beach`, `surface=sand` | `Sand` | |
| `landuse=grass`, parks, verges | `Grass` | |
| `surface=wood`, boardwalks, ramps | `Wood` | |

**One collider, one surface.** Because the binding resolves the surface per collider, a
chunk's terrain cannot be a single mixed-surface height field. The importer therefore
emits terrain collision as the height field tagged with the chunk's dominant off-road
surface, plus thin *surface patch* colliders (trimesh, 2 cm above) for the other
surfaces. If patch counts get out of hand, the alternative is a per-chunk 8-bit surface
map sampled at the hit position inside the binding (**OPEN**, §11.3).

With Terrain3D (§6.10) the second alternative becomes the design: the terrain's control
map *is* that per-position surface map, and patch colliders are only needed for things
that are not terrain (road markings, grates, timber decks).

### 6.5 Per-chunk baked data

One directory per chunk, Godot binary resources so `ResourceLoader` can load them on
threads. Sizes are estimates for an urban chunk (TARGET); water chunks are near zero.

| File | Content | Disk | Memory |
|---|---|---:|---:|
| `meta.res` | Bounds, zone, dominant surface, neighbour links, spawn points, safehouses | 10 KB | 20 KB |
| `terrain_h.res` | 513² × 16-bit heights + offset/scale *(original plan; with Terrain3D this is the region file `terrain3d_XX_YY.res`: measured 0.3–0.65 MB on disk, 3.3 MiB in memory, §6.10)* | 0.5 MB | 1.1 MB (as floats for the shape) |
| `terrain_lod{0,1,2}.mesh` | Pre-decimated terrain *(original plan; not produced when Terrain3D renders the terrain)* | 2.5 MB | 3 MB |
| `roads.scn` | Road meshes, road and patch colliders | 3 MB | 6 MB |
| `lanes.bin` | Lane graph | 0.2 MB | 0.4 MB |
| `buildings.scn` | Building shells (LOD0), occluders | 4 MB | 6 MB |
| `props.res` | MultiMesh transforms (12 floats each) | 0.5 MB | 0.5 MB |
| `lightmap.res` | 1024² HDR lightmap, compressed | 1.4 MB | 1.4 MB |
| `hlod1.scn` | Merged LOD1 proxy: terrain LOD1 + buildings as boxes, one atlas | 1.2 MB | 2 MB |
| `far.res` | Terrain LOD2 + impostor cards | 0.15 MB | 0.3 MB |
| **Urban chunk total** | | **≈ 13 MB** | **≈ 21 MB** full detail |

World on disk: about 150 land chunks × 8–13 MB ≈ **1.5–2 GB** plus the shared material
library (§8.2). Textures are never stored per chunk.

### 6.6 Runtime streaming

```
ring 0  full detail   3×3  (9 chunks)   meshes, lightmaps, props, collision, lane graph, AI
ring 1  LOD1          5×5  (16 chunks)  hlod1 proxy only, no collision, far traffic as MultiMesh
ring 2  far           rest in frustum   far.res: terrain LOD2 + impostor cards
```

| Mechanism | Design |
|---|---|
| Ring centre | The chunk containing the **predicted** position `p + v · 3 s`, so loading leads the bike. At 130 km/h (36 m/s) a chunk takes 28 s to cross |
| Hysteresis | A chunk is promoted when the predicted position is inside its ring, and demoted only after the player is 150 m beyond the ring boundary. No thrashing when riding along a chunk edge |
| Loading | `ResourceLoader.load_threaded_request()` per file, at most 2 chunks in flight; status polled each frame |
| Instantiation | Time-sliced on the main thread: at most **1.5 ms per frame** of `add_child`, MultiMesh buffer uploads and collider registration, in a priority queue (collision of the chunk ahead first, far props last) |
| Collision | Ring 0 only. The chunk under the predicted position must have its collision live before the bike is within 250 m, otherwise the loader raises its slice to 4 ms and logs a budget violation |
| Memory caps | Ring 0 ≤ 190 MB, ring 1 ≤ 35 MB, ring 2 ≤ 70 MB, plus an LRU cache of 6 recently demoted chunks (≤ 130 MB) to make U-turns free. Hard cap 600 MB, enforced by evicting the cache first |
| Unloading | `queue_free` of the chunk root, spread over frames the same way |
| Fast travel / respawn | Loading screen until ring 0 around the destination is complete |

### 6.7 HLOD, impostors and occlusion

| Technique | Use |
|---|---|
| Automatic mesh LOD | Godot's generated LODs on imported meshes for props, vehicles, buildings |
| Visibility ranges (`visibility_range_begin/end` with fade) | Manual HLOD: ring-0 detail fades into the `hlod1` proxy, which fades into `far` |
| Merged proxies | One mesh and one atlas material per chunk in ring 1: about one draw call per chunk |
| Impostor cards | Skyline towers, bridge, headlands and tree lines in ring 2, captured offline (8 yaw angles) |
| Occlusion culling | `rendering/occlusion_culling/use_occlusion_culling` with baked `OccluderInstance3D` boxes for CBD and Inner West buildings only. Occluders are simple boxes (≤ 300 per chunk) because the software rasteriser's cost is CPU-side |
| Shadow LOD | Ring 1 and beyond never cast into the cascades |

### 6.8 Why a floating origin

> **Superseded by §6.0 (decision 3):** no floating origin. The table below is still the reference for the
> size of the accepted error and for the test that has to confirm it.

Godot's official builds use 32-bit floats for scene transforms and for Jolt. The tyre is
a very stiff spring fed by ray-hit positions, so float quantisation turns directly into
force noise:

| Distance from origin | Float spacing | × 180 kN/m tyre stiffness | Velocity noise at 240 Hz |
|---:|---:|---:|---:|
| 512–1,024 m | 0.061 mm | 11 N | 0.015 m/s |
| 1,024–2,048 m | 0.122 mm | 22 N | 0.029 m/s |
| 4,096–8,192 m | 0.488 mm | 88 N | 0.117 m/s |
| 8,192–16,384 m | 0.977 mm | 176 N | 0.234 m/s |

Static front-wheel load for a 136 kg bike and rider is roughly 610 N. At the far corner
of an un-rebased 16 km map, one quantisation step of the hit point is a 176 N step in
tyre force, about 29 % of that load, arriving as white noise at 240 Hz; the differentiated
position adds roughly another 94 N through the 400 N·s/m tyre damper. That is felt as
buzz in the bars, shows up as false `grip_usage`, and feeds haptics and audio. Within
1 km of the origin the same steps are 11–22 N, under 4 %.

### 6.9 Origin rebasing

> **Not implemented (§6.0, decision 3).**

- **Rule:** when the player's |x| or |z| in scene space exceeds 1,000 m, shift the world
  by `−1000 · round(x / 1000)` on that axis. Shifts are whole chunks, so chunk-local data
  stays aligned, and after a shift the player is back near the centre. Scene-space
  coordinates therefore never exceed about 1 km per axis.
- **What moves:** one `WorldRoot` node holding chunks, AI and props is translated; the
  bike body and other rigid bodies get the same translation applied to their physics
  state in the same physics tick; particles in world space, decals, trails and the
  camera are shifted or reset. Velocities do not change.
- **Core side:** the core works in `double` and receives `ChassisState` each tick, so
  the binding can keep a `double` global offset and present *global* coordinates to the
  core (adding the offset to chassis and hit positions, subtracting it from ray origins).
  The core then never sees a discontinuity, and position-keyed features such as surface
  roughness noise stay continuous across a rebase. The current binding passes scene
  coordinates straight through (**OPEN**, §11.3); it is irrelevant in the Phase 1 testbed.
- **Streaming interplay:** chunk placement is always `global chunk origin − offset`.
  A rebase is scheduled on a frame where no chunk instantiation is in progress and costs
  one transform update per ring-0 collider (**VERIFY** the Jolt cost of moving about
  2,000 static bodies in one tick; if it hitches, colliders are grouped under one static
  body per chunk).
- **Determinism:** rebasing happens at a tick boundary and is recorded in replays.

---

### 6.10 Terrain3D as the terrain system

**Decision (project owner):** terrain is rendered, collided and edited with the
[Terrain3D](https://github.com/TokisanGames/Terrain3D) add-on (C++ GDExtension, MIT).
This section reconciles it with the chunk design above. Chunk streaming stays for
everything that is not terrain: road meshes and colliders, buildings, props, lane graph,
lightmaps, AI.

**What was verified (2026-12-23, scratch project, not yet in `game/`):** release
**v1.1.0** states support for Godot 4.5–4.8; its Linux x86-64 binary loads in the Godot
4.8 stable binary used here; a headless script imported four of our height tiles and
control maps and read heights and texture ids back correctly
(`scripts/assets/examples/import_terrain3d.gd`). **Not verified:** anything that needs a
GPU (clipmap rendering cost on the 680M, texture blending look), collision cost, and
behaviour with 256 regions.

| Topic | Our chunk design | Terrain3D | Reconciliation |
|---|---|---|---|
| Unit | 1 km chunk, 513² samples at 1.953125 m | Region of `region_size` vertices (64–2048) × `vertex_spacing`; regions addressed (−16, −16)…(15, 15), at most 1,024 | `region_size = 512`, `vertex_spacing = 1.953125` → **one region = one chunk**; chunk `(cx, cz)` = region `(cx − 8, cz − 8)`; 256 regions. Regions do not share edge samples, so the importer writes 512² `.r16` tiles next to the 513² PNGs |
| Import | 16-bit height tiles with a global range | `Terrain3DUtil.load_image()` (`.r16` + height range, or `.exr`), `Terrain3DData.import_images([height, control, colour], position, offset, scale)` | Scripted, headless, one call per chunk. Godot cannot read 16-bit PNG as height, hence `.r16` |
| Render LOD | LOD0/1/2 pre-decimated meshes with skirts, HLOD proxies | One GPU clipmap centred on the camera (defaults: `mesh_lods = 7`, `mesh_size = 48`), geomorphing between levels, height fetched in the vertex shader | Terrain3D replaces the terrain meshes and the terrain part of `hlod1` / `far`. This is exactly the per-vertex texture fetch §6.4 wanted to avoid on an iGPU: **measure it first** (TARGET: terrain ≤ 1.5 ms GPU at Medium). If it does not fit, the fallback is the original mesh route from the same tiles |
| Collision | `HeightMapShape3D` per ring-0 chunk | Built-in: `DYNAMIC_GAME` generates node-less shapes around a target (defaults `collision_shape_size = 16`, `collision_radius = 64`); `FULL_GAME` builds everything | Use the dynamic mode with the bike as `collision_target` and a radius that covers the look-ahead of §6.6 (250 m at 130 km/h is far beyond the default 64: **VERIFY** the cost of a larger radius, or keep our own `HeightMapShape3D` for the predicted chunk). Road colliders stay separate meshes 3–5 cm above the terrain, as before |
| Surface per hit | One surface per collider + patch colliders | Control map: per-vertex base texture id, overlay id and blend; `data.get_control_base_id(pos)`, `data.get_texture_id(pos)` | **Resolves OPEN #4.** When the wheel ray hits the Terrain3D body, the binding asks the control map at the hit position and maps texture id → `ebike::Surface`. The importer paints the control map from OSM land use (`surface/s_XX_YY.png`), with texture ids ordered like the enum. Measured from GDScript: 0.4 µs per lookup, so even three rays per wheel are free. Needs a small change in `native/gdextension` (duck-typed `call()`, no build dependency) |
| Authoring | Importer output only | In-editor sculpt and paint tools | Venues (MX track, pump track, race circuit) can be shaped by hand on top of the imported heights; hand edits must live in separate overlay regions or be re-applied, because a re-import overwrites the region |
| Streaming | Rings of chunks, hard memory caps | **All region files in `data_directory` are loaded when the node starts** (observed) | See the memory caveat below |
| Floating origin (§6.9) | Shift every chunk root | **The node ignores its transform** (observed: assigning `position` leaves it at the origin) | See the caveat below |

**Caveats that are not solved yet (each is in the risk register):**

1. **Memory with 256 regions.** Measured per 512² region: height map 1.00 MiB
   (`FORMAT_RF`), control map 1.00 MiB (`FORMAT_RF`), colour map 1.33 MiB (`RGBA8` with
   mips), 3.33 MiB in system memory, and the maps are also uploaded as texture arrays.
   All 256 regions would be about 850 MiB on the CPU side alone, which does not fit §1.5.
   Options, to be decided after a GPU test: (a) only land chunks get a region (about 220
   in the simple preset, fewer in the condensed one) and ocean is the add-on's ocean
   mesh; (b) our streamer adds and removes regions around the player
   (`add_region` / `remove_region`; cost of the texture-array rebuild unknown,
   **VERIFY**); (c) `region_size = 256` at 3.9 m spacing for far zones; (d) fall back to
   the mesh route. Until then the 256-region build is **not** known to fit.
2. **Floating origin.** If the terrain cannot be translated, the rebasing scheme of §6.9
   cannot move it. With a 16 km world the largest coordinate is 8 km, where single
   precision still resolves about 1 mm; the bike core computes in doubles. The likely
   outcome is that rebasing is dropped and replaced by "core in doubles, world centred
   on the origin", but that reverses §6.8 and needs the precision test of Phase 3 exit
   criterion 5 before it is accepted. **OPEN** for the lead (§11.3 #14).
3. **Binary compatibility.** Terrain3D ships prebuilt GDExtension libraries per release
   (`compatibility_minimum = 4.5`; Linux debug 4.5 MB, release 3.8 MB). Each Godot minor
   upgrade needs a matching add-on release or a source build (godot-cpp, scons). Two
   GDExtensions in one project (ours and Terrain3D) is supported, but both must match
   the engine binary: pin the add-on version in the repository like godot-cpp (§9), and
   add it to the CI smoke test of risk 7.
4. **Headless and tests.** The node logs an error without a camera
   (`set_camera()` / clipmap target) but data import and queries work headless, which
   is what the importer needs.
5. **Roads.** Terrain3D knows nothing about roads: heights must still be flattened and
   cross-fall-corrected under road corridors by the importer before the regions are
   written, and bridges and tunnels are meshes outside the terrain (holes via the
   control map where a tunnel mouth needs one).
6. **Renderer.** The add-on documents Forward+, Mobile and Compatibility as supported;
   the Low tier's Mobile renderer must be checked on Intel (§1.2).

---

## 7. Living world **[P3]**

### 7.1 Traffic

| Aspect | Design |
|---|---|
| Representation | Agents follow the lane graph (§6.4) as a position along a lane spline plus a speed. No navmesh, no per-vehicle path-finding at runtime beyond a route of lane ids |
| Rules | Left-hand traffic, speed limit per lane, car-following (intelligent-driver style gap control), signal phases, give-way at unsignalled junctions, roundabouts give way to the right |
| Lane changes | Only on multi-lane segments, with a gap check; used for overtaking slow agents and pre-selecting turn lanes |
| Sirens | Agents within 80 m ahead of an active police unit move left and slow; at junctions they hold their stop line |
| Reaction to the player | Brake for a bike in their lane, horn, and a "near miss" event for scoring |
| Physics tiers | **Far:** kinematic, snapped to the lane spline, MultiMesh rendered. **Mid:** kinematic `AnimatableBody3D` with a box collider so the bike can hit them. **Near (≤ 60 m and on a collision course, at most 8):** promoted to a Jolt `RigidBody3D` (or `VehicleBody3D` if it proves stable) so impacts look right; demoted again once at rest or left behind |
| Pooling | Fixed pool sized to the tier's vehicle count; agents despawn behind the player and respawn ahead on lanes outside the view frustum |
| Parked cars | Static MultiMesh from the importer; not agents |

| AI LOD | Distance | Tick rate | Count (Medium) |
|---|---|---:|---:|
| Near | < 80 m | 30 Hz | ≤ 16 |
| Mid | 80–250 m | 10 Hz | ≤ 24 |
| Far | 250–450 m | 2 Hz | ≤ 20 |
| **Total moving vehicles** | | | **60** |

### 7.2 Pedestrians

| Aspect | Design |
|---|---|
| State machine | `Walk` (footpath graph) → `Wait` (crossing signal) → `Cross` → `Idle` (bench, bus stop, beach) → `Flee`/`Dodge` (bike or siren close) → `Stumble` (clipped by the bike) |
| Navigation | Footpath graph generated beside the lane graph; no navmesh |
| Rendering LOD | ≤ 30 m: skinned mesh with a reduced skeleton (≤ 24 bones), at most 24 visible. 30–120 m: `MultiMesh` crowd with **vertex-animation textures** (walk, idle, run baked into a texture, sampled in the vertex shader). Beyond 120 m: culled |
| Collision | Capsule on a dedicated layer, near tier only. A hit ends the combo, raises heat, and plays a stumble; no gore |
| Pooling | Pool of 80 (Medium); density comes from the zone (CBD and Bondi promenade high, bush zero) and time of day |

### 7.3 Police pursuit and heat

| Heat | Trigger to reach it | Units | Tactics |
|---:|---|---|---|
| 1 | Seen by a unit while speeding, stunting on a public road, running a red light, or riding an unregistered bike past a patrol | One patrol car | Follows with lights and siren, orders a stop. Easy to lose in a laneway |
| 2 | Ignoring heat 1 for 20 s, a near miss, property damage | Two patrol cars | Parallel pursuit on adjacent streets, attempts to box in at junctions |
| 3 | 60 s at heat 2, hitting a vehicle or pedestrian | Highway patrol cars plus a trail-bike unit | The trail bike follows off-road and through parks; cars cover exits |
| 4 | 90 s at heat 3, escaping a box-in | Adds a helicopter and rolling roadblocks | Searchlight tracking keeps line of sight from above; roadblocks on predicted routes |
| 5 | 120 s at heat 4 | Low-hover helicopter, more trail bikes, full containment | Rotor wash destabilises (a gentle force and the dust ring of §8.6); containment ring closes on the last-seen position |

| Mechanic | Design |
|---|---|
| Line of sight | Each unit ray-tests to the player at 5 Hz; the helicopter tests from altitude. Sight is blocked by buildings, tunnels, dense bush canopy |
| Search / cooldown | When no unit has had sight for 8 s the pursuit becomes a search around the last-seen position. Heat drops one level per 20–40 s of search without re-acquisition |
| Escape | Heat reaches 0, or the player enters a **safehouse** (garage door volumes placed by the importer metadata, a few per zone) while unseen |
| Busted | Speed below 5 km/h within 6 m of a ground unit for 2 s, or a crash within 10 m of one |
| Rewards | Escape bonus and pursuit hold as in §3.10 |
| Presentation | Original liveries and unit designs "in the style of" Australian highway-patrol vehicles: Battenburg-style chequers and retro-reflective panels, no real crests, mottos or insignia (§8.3) |
| Venues | Race circuit, MX track and pump track are heat-free zones; entering one while pursued is not allowed (gates closed) |

### 7.4 Pursuit AI

Police units are traffic agents with extra behaviours: they may leave the lane graph for
short distances (footpaths, parks) using local steering, they share a blackboard
(last-seen position, predicted route along the lane graph), and roadblock placement is a
shortest-path query ahead of the player on the lane graph, run in the worker pool.

### 7.5 CPU budgets (TARGET, per frame at 60 FPS)

| System | Main thread | Worker pool | Notes |
|---|---:|---:|---|
| Traffic decisions | 0.2 ms | 0.6 ms | Batched per AI LOD, results applied next frame |
| Traffic movement + promoted rigid bodies | 0.5 ms | — | |
| Pedestrians | 0.3 ms | 0.3 ms | VAT crowd costs nothing on the CPU beyond transforms |
| Police, heat, line of sight | 0.3 ms | 0.3 ms | ≤ 40 ray tests per second |
| Spawning / pooling | 0.2 ms | — | |
| **Total** | **1.5 ms** | **1.2 ms** | Matches the AI line in §1.3 |

---

## 8. Art direction, PBR pipeline and physics-driven VFX

**Status:** the pipeline rules (§8.1) apply to any asset from Phase 1 on. The Phase 1
testbed implements a subset of the effects in `game/` (see the status column in §8.6);
the world-dependent ones arrive with Phase 3.

**Art direction in one paragraph.** Sun-bleached, high-contrast Australian daylight;
weathered infrastructure rather than showroom surfaces; the bike is the hero object and
gets the texel density; the world is readable at speed: road surface types must be
distinguishable at a glance because they change the physics (§3.5). Night and rain exist
to make emissives, reflections and spray do the work.

### 8.1 Texture pipeline

| Rule | Value |
|---|---|
| Maps per material | Albedo (sRGB, alpha only where needed), normal, **ORM** |
| ORM packing | **R = ambient occlusion, G = roughness, B = metallic**, linear. In `StandardMaterial3D`/`ORMMaterial3D` the three texture channels are set to R, G, B of the same file |
| Compression | Import as **VRAM Compressed** with **High Quality** enabled, which selects **BPTC (BC7)** on desktop. Normal maps import as RGTC (two-channel). Both cost 1 byte per texel |
| Mipmaps | Always generated for 3D textures (required for cache behaviour on an iGPU, not just for aliasing) |
| Resolution | **2048²** hero e-bike parts and primary roads; **1024²** terrain blend layers, traffic, buildings, props; **512²** particle flipbooks (4×4 or 8×8 frames) |
| Anisotropic filtering | 4× on roads and terrain, off elsewhere (`rendering/textures/default_filters/anisotropic_filtering_level`) |
| Terrain and facades | `Texture2DArray` layers, so a chunk's terrain or a street of buildings is one material |
| Authoring check | `scripts/assets/pack_orm.py` enforces channel packing, power-of-two square sizes and OpenGL normals when sets are built; `flipbook_tool.py validate` checks particle sheets; `fetch_models.py check` checks triangle budgets and licences. Wiring them into CI is still to do |
| Import settings | Written by the Phase 0 scripts as `.import` sidecars next to each file, so no editor clicks and no import plugin are needed. Verified on 4.8: albedo / ORM → `BPTC_RGBA`, normal → `RGTC_RG`, HDR panoramas → `BPTC_RGBFU` (BC6H), all with mipmaps |

Memory per texture with full mip chain (×1.33): 2048² = 5.3 MiB, 1024² = 1.33 MiB,
512² = 0.33 MiB. A three-map set is therefore **16 MiB at 2048²** and **4 MiB at 1024²**.

**Streaming.** Godot loads a texture's whole mip chain; there is no built-in partial mip
streaming to lean on (**VERIFY** for 4.8). The budget below therefore assumes everything
in the shared library is resident, and per-zone material sets (CBD facades, bush
vegetation) are loaded and released with the zone rather than with individual chunks.

### 8.2 Texture memory budget (TARGET, shared memory)

| Group | Sets × size | MiB |
|---|---|---:|
| Player bike (frame, fork, swingarm, wheels, motor/battery, plastics) | 6 × 2048² | 96 |
| Rider (body, gear) | 2 × 2048² | 32 |
| Primary road surfaces | 8 × 2048² | 128 |
| Terrain blend layers | 8 × 1024² (arrays) | 32 |
| Traffic vehicles | 12 × 1024² | 48 |
| Police units, helicopter | 4 × 1024² | 16 |
| Building facades (current zone) | 24 × 1024² (arrays) | 96 |
| Props, street furniture, vegetation | 24 × 1024² | 96 |
| Pedestrians (atlased) | 8 × 1024² | 32 |
| Particle flipbooks, decals, masks | 24 × 512² | 8 |
| Lightmaps and probes (ring 0 + ring 1) | | 45 |
| Sky, UI, fonts | | 40 |
| **Resident total** | | **≈ 670** |
| Zone-swap overlap and garage previews | | 200 |
| **Peak** | | **≈ 870 of the 1,024 budget** |

### 8.3 Material library

Phase 0 fetches a first, real version of every row below as CC0 scans (19 slots, listed
with their source ids in `docs/ASSETS.md` §2 and `scripts/assets/texture_manifest.json`),
each with a ready `ORMMaterial3D`. The descriptions here remain the art target; the
fetched sets are the starting point an artist replaces or grades.

**Sydney surfaces** (seamless, tileable; each one maps to a physics surface so that what
the player sees is what the tyre feels):

| Material | Size | `ebike::Surface` | Notes |
|---|---|---|---|
| Weathered Australian asphalt | 2048² | `DryAsphalt` / `WetAsphalt` | Coarse aggregate, patch repairs, cracks. Albedo alpha holds a **puddle mask**: with global wetness, roughness drops towards 0.05 and the normal flattens inside the mask |
| Painted road markings | 1024² | `PaintMetal` | Thermoplastic paint with glass-bead sparkle; worn edges |
| Metal storm grates, manhole covers, tram steel | 1024² | `PaintMetal` | Polished wear tracks; high metallic, low roughness when wet |
| Smooth pump-track tarmac | 2048² | `PumpTarmac` | Fine aggregate, tyre-polished racing lines on berms |
| Rutted NSW red-brown clay (MX dirt) | 2048² | `Hardpack`, ruts `Mud` | Vertex colour drives the wet/dry and rut blend; also tints the roost |
| Hawkesbury sandstone | 2048² | `PumpTarmac` for now (**OPEN**) | Banded ochre and cream, honeycomb weathering; cliffs, kerbs, cuttings |
| Eucalyptus fire-trail gravel | 2048² | `Gravel` | Ironstone gravel with leaf and bark litter overlay |
| Bondi coastal sand | 1024² | `Sand` | Pale gold; wet-sand band near the waterline with lower roughness |
| Grass, verge | 1024² | `Grass` | |
| Timber ramps, boardwalk | 1024² | `Wood` | |

**E-bike and world materials:**

| Material | Notes |
|---|---|
| CNC anodised aluminium, **tintable** | Neutral grey albedo with machining marks in normal and roughness; the colour comes from a per-instance tint (instance uniform) so one material serves every anodised part and every colour upgrade |
| 3K twill and forged carbon fibre | Twill uses an anisotropy-like normal weave under clear coat; forged carbon uses a chip-flake albedo. Clear coat on the hero bike only |
| MX knobby and street slick rubber | Shared rubber base; tread from normal and height; wear and dirt through the mud shader (§8.4) |
| Weathered DIY conversion hardware | Rattle-can steel (overspray, runs, chips to bare metal), cast hub-motor casing (sand-cast texture, heat discolouration), zip ties and heat-shrink (small atlas), taped battery bag |
| MX plastics and custom graphics kits | For the apex class and upward: semi-gloss plastic base plus a graphics-kit decal layer (a second UV set and a 2048² atlas per kit), so kits are swappable upgrades. Original designs only |
| Retro-reflective police liveries | Battenburg-style chequer panels with a **retro-reflective term**: emission proportional to how closely the view direction aligns with the light direction, so panels flare in the player's headlight and in lightbar strobes. Original liveries "in the style of", never copies of real crests, text or insignia |
| Glass, lights, lenses | One shared transparent material; emissive lenses for lightbars and tail lights |

### 8.4 Dynamic dirt and mud accumulation (zero particle cost)

Dirt on the bike and rider is a shader effect driven by a few floats. It adds no draw
calls, no particles and no extra textures beyond one small shared noise map.

**Mask construction** (shared `.gdshaderinc`, included by the bike and rider shaders):

```
exposure   = vertex COLOR.r                    artist-painted: 1 near wheels, fork lowers,
                                               swingarm, belly, boots; 0 on tank top, helmet
height     = 1 − smoothstep(h_lo, h_hi, rest_pos.y)      lower parts collect first
facing     = saturate(dot(rest_normal, spray_dir) · 0.5 + 0.5)   faces the wheel's spray
noise      = tri-planar sample of dirt_noise (512², R8, tileable) in REST-POSE object space
coverage   = exposure · height · facing
mud_mask   = smoothstep(1 − mud_amount − soft, 1 − mud_amount, noise · coverage)
dust_mask  = smoothstep(1 − dust_amount − soft, 1 − dust_amount, noise.g-offset · coverage)
```

Tri-planar projection in rest-pose object space means the pattern sticks to the surface
and needs no UV work. For the skinned rider the rest position and normal are baked into
a custom vertex channel so the pattern does not swim when the skeleton moves
(**VERIFY** whether `VERTEX` in Godot's `vertex()` is pre- or post-skinning in 4.8; the
baked channel is correct either way).

**Uniforms**

| Uniform | Kind | Range | Meaning |
|---|---|---|---|
| `mud_amount` | instance | 0–1 | Wet mud coverage for this mesh zone |
| `dust_amount` | instance | 0–1 | Dry dust film |
| `wetness` | instance | 0–1 | Darkens albedo, lowers roughness; makes mud glossy |
| `dirt_tint` | instance (colour) | — | Taken from the terrain colour where it was picked up (red clay vs grey gravel vs sand) |
| `h_lo`, `h_hi` | material | metres | Height band of accumulation in bike space |
| `spray_dir` | material | unit vector | Per zone: forward-down for the front wheel zone, rear-up for the rear |
| `dirt_noise` | material (texture) | — | Shared 512² noise |
| `world_wetness` | global | 0–1 | Rain state; also used by the asphalt puddle mask |

Per-instance uniforms (`instance uniform`, set with `set_instance_shader_parameter`)
keep one material shared by the player bike, AI riders and police trail bikes; the number
of instance uniforms per shader is limited, so the set above is deliberately small.

**Shading result:** `ALBEDO = mix(base, dirt_tint, mask)`, `ROUGHNESS → 0.9` dry or
`0.35` wet, `METALLIC → 0`, normal flattened towards the geometric normal under thick
mud, and tread detail filled in on tyres.

**Accumulation state** lives in a small script on the bike (10 Hz is plenty), one triple
of values for each of three zones: front (fork lowers, front wheel, down-tube), rear
(swingarm, shock, rear wheel, seat tail) and rider (boots, shins, back).

| Process | Condition (telemetry) | Rate |
|---|---|---|
| Mud build-up | Wheel `grounded` on `Mud`, or `Hardpack`/`Grass` while `world_wetness` > 0.3 | ∝ `roost(surface)` × `sinkage` factor × speed factor × (1 + 2·\|`slip_ratio`\|); full coverage in ~20 s of hard riding |
| Dust build-up | Grounded on dry `Hardpack`, `Gravel`, `Sand` | Slower; saturates at a film (0.6) |
| Zone routing | Front wheel feeds the front zone; rear wheel feeds the rear zone and, with slip, the rider's back | |
| Rinse | `world_wetness` > 0.5 (rain), riding `WetAsphalt` above 15 km/h, or crossing a puddle/water volume | Dust first, then mud; a full rinse takes ~10 s in a puddle run, ~60 s in rain |
| Drying | Time since last wet contact | `wetness` decays over ~60 s; mud converts to dust-coloured dry mud |
| Reset | Garage wash | Instant |

### 8.5 Particle system rules and the budget arbiter

**Hard rules** (all `GPUParticles3D`; no CPU particles):

| Rule | Value |
|---|---|
| Global live-particle cap | **1,500 (Low) / 2,400 (Medium) / 3,000 (High)** |
| Culling | Every emitter has a hand-set `visibility_aabb` sized to its real extent, so off-screen and distant emitters cost nothing; emitters beyond 120 m (40 m for small effects) are not started at all |
| Overdraw | Debris (clods, chips, sand grains, sparks, leaves) is **alpha-clipped** (alpha scissor), depth-writing, opaque-pass geometry. Soft alpha-blended sprites are reserved for dust, smoke, mist and steam, capped at ~25 % of the budget, and never larger than 1.5 m on screen-near emitters |
| Flipbooks | 512² sheets, 4×4 or 8×8 frames, with particle animation on the billboard material |
| Pooling | Emitters are created once per bike/vehicle and toggled; one-shot bursts come from a small pool (8) of pre-warmed emitters. Nothing is instantiated during play |
| Intensity control | Through `amount_ratio` and process-material parameters, **not** by changing `amount` (which restarts the system) |
| Collision | One camera-following `GPUParticlesCollisionHeightField3D` for effects that bounce (sparks, gravel chips). **VERIFY** its cost on the 680M; fallback is a ground-plane kill height |
| Lights | At most 3 VFX point/spot lights live at once (spark light, nearest lightbar, searchlight), all unshadowed on Low/Medium |

**Budget shares** (Medium cap 2,400; a share is a ceiling, not a reservation):

| Effect | Layers | Max particles |
|---|---|---:|
| Dirt roost | Clods 160 (clip) + dust plume 96 (blend) | 256 |
| Wet rooster-tail and mist | 2 spray cones × 120 (clip droplets) + mist 64 (blend) | 304 |
| Burnout smoke | Smoke 96 (blend) | 96 |
| Gravel kick-up | Chips 128 (clip, colliding) | 128 |
| Sand spray | Fan 192 (clip grains + thin blend sheet) | 192 |
| Scrape sparks | Streaks 192 (clip, additive-look emissive) | 192 |
| Landing / scrub burst | Ring 160 (one-shot) | 160 |
| Powertrain smoke wisps | 32 (blend) | 32 |
| Brake steam | 48 (one-shot, blend) | 48 |
| Rotor-wash ring | Dust and leaves 200 | 200 |
| Other riders, traffic and police tyre effects | Shared pool | 400 |
| Ambient (leaves, insects, sea spray) | | 250 |
| **Sum of ceilings** | | **2,258** |

Rain is a scrolling-streak shader on camera-attached geometry, not particles.

**Arbiter.** A `VfxBudget` autoload owns the cap. Every emitter registers
`{priority, max_amount, lifetime}` and each frame reports a requested intensity 0–1. The
arbiter estimates live particles as Σ `max_amount × granted_ratio`, and when the request
exceeds the cap it scales `amount_ratio` down class by class, lowest priority first:

| Priority | Class | Yields |
|---:|---|---|
| 4 | Ambient particles | First: faded to zero |
| 3 | Other vehicles' tyre effects, rotor-wash leaves | Second: nearest-first allocation, the rest off |
| 2 | Player secondary layers: dust plumes, mist trail, smoke wisps, brake steam | Third: scaled down to 30 % |
| 1 | Player primary feedback: roost clods, spray cones, sand fan, gravel chips, burnout smoke | Fourth: scaled down to 50 % |
| 0 | Sparks, landing burst (short, gameplay-critical) | Never scaled; they are small and brief |

Decals, lights and shader-only effects (dirt, haze, lightbars, rotor glow, searchlight
cone) are outside the particle cap and have their own fixed limits. The arbiter also
steps quality down by one notch (soft-particle share first) if measured GPU time for the
transparent pass exceeds its 2.5 ms budget for more than a second.

### 8.6 Effect specifications

Thresholds are the design values from the brief; all of them are exported tuning
parameters. "Wheel speed" is `spin × radius` (radius from the spec). The status column
says what the Phase 1 testbed aims to include.

#### Surface-reactive tyre effects

| Effect | Trigger | Layers and behaviour | Scaling | Status |
|---|---|---|---|---|
| **High-torque dirt roost** | `rear_slip_ratio` > 0.15 and `rear_grounded` on `Hardpack`, `Mud` (also `Grass`, lighter) | (1) Alpha-clipped clay/mud clods with gravity, launched along the tyre tangent at the contact point with velocity ∝ slip speed. (2) Soft 4×4 dust flipbook plume, tinted by the terrain vertex colour sampled at the contact (the same colour feeds `dirt_tint`) | intensity = clamp((slip − 0.15) / 0.35) × `roost(surface)` × clamp(`wheel_torque` / 1,200 N·m). A 1 kW hub bike (~70 N·m) gets a light dust puff only (clods are gated at intensity > 0.25); the 60 kW class throws a full arc | P1 |
| **Wet rooster-tail and mist** | Wheel speed > 15 km/h (4.2 m/s) with that wheel grounded on `WetAsphalt` | Translucent droplet spray cone behind **each** tyre (alpha-clipped droplets with a little additive sheen), plus a low lingering mist trail (blend, 2 s life). **Lens droplets:** a screen-space overlay with up to 12 refracting droplets, enabled only while the camera is inside the spray cone of a vehicle ahead (traffic or police) within 15 m | Cone length and count ∝ wheel speed; mist only above 40 km/h | Spray P1, lens P3 |
| **Asphalt burnout smoke and skid marks** | \|`slip_ratio`\| > 0.25 **or** lateral drift > 12° (0.21 rad; `drift_angle`, or the wheel's `slip_angle`) on `DryAsphalt` / `PumpTarmac`, wheel grounded | Curling rubber smoke (blend flipbook, turbulence, rises and drifts with wind) from the contact patch; **skid marks** as projected `Decal` nodes from a **pooled ring buffer of 256**: a new segment every 0.5–1.5 m of travel (longer at speed), opacity ∝ `grip_usage`, oldest overwritten | Smoke ∝ slip power (slip speed × `load`); a locked front wheel (`front_locked`) marks without smoke | P1 |
| **Gravel kick-up** | Grounded on `Gravel` with slip > 0.10 or speed > 20 km/h | Alpha-clipped stone chips with rigid collision and bounce against the particle height field; short life | ∝ slip and speed | P1 |
| **Bondi sand spray** | Grounded on `Sand` with slip > 0.10 or `sinkage` > 2 cm | Wide, fluid golden fan: many small clipped grains in a broad arc plus one thin blended sheet for the "curtain" | ∝ `wheel_torque` and `sinkage` | P3 (needs the surface in a level) |

Skid decals on Forward+ count against the clustered-element limit
(`rendering/limits/cluster_builder/max_clustered_elements`, **VERIFY** whether decals
share the limit with lights); they use distance fade and are culled beyond 60 m. The Low
tier (Mobile renderer) uses a ribbon mesh with the same ring-buffer logic.

#### Stunt and mechanical effects

| Effect | Trigger | Layers and behaviour | Status |
|---|---|---|---|
| **Wheelie scrape sparks** | `tail_contact` on `DryAsphalt`, `WetAsphalt` or `PumpTarmac` (concrete) with `tail_scrape_speed` > 2.8 m/s (10 km/h) | High-velocity HDR orange → yellow → white streaks, velocity-stretched (aligned to velocity, length ∝ speed), with gravity and ground bounce; emission energy well above the glow threshold. **One** lightweight unshadowed point light at the tail (range 3 m), energy flickering with scrape speed. Count ∝ scrape speed | P1 |
| **Hard landing and scrub impact burst** | Touchdown (`airborne` → grounded) with a `susp_velocity` spike above 1.5 m/s, or `landing_impact` above 2 m/s | One-shot radial ring of dust and debris, outward along the ground plane, tinted by surface. Radius and count ∝ impact. A clean scrub landing (low impact for the air time) gets a tight, fast ring; a flat landing or `bottomed` gets a big, slow, heavy one, so the effect grades the landing | P1 |
| **Electric powertrain thermal** | `motor_temp_norm` > 0.90 | Stage 1: heat-haze distortion quad over the motor/controller (screen-texture refraction, no particles). Stage 2, if the rider keeps pushing (`thermal_derate` < 0.5 or `motor_temp_norm` > 0.97): thin grey-blue electrical smoke wisps. Most visible on overloaded DIY hub bikes | P1 (wisps), haze P2 |
| **Brake rotor heat and steam** | `rotor_temp` above ~400 °C under sustained braking | Rotor material emission ramps orange-red with temperature (shader parameter, no particles). Steam puff one-shots when a wheel with a hot rotor (> 250 °C) meets `WetAsphalt` or a puddle volume | Glow P1, steam P3 |

Heat haze and lens droplets read the screen texture, which makes the engine copy the
colour buffer. They are spawned only while their trigger holds and are disabled on Low.

#### Police pursuit and atmosphere **[P3]**

| Effect | Design |
|---|---|
| **LED lightbar bloom** | Alternating red/blue emissive segments with HDR energy above the glow threshold, driven by a strobe pattern in the shader (no script per frame). Glow does the bloom. **Reflections:** one unshadowed omni light per unit for the 4 nearest units, alternating colour in sync, so wet asphalt (low roughness, puddle mask) and nearby walls pick up real specular; units beyond that use a cheap emissive ground decal instead of a light |
| **Helicopter searchlight (heat 4–5)** | A cone mesh with an unshaded additive shader: fresnel edge falloff, depth fade where it meets geometry, scrolling noise for "volumetric-style" dust. No volumetric fog. One spot light (shadowed on High only) does the actual lighting and tracks the player with a lag |
| **Rotor wash** | When the helicopter hovers below ~25 m: a ground-level swirling ring of dust and leaves around the bike (particles with orbital velocity, tinted by surface), plus the small lateral force from §7.3 |

### 8.7 Telemetry → VFX mapping summary

| Telemetry key (GDScript Dictionary) | Drives |
|---|---|
| `rear_slip_ratio`, `front_slip_ratio` | Roost, burnout smoke, skid opacity, gravel/sand intensity, mud accumulation rate |
| `rear_surface`, `front_surface` | Which emitter set is live; tints; dirt vs dust; wet effects |
| `rear_spin`, `front_spin` (× wheel radius) | Wet spray trigger and cone length |
| `wheel_torque` | Roost and sand scaling by bike tier |
| `rear_load`, `front_load` | Smoke quantity (slip power) |
| `rear_grip_usage`, `front_locked`, `rear_locked` | Skid-mark opacity, lock-up marks |
| `drift_angle`, `rear_slip_angle` | Lateral-slide smoke and marks (> 12°) |
| `front_/rear_susp_velocity`, `front_/rear_bottomed`, `landing_impact`, `airborne`, `air_time` | Landing burst size and character |
| `front_/rear_sinkage` | Sand fan width, mud accumulation |
| `tail_contact`, `tail_scrape_speed`, `tail_surface` | Sparks and spark light |
| `motor_temp_norm`, `thermal_derate`, `ctrl_temp` | Heat haze, smoke wisps |
| `front_/rear_rotor_temp` | Rotor emission, steam |
| `front_/rear_contact_point`, `front_/rear_contact_normal` | Emitter placement and orientation, decal projection |
| `speed`, `forward_speed` | Global scaling, mist, culling of low-speed noise |
| `crashed`, `crash_reason` | Stops tyre effects, triggers the crash dust burst |

---

## 9. Build, packaging and tooling

### 9.1 Dependencies (official repositories)

`scripts/install-deps-sudo.sh` is the single root installer and the only place where
package names are listed in code; this table mirrors it. `scripts/setup-arch.sh` installs
nothing by itself: it calls the installer (`--install`), then checks commands, Python
modules, the Vulkan device, the audio server and the udev rule as the normal user, and
can create the no-root Python venv (`--venv`).

| Group | Packages |
|---|---|
| Build | `base-devel` `git` `cmake` `ninja` `python` `clang` |
| Engine | `godot` (4.8; a pinned binary may also live in `tools/`) |
| Input, audio | `sdl3` `pipewire` `pipewire-pulse` `wireplumber` `steam-devices` |
| Graphics | `mesa` `vulkan-radeon` `vulkan-tools` (Intel machines additionally need `vulkan-intel`: not in the installer yet, §1.2) |
| Dev tools | `github-cli` `shellcheck` `perf` `mangohud` |
| Asset and map pipeline **[P0]** | `gdal` `python-gdal` `python-osmium` `python-shapely` `python-pyproj` `python-numpy` `python-pillow` `python-requests` `python-pip` `unzip` `curl` `openexr` |
| Art tools **[P0]** | `blender` (LOD / decimation batch script) `krita` `gimp` (liveries, graphics kits, texture touch-up) `qgis` (inspecting DEM and OSM layers) |

Checked with `pacman -Si` on the target (2026-12-23):

| Wanted | In the repositories? | What is used instead |
|---|---|---|
| `blender` `krita` `gimp` `qgis` `python-pip` `gdal` `python-gdal` `python-osmium` `python-numpy` `python-pillow` `python-shapely` `python-pyproj` `python-scipy` | yes | — |
| `osmium-tool` | no (AUR) | `python-osmium` reads `.osm.pbf`; the default OSM path (Overpass JSON) needs no OSM library at all |
| `python-rasterio` | no (AUR) | GDAL's Python binding (`python-gdal`); rasterio is only the venv fallback |
| Material Maker | no (AUR / Flatpak / itch.io) | optional authoring tool; `scripts/assets/gen_liveries.py` covers the starter textures |

`python-pip` is installed for convenience only: system Python on Arch is externally
managed, so pip packages go into the project venv (`.venv/`, git-ignored), never into the
system site-packages.

### 9.2 Build

```
scripts/build.sh                     # preferred: both library variants + tests

# equivalent by hand
cmake -S native -B build/template_debug   -DGODOTCPP_TARGET=template_debug   -DCMAKE_BUILD_TYPE=RelWithDebInfo
cmake -S native -B build/template_release -DGODOTCPP_TARGET=template_release -DCMAKE_BUILD_TYPE=Release
cmake --build build/template_debug -j && cmake --build build/template_release -j
ctest --test-dir build/template_debug --output-on-failure

# core + tests only, no Godot, no network (what CI's first job runs)
cmake -S native -B build/core -DEBIKE_BUILD_GDEXTENSION=OFF && cmake --build build/core -j && ctest --test-dir build/core
```

| Fact | Value |
|---|---|
| Generators | Unix Makefiles (default) or Ninja (`-G Ninja`) |
| Outputs | `game/bin/libebike.linux.template_{debug,release}.x86_64.so`, loaded through the project's `.gdextension` file |
| godot-cpp | `FetchContent`, pinned by `EBIKE_GODOTCPP_REF` (10.0.1-stable), API level by `EBIKE_GODOT_API_VERSION` (4.8) |
| Options | `EBIKE_BUILD_GDEXTENSION`, `EBIKE_BUILD_TESTS` |
| Editor | The editor loads the `template_debug` library; exported games load `template_release` |

### 9.3 Export presets (plan)

| Preset | Target | Notes |
|---|---|---|
| `linux-release` | Linux x86_64, Forward+ | `template_release` library; PCK embedded or beside the binary |
| `linux-debug` | Linux x86_64 with debug symbols | For perf captures on the target |
| Low-tier launcher | Same build | A wrapper script passing `--rendering-method mobile` |

Export templates for 4.8 are not packaged in the official repositories; they are
downloaded once through the editor or from the Godot release page and cached in
`~/.local/share/godot/export_templates/`. Headless export:
`godot --headless --path game --export-release linux-release ../dist/ebike-sim.x86_64`.

### 9.4 PKGBUILD sketch

```bash
# Sketch only: not tested, sums and source URL to be filled in at release time.
pkgname=ebike-sim
pkgver=0.1.0
pkgrel=1
pkgdesc="Physics-driven e-bike simulator"
arch=('x86_64')
license=('custom')
depends=('sdl3' 'vulkan-icd-loader' 'pipewire-pulse' 'libglvnd')
makedepends=('cmake' 'ninja' 'git' 'godot')
optdepends=('mangohud: performance overlay')
source=("$pkgname-$pkgver.tar.gz::<release tarball URL>")
sha256sums=('SKIP')

build() {
  cd "$pkgname-$pkgver"
  cmake -S native -B build/template_release -G Ninja \
        -DCMAKE_BUILD_TYPE=Release -DGODOTCPP_TARGET=template_release -DEBIKE_BUILD_TESTS=OFF
  cmake --build build/template_release
  godot --headless --path game --export-release linux-release "$srcdir/ebike-sim.x86_64"
}

package() {
  cd "$pkgname-$pkgver"
  install -Dm755 "$srcdir/ebike-sim.x86_64" "$pkgdir/usr/lib/$pkgname/ebike-sim.x86_64"
  install -Dm644 "$srcdir/ebike-sim.pck"    "$pkgdir/usr/lib/$pkgname/ebike-sim.pck"
  install -Dm755 game/bin/libebike.linux.template_release.x86_64.so -t "$pkgdir/usr/lib/$pkgname/"
  install -Dm644 native/feedback/udev/70-ebike-dualsense.rules -t "$pkgdir/usr/lib/udev/rules.d/"
  install -Dm644 docs/ATTRIBUTION.md "$pkgdir/usr/share/licenses/$pkgname/ATTRIBUTION.md"
  # plus a /usr/bin/ebike-sim launcher script and a .desktop file
}
```

Caveats: `FetchContent` needs network access during `build()`, which clean-chroot builds
forbid, so a real package vendors godot-cpp as a second `source` entry and points
`FETCHCONTENT_SOURCE_DIR_GODOT-CPP` at it. The export step needs the export templates
present for the build user.

### 9.5 Continuous integration (idea)

| Job | Runs | Fails when |
|---|---|---|
| `core` | Configure with `-DEBIKE_BUILD_GDEXTENSION=OFF`, build, `ctest` | Any handling test regresses: straight-line stability, steady-state cornering, braking distances per surface, wheelie balance point, jump landing, determinism (two runs, bit-identical telemetry hash) |
| `core-bench` | Micro-benchmark of `advance()` | Core cost per tick rises more than 20 % over the stored baseline |
| `extension` | Full build with godot-cpp (cached) | Compile or link errors; `--no-undefined` catches missing symbols |
| `smoke` | `godot --headless --path game --quit-after 600` on the testbed with a scripted input | The extension fails to load, script errors appear in the log, or the bike's end state leaves its expected envelope |
| `lint` | `bash -n` and `shellcheck` on `scripts/`, texture import checker | Any finding |

A headless Godot run has no GPU, so rendering budgets are checked on the target machine
by a benchmark scene and a script that reads the monitors of §1.11, not in CI.

---

### 9.6 Phase 0: setup and asset retrieval **[P0]**

Phase 0 makes the project reproducible from a clean clone without committing any
third-party binary: one root command installs the tools, one user command fetches or
generates every asset category into `game/assets/` (`res://assets`). Full description,
commands, licences, the manual-download checklist and measured sizes are in
`docs/ASSETS.md`; this section records the design decisions.

```
sudo scripts/install-deps-sudo.sh ──► tools (Godot, GDAL, pyosmium, Blender ...)
scripts/assets/fetch_all.sh ──┬─► fetch_textures.py ─► pack_orm.py ─► textures/<slot>/{albedo,normal,orm}.png + .tres
   manifests (*.json) ────────┼─► fetch_hdris.py ───────────────────► hdri/*.exr + <state>_env.tres
                              ├─► fetch_vfx.py ─► flipbook_tool.py ─► vfx/*.png + vfx_texture_set.tres, addons/kenney_particle_pack
                              ├─► build_map_data.py ────────────────► map_data/{heightmaps,surface,chunks}
                              ├─► fetch_models.py (checklist + ledger check; models are manual)
                              └─► gen_attribution.py ───────────────► docs/ATTRIBUTION.md
godot --headless --path game --import ─► BC7 / BC5 / BC6H textures in .godot/imported
```

| Decision | Reason |
|---|---|
| Assets are fetched, not committed | Keeps the repository small and keeps licence provenance explicit; `.gitignore` excludes `game/assets/**` and `assets_cache/` |
| Declarative manifests are the ledger | One JSON per category names source, asset id, author and licence; `ATTRIBUTION.md` is generated from them and a unit test fails when it is stale |
| Raw downloads and engine-ready files are separate trees | `assets_cache/` holds zips, source JPGs, DEM tiles and Overpass responses; only packed output enters the Godot project, so the editor never imports source files twice |
| Import settings are `.import` sidecars written by the scripts | No import plugin, no manual clicks; verified to produce BC7 / BC5 / BC6H with mipmaps on 4.8 |
| OpenGL normals only | Godot's convention; DirectX normals are never downloaded (Poly Haven) or extracted (ambientCG) and the packer refuses them |
| System Python first, venv second | Every module the pipeline needs is an official package except rasterio, which GDAL replaces; a venv works without root and yields identical output |
| Map output is neutral (PNG16 / `.r16` / JSON) | It feeds Terrain3D (§6.10) and would equally feed the mesh route of §6.4; the Phase 3 importer bakes it into binary chunk resources |
| A low-resolution elevation fallback is automatic, LiDAR is manual | The ELVIS portal cannot be scripted (orders are e-mailed); Copernicus GLO-30 lets the pipeline run end to end today and every output is labelled `low_res_fallback` |
| Models and animations are checklist-only | Sketchfab needs a user token and per-model licence review, Mixamo an Adobe ID, Kenney and Quaternius have no stable download URLs; the ledger checker enforces licences and triangle budgets on whatever is added |

Places where the Phase 0 brief could not be followed literally, and what was done:

| Brief | Finding | Action |
|---|---|---|
| Kenney Particle Pack = AssetLib asset 678 | 678 is the "Third Person Shooter (TPS) Demo"; the pack is asset 784 | Fetch 784, and refuse to install if the API answer is not the CC0 Kenney pack |
| Smoke flipbooks from Unity's VisualEffectGraph-Samples | Unity Companion License: Unity-only | Not fetched; procedural flipbooks plus verified CC0 sheets instead |
| ELVIS 1–2 m LiDAR, automated | Interactive portal, links by e-mail | Checklist + automatic ingestion of dropped GeoTIFFs + 30 m fallback |
| Geofabrik Australia extract | About 1 GB; fine for a full build, wasteful for iteration | Supported behind `--osm-source geofabrik --yes`; default is Overpass for the requested bounding box |
| "Coastal" and "urban night" HDRIs | Location panoramas carry a foreign horizon into the Sydney skyline | Pure-sky HDRIs for all four states |
| Mixamo animations in `res://assets/models` | Adobe-account download; raw files must not be redistributed | Local-only `_private/` folder, flagged non-redistributable in the ledger |
| `osmium-tool`, `python-rasterio`, Material Maker | Not in the official repositories | Not needed: pyosmium, GDAL binding, procedural generator |

---

## 10. Phased execution plan and risks

### 10.1 Phases and exit criteria

| Phase | Scope | Exit criteria (all verifiable) |
|---|---|---|
| **0. Setup and asset retrieval** (done, §9.6) | Root installer and environment check; manifests and fetchers for CC0 PBR textures (ORM-packed, with materials), four HDRIs with environments, VFX sprites and flipbooks, the Sydney map data pipeline (DEM tiles, per-chunk OSM JSON, surface rasters), model ledger with LOD tooling, generated attribution | 1. `scripts/assets/fetch_all.sh --dry-run` resolves every manifest entry against the live APIs. 2. A real fetch of at least four texture slots, one HDRI and a 2 km × 2 km map area imports in Godot 4.8 with zero import errors and every generated `.tres` loads (done, `docs/ASSETS.md` §9). 3. The unit tests in `scripts/assets/tests` pass. 4. `docs/ATTRIBUTION.md` is in sync with the manifests. **Still open:** the full 256-chunk build, LiDAR elevation, and every model (manual steps) |
| **1. Core physics and controls testbed** (done) | `ebike_core` with all DOFs, surfaces, powertrain, four presets; `native/tests`; `EBikeBody3D`; testbed scene with every surface, a jump, a slope and a kerb; DualSense + Xbox input; HUD telemetry; haptics; procedural audio; **core tyre and spark VFX** (roost, burnout, wet spray, landing burst, scrape sparks: implemented, `game/vfx`) | 1. `ctest` passes, including the determinism test. 2. Each preset rides a slalom, an emergency stop and a jump in the headless tests within stated envelopes. 3. With assists at zero the bike is rideable by counter-steering; with assists on a new player can lap the testbed without falling. 4. Testbed holds 60 FPS at the Medium tier on the target for 30 minutes (MangoHud log, 1 % low ≥ 55). 5. Core cost ≤ 0.15 ms per tick (custom monitor). 6. Adaptive triggers work over USB; Bluetooth either works or degrades cleanly with a message. 7. No audio underruns in 30 minutes. 8. Particle count never exceeds the tier cap (monitor) |
| **2. Stunts, economy, roster, garage** (now) | Stunt tracker and scoring, combo pot, banking and forfeits; cash; garage with upgrades as spec deltas; four-bike progression; rider IK, leg tricks, ragdoll bail; **dynamic mud and dirt shader on the bike and on the rider** (§8.4, one shared material, instance uniforms); audio thread synth | 1. Each stunt in §3.9 has a replay-driven test that detects it and one that does not false-trigger. 2. Every upgrade is a data file; applying and removing all upgrades returns a bit-identical spec. 3. Save/load round-trips cash, bikes and bindings. 4. A crash forfeits the pot and a clean stop banks it, verified by scripted input. 5. Bail and reset never leave the bike or rider stuck (1,000 randomised crash soak) |
| **3. World, venues, traffic, pedestrians, police** | **Oran Park 1:1 map (§6.0; data pipeline done, ORAN_PARK.md)**: install and stream the 256 chunks (terrain tiles, road meshes, building visual / collision chunks); Terrain3D terrain on clients, height fields on the server; no floating origin; LiDAR elevation in place of the fallback; three venues on the proposed anchors; lane-graph traffic on `road_graph.bin`; pedestrians; heat 1–5; weather; remaining VFX | 1. The importer rebuilds the world from raw data with one command, deterministically (identical hashes). 2. A scripted 16 km diagonal ride at 130 km/h never shows an unloaded ring-0 chunk and never exceeds a 25 ms frame. 3. Memory stays within §1.5 for a 60-minute soak. 4. CBD under a heat-5 pursuit holds 60 FPS at Medium (dynamic scale allowed down to 0.67). 5. Tyre-force noise at a map corner (8 km from the origin, no rebasing) is measured against the centre and is either below the haptics / `grip_usage` noise floor or mitigated (§6.0 decision 3). 5a. No output in the build carries `low_res_fallback: true`. 6. Attribution screens and licence files are present and reviewed. 7. Traffic obeys signals and keeps left in a 10-minute observer soak with zero deadlocked junctions |

### 10.2 Risk register

| # | Risk | Likelihood | Impact | Mitigation |
|---:|---|:-:|:-:|---|
| 1 | **iGPU fill-rate**: transparent overdraw, shadows and 1080p opaque exceed the GPU budget | High | High | 0.77 scale default, alpha-clip rule, particle cap and arbiter, dynamic scale, Mobile-renderer tier; measure in Phase 1 with a worst-case VFX scene |
| 2 | Shared-memory bandwidth: CPU-heavy frames slow the GPU and vice versa | Medium | Medium | Compressed textures with mips everywhere, small render targets, keep streaming decode off the busiest frames |
| 3 | **Bike stability at low speed**: a real two-wheel model falls over at walking pace and is hard to start | High | High | `low_speed_stability` assist, tested in headless start/stop scenarios; never "fix" it in the binding |
| 4 | Jolt hand-over artefacts: velocity-only write-back with a 120 Hz pose can disagree with the core's 240 Hz internal pose on sharp impacts | Medium | High | Tests comparing standalone and Jolt-hosted trajectories on the same terrain; if needed, raise the tick to 240 Hz for the bike only |
| 5 | Ray casts on triangle meshes hit internal edges, giving normal spikes | Medium | Medium | 3-ray patch averaging, importer welds and smooths road meshes, edge filtering in the binding |
| 6 | **hidraw permissions and Bluetooth haptics**: no access, wrong CRC, or reports fought over with SDL | High | Medium | Probe and degrade to plain rumble; udev rule via setup script; encoder unit tests against known report bytes; USB first, Bluetooth labelled experimental |
| 7 | **godot-cpp ABI drift** between the pinned godot-cpp, the pacman Godot and `tools/godot` | Medium | High | Pin `EBIKE_GODOTCPP_REF` and API level; CI smoke test loads the extension in the exact engine binary; `compatibility_minimum` in the `.gdextension` file |
| 8 | **Importer data quality**: missing building heights, broken lane tags, DEM artefacts under bridges and along the harbour | High | Medium | Zone defaults, validation reports per chunk, hand-fix overlay files that survive re-imports |
| 9 | **Licensing**: ODbL share-alike interpretation, DEM attribution wording, asset provenance | Medium | High | §6.2 plan; publish the derived database; owner sign-off before any public build; asset ledger |
| 10 | Float precision far from the origin, **now without a floating origin** (§6.0 decision 3): up to 0.5 mm hit quantisation at 4–8 km | Certain | Medium to High, unmeasured | Corner-versus-centre test (Phase 3 criterion 5); three-ray patch filtering; if needed, contact height from the height field in doubles inside the core |
| 11 | Streaming hitches from shader compilation or collider creation | Medium | Medium | Pre-compile material variants at load, time-sliced instantiation, colliders prebuilt in resources |
| 12 | Audio latency or underruns with the generator path | Medium | Low | Queue-depth monitor; Phase 2 audio-thread playback |
| 13 | Thermal throttling in long sessions | Medium | Medium | Frame caps, 30-minute soak as an exit criterion |
| 14 | Real-world likeness: brands, police insignia, a recognisable real circuit | Low | High | Class-style names, original liveries and layouts, review before release |
| 15 | GDScript cost of per-frame telemetry Dictionaries and VFX drivers | Medium | Low | Measured against the 1.5 ms script budget; typed accessors or a C++ VFX driver if exceeded |
| 16 | Wayland-specific issues (pacing, fullscreen, overlay) | Low | Low | Launcher can force X11; both tested |
| 17 | **Terrain3D memory and streaming**: all regions load at start, 3.3 MiB each; 256 regions do not fit §1.5 | High | High | §6.10 caveat 1: regions for land only, runtime add / remove, or the mesh route from the same tiles; decide after a GPU test |
| 18 | **Terrain3D clipmap cost on an iGPU** (vertex-stage height fetch, texture-array blending) | Medium | High | Measure on the 680M before building on it; lower `mesh_size` / `mesh_lods` per tier; mesh route as fallback |
| 19 | Terrain3D cannot be translated, which breaks floating-origin rebasing | High (observed) | Medium | §6.10 caveat 2; precision test at the map corner decides |
| 20 | Add-on / engine version coupling (second GDExtension) | Medium | Medium | Pin the add-on release; CI loads both extensions in the exact engine binary |
| 21 | Fallback elevation is a 30 m surface model: unrideable streets if it ships | Certain without LiDAR | High | Outputs are flagged `low_res_fallback`; ELVIS checklist; release gate: no fallback tiles in a public build |
| 22 | Asset choices made from API metadata, not by eye | Medium | Low | Art pass over the 19 texture slots; ids are one-line changes in the manifest |
| 23 | Intel iGPU support is specified but untested | Medium | Medium | §1.2 list; needs at least one Arc and one Iris Xe machine before it is advertised |
| 24 | **Oran Park LiDAR not ordered**: ELVIS delivers by e-mail link, so a person must request it; until then the whole map sits on a smoothed 30 m surface model | Certain until done | High | Checklist in ORAN_PARK.md §3; pipeline ingests the tiles unchanged; exit criterion 5a |
| 25 | **850 MiB of Terrain3D regions on 8 GB machines** (§6.0 decision 2) | High | High | Decimated far regions or a far-field mesh from the same grid; decide after a GPU and memory test with all 256 regions |
| 26 | OpenStreetMap maps only 17 % of the buildings in the square; the rest come from a machine-extracted footprint set of unknown date (skewed or missing houses, empty new streets) | Certain | Medium | `src` recorded per building; `--osm-only` build; contribute footprints to OSM for the streets that matter; licence sign-off (risk 9) |
| 27 | Lane graph: 5 % of car lane-km is outside the main strongly connected component (map-edge carriageways, 47 lanes without exit); OSM lane and turn tags are sparse | Certain | Medium | `in_main_component` per lane; edge despawn / respawn rule; `roads_report.json` lists the numbers per build |
| 28 | Bridges and tunnels (353 ways) are not modelled: roads follow the graded terrain | Certain | Medium | Listed in `terrain_report.json`; deck and cut generation or hand work before those roads are used for pursuits |
| 29 | Generated suburb looks bare and repetitive (no vegetation, fences, driveways; roofs approximated from rectangles; textures chosen from previews) | High | Medium | Vegetation and prop scatter from land use; art pass over `tools/oran_park_textures.json`; roof generator improvements |

---

## 11. Appendices

### 11.1 Project settings to pin

Setting names are as understood for Godot 4.x; each is confirmed in the 4.8 editor when
`project.godot` is authored. Anything that does not exist under that name becomes a
**VERIFY** note in this table rather than a silent substitution.

| Setting | Value |
|---|---|
| `physics/3d/physics_engine` | Jolt Physics |
| `physics/common/physics_ticks_per_second` | 120 |
| `physics/common/max_physics_steps_per_frame` | 4 (a frame that needs more is already lost; do not spiral) |
| `physics/common/physics_interpolation` | On, so 120 Hz physics shows smoothly at any frame rate |
| `physics/3d/run_on_separate_thread` | Off in Phase 1 (§2.3) |
| `rendering/renderer/rendering_method` | `forward_plus` (`mobile` for the Low tier) |
| `rendering/scaling_3d/mode`, `scale` | FSR 1, 0.77 |
| `rendering/anti_aliasing/quality/msaa_3d` | 2× |
| `rendering/lights_and_shadows/directional_shadow/size` | 2048 |
| `rendering/occlusion_culling/use_occlusion_culling` | On from Phase 3 |
| `rendering/textures/vram_compression/import_s3tc_bptc` | On |
| `application/run/max_fps` | 60 |
| `display/window/vsync/vsync_mode` | Enabled |
| `audio/driver/mix_rate` | 48000 |
| `audio/driver/output_latency` | 15 |

### 11.2 Open VERIFY items (engine behaviour to confirm on 4.8)

1. Render-thread option name under `rendering/driver/threads/thread_model`.
2. Where Jolt's force-integration callback runs when physics is on a separate thread.
3. Default display driver for exported Linux games (Wayland vs X11).
4. MSAA 2× and FSR 2 cost on the 680M; runtime 3D-scale changes without hitching.
5. Whether a native PipeWire audio driver exists; otherwise PulseAudio API as planned.
6. Texture mip streaming availability.
7. Decal accounting against `max_clustered_elements`.
8. `GPUParticlesCollisionHeightField3D` cost; behaviour while following the camera.
9. Pre- vs post-skinning `VERTEX` in the spatial shader `vertex()` stage.
10. LightmapGI data inside streamed, translated chunk scenes.
11. Jolt cost of translating all ring-0 static bodies during an origin rebase.
12. The SDL hint that stops SDL writing DualSense output reports, and whether Godot exposes it.

### 11.3 Open contract questions for the lead (`api.hpp` vs requirements)

| # | Question | Where it bites |
|---:|---|---|
| 1 | **Floating origin:** no `shift_origin()` in the API and the binding passes scene coordinates through. Proposal: the binding keeps a `double` global offset and gives the core global coordinates (no API change). Needs a decision before Phase 3. | §6.9 |
| 2 | **Wetness:** only `WetAsphalt` exists; no wet state for paint/metal, dirt or grass and no continuous wetness in `SimConfig` or `BikeInput`. Retagging colliders works for asphalt only. | §3.5, §8.4 |
| 3 | **Missing surfaces:** sandstone/rock and generic concrete have no enum value; they map to `PumpTarmac` for now. "Dirt/clay/mud" in the VFX brief maps to `Hardpack` and `Mud`. | §6.4, §8.3 |
| 4 | **One surface per collider:** terrain with mixed surfaces needs patch colliders or a per-hit surface map in the binding. **Proposed resolution:** with Terrain3D the control map is the per-hit surface map; the binding queries it when the ray hits the terrain body (§6.10). Needs the binding change to be scheduled. | §6.4, §6.10 |
| 5 | **`motor_temp_norm` definition:** "0..1 of `motor_temp_limit`" reads as T/limit, so 25 °C is already 0.21 and derating starts at 0.79. The "> 90 %" VFX trigger then means about 108 °C. Confirm, or normalise from ambient. There is also no `ctrl_temp_norm`, although overloaded DIY controllers are a named case. | §8.6 |
| 6 | **Crouch / preload** exists in `BikeInput` but the design's action map assigns no control. ✕ / A is proposed here. | §4.1 |
| 7 | **Rear brake** is "analog if available", but L1/LB is digital on both target pads; a ramp is specified here. | §4.1 |
| 8 | **Stunt inputs:** no fields for trick poses, feet-off-pegs or bail. Leg tricks reduce control authority, which needs either new `BikeInput` fields or game-side scaling of inputs. | §3.9 |
| 9 | **Event latching:** one-tick events (`bottomed`, touchdown) can be missed by 60 Hz consumers of a 120 Hz sim; `landing_impact` decays, the others do not. | §2.4 |
| 10 | **Wheel speed for VFX** needs `spin × radius`, but the radius is in the spec, not in the telemetry Dictionary. A `front_/rear_wheel_speed` key would remove the lookup. | §8.6 |
| 11 | **Rotor thermal parameters** are not in `WheelSpec` although `rotor_temp` is in telemetry, so brake upgrades cannot change fade behaviour as data. | §3.8 |
| 12 | **`BikeSpec::name` is `const char*`:** garage-built specs coming from Godot resources need a lifetime owner for that string. | §3.8 |
| 13 | **Drift threshold units:** the brief says 12°, telemetry is in radians (0.209). Documented here; consumers must convert. | §8.6 |
| 14 | **Floating origin vs Terrain3D:** the terrain node cannot be moved, so §6.9 rebasing cannot include it. Drop rebasing (world centred on the origin, core in doubles) or keep the mesh terrain route? | §6.9, §6.10 |
| 15 | **Terrain3D region budget:** 256 always-loaded regions exceed the memory budget; choose between land-only regions, runtime region streaming, or coarser far regions. | §6.10 |
| 16 | **`vulkan-intel`** is not in `scripts/install-deps-sudo.sh`; Intel targets need it. | §1.2, §9.1 |
| 17 | **`game/addons/`** is not git-ignored: the Kenney pack (CC0, 4.8 MiB) and later Terrain3D (20 MB with Linux libraries only) would be committed unless the ignore file or the policy says otherwise. | §9.6 |
