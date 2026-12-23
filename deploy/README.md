# ARM64 dedicated server: deployment pack

Runs the LAN multiplayer hub (`game/server/server_main.tscn`) headless on a
64-bit ARM Linux board (Raspberry Pi 5, Orange Pi 5, any aarch64 SBC or
server) or on x86_64. Protocol and architecture: `docs/NETWORK.md`.

| File | Purpose |
|---|---|
| `ebike-server-run.sh` | Launcher: headless flags, state dir, turns SIGTERM/SIGINT into a graceful shutdown |
| `ebike-server.service` | Hardened systemd unit |
| `server.cfg.example` | Server settings (copied to `/etc/ebike-server/server.cfg`) |
| `deploy.sh` | **Start here for a remote host:** `--host <ssh-alias> [--dry-run]`: probe arch, pick/fetch builds, build the pack, rsync, start without root |
| `fetch-godot.sh` | Downloads the official Godot 4.8 binary for an architecture, SHA-512 verified |
| `server-ctl.sh` | On the server, no root: `start` (nohup or `--user-unit`), `stop`, `status`, `logs`, `info` |
| `lan-detect.sh` | Prints the real LAN interface / subnet / address / broadcast (skips docker, veth, tailscale, pterodactyl …) |
| `firewall-apply.sh` | Root: LAN-only rules scoped to that interface + subnet, in their own nftables table; `--dry-run`, `--uninstall`, `--backend=ufw` |
| `install-server.sh` | Idempotent installer with `--dry-run` and `--uninstall` |
| `nftables-ebike.nft` | Static fallback ruleset (all RFC 1918, any non-VPN/container interface); prefer `firewall-apply.sh` |
| `ufw-ebike.sh` | ufw rules (interface + subnet), used by `firewall-apply.sh --backend=ufw` |
| `export_presets.server.cfg` | Godot 4.8 dedicated-server export presets (arm64 + x86_64) |
| `build-aarch64.sh` | Cross-compiles the C++ GDExtension for aarch64 |
| `aarch64/CMakeLists.txt` | Wrapper project used by `build-aarch64.sh` |
| `../native/cmake/toolchain-aarch64-linux-gnu.cmake` | CMake toolchain file |

**Status of this pack** — read §8 before relying on it: nothing here has run
on ARM64 hardware yet.

---

## 0. Deploying to the LAN server (`ebike-server`)

Known about the current server (read by the lead; nothing here has run on
it yet): aarch64, Ubuntu 24.04, LAN NIC `enP7s7` = 192.168.4.35/22, also on
Tailscale, a busy docker/pterodactyl host with many `192.168.x`/`172.x`
bridges, no Godot installed, no ufw, fish as login shell; has nft, systemd,
rsync, gcc, cmake.

```sh
# ~/.ssh/config on the dev machine: Host ebike-server → HostName 192.168.4.35 (LAN, not 100.x)

deploy/deploy.sh --host ebike-server --dry-run --fetch-godot --build-on-host      # plan only
deploy/deploy.sh --host ebike-server --fetch-godot --build-on-host --start=nohup  # copy + no-root start
#   --allow-missing-extension instead of --build-on-host: skip the native library (GDScript net layer only)

# on the server, by someone with sudo:
sudo ~/ebike-server/sudo-install.sh --dry-run          # prints exactly what would change
sudo ~/ebike-server/sudo-install.sh --firewall-only    # table inet ebike: 42420-42421/udp from 192.168.4.0/22 on enP7s7 only
sudo ~/ebike-server/sudo-install.sh                    # + system service (user ebike, /opt, /etc, /var/lib)
sudo ~/ebike-server/sudo-install.sh --uninstall        # remove both again
```

* `deploy.sh` never uses sudo and runs remote commands through `bash -s`.
* It fails with the missing file names when there is no engine or
  GDExtension build for the host's architecture (`uname -m`).
* No-root operation on the server: `~/ebike-server/deploy/server-ctl.sh
  start|stop|status|logs|info`; add `start --user-unit` for a
  `systemctl --user` service (needs `sudo loginctl enable-linger <user>` once
  to survive logout).
* The server's defaults there (`server.cfg`): `bind_ip="auto"` (binds
  192.168.4.35 only), `lan_interface="auto"`, `lan_cidrs="auto"` (accepts only
  192.168.4.0/22 + loopback, so neither containers nor Tailscale peers get in).
  Check the first log lines (`evt=lan_network`, `evt=server_listening …
  accept=…`); if the wrong interface was chosen set `lan_interface="enP7s7"`.
* Clients must use **192.168.4.35**. The game refuses 100.x addresses.
* Full step list: `docs/NETWORK.md` §14a.

## 0.1 Map data and the code / data checker

The pack carries the code and the sim bundles (`assets/sim/<map>.simmap.json`
+ `.rgc`). Streamed map data (Oran Park, 1.5 GB, git-ignored) is **not** in
the pack. The server reads 770 small files of it (18.8 MiB: height fields,
building footprints, the rail spot index) from a folder `map_data/` next to
the pack, found without any configuration (`evt=map_data source=beside_pack`
in the log; see `rail_dir` in `server.cfg.example` to keep it elsewhere).

```sh
scripts/server-sync.sh data     # what the server needs, with sizes (no SSH)
scripts/server-sync.sh push     # pack + native library + map_data/ + both manifests
scripts/server-sync.sh check    # code AND data: IN SYNC / DATA IN SYNC, or what differs
deploy/pack-list.py build/server/ebike-server.pck --summary   # what is in the pack
game/tests/server_pack_test.sh  # builds, lists, syncs to a local folder, boots the pack
```

`push` sends exactly the listed files (`rsync --files-from`), removes files
in `map_data/` that are no longer listed, and never touches anything else in
the server folder. Restart the server afterwards (Pterodactyl panel).

## 1. Quick start without exporting anything

The server is plain GDScript. A stock headless-capable Godot 4.8 binary for
the board's architecture can run the project directory directly; no export
templates and no cross-compiled library are needed for the network layer.

```sh
# on the ARM64 board
git clone <this repository> ebike-sim && cd ebike-sim
godot --headless --path game --import          # once: builds game/.godot
deploy/ebike-server-run.sh --name="Shed LAN"   # Ctrl+C stops it gracefully
```

Equivalent without the wrapper:

```sh
godot --headless --display-driver headless --audio-driver Dummy --path game \
      res://server/server_main.tscn -- --port=42421 --name="Shed LAN" --max-players=8
```

Until the GDExtension has been built for arm64 (§4) Godot prints three
`GDExtension dynamic library not found` errors at start. They are harmless
for the server: nothing in `game/net` or `game/server` uses the extension.

Server options go after `--` as `--key=value`; every key of
`game/server/server_config.gd` works (also as `EBIKE_<KEY>` environment
variables or in `server.cfg`). Useful ones: `--port`, `--bind-ip`, `--name`,
`--max-players`, `--tick-hz`, `--npc-hz`, `--npc-mode=inprocess|agent|off`,
`--spawn-agent`, `--npc-per-chunk`, `--npc-global-cap`, `--discovery=false`,
`--beacon-targets=192.168.1.255`, `--state-dir`, `--stats-interval-s`.

Stopping: `touch <state_dir>/shutdown.request` (the wrapper and the systemd
unit do this for you). Headless Godot 4.8 exits immediately on SIGTERM
without notifying the scene tree, so a bare `kill` skips the goodbye to
clients and the final leaderboard save (the periodic save still limits the
loss to `save_interval_s`).

## 2. Install as a service

### 2.1 Arch Linux ARM

```sh
sudo pacman -Syu
sudo pacman -S godot rsync nftables      # godot must be 4.8: check `godot --version`
git clone <this repository> ebike-sim && cd ebike-sim
deploy/install-server.sh --dry-run       # review every step first
sudo deploy/install-server.sh --firewall=nft
```

### 2.2 Debian 12+/Ubuntu 24.04+/Raspberry Pi OS (64-bit) on a Pi 5

Distribution packages of Godot are usually older than 4.8. Use the official
Linux arm64 editor build (it runs headless) or the exported server (§3):

```sh
sudo apt update && sudo apt install -y rsync unzip nftables
# Download "Godot_v4.8-stable_linux.arm64.zip" from godotengine.org on any
# machine, copy it over, then:
sudo install -d /opt/godot
sudo unzip Godot_v4.8-stable_linux.arm64.zip -d /opt/godot
/opt/godot/Godot_v4.8-stable_linux.arm64 --version       # must print 4.8...
git clone <this repository> ebike-sim && cd ebike-sim
deploy/install-server.sh --dry-run --godot=/opt/godot/Godot_v4.8-stable_linux.arm64
sudo deploy/install-server.sh --godot=/opt/godot/Godot_v4.8-stable_linux.arm64 --firewall=nft
#   (use --firewall=ufw on Ubuntu if ufw is what manages the firewall)
```

Pi 5 notes: use the 64-bit OS (`uname -m` → `aarch64`); a 16 kB-page kernel
is fine for Godot's official arm64 builds as far as is known, but if the
engine refuses to start, boot the 4 kB-page kernel (`kernel=kernel8.img` in
`/boot/firmware/config.txt`). Use wired Ethernet for the hub.

### 2.3 What the installer does

* system user `ebike` (no login);
* `/opt/ebike-server/`: launcher, `godot` symlink, and either `game/` (project
  directory mode, import cache built once at install time) or
  `ebike-server.pck` with `--pck=PATH`;
* `/etc/ebike-server/server.cfg` (kept if it exists) and `environment`;
* `/etc/systemd/system/ebike-server.service`, enabled and started;
* optionally the firewall rules. Default is `--firewall=none`: it prints the
  command instead of changing your firewall.

Re-running it updates files in place and restarts the service.
`sudo deploy/install-server.sh --uninstall` removes the service and
`/opt/ebike-server`, and keeps configuration, state and firewall rules.

### 2.4 Operating it

```sh
systemctl status ebike-server
journalctl -u ebike-server -f                 # logfmt: t=… lvl=… evt=… key=value
journalctl -u ebike-server | grep evt=stats   # players, NPCs, tick ms, CPU %, bytes/s
sudoedit /etc/ebike-server/server.cfg && sudo systemctl restart ebike-server
sudo systemctl stop ebike-server              # clients get "server shutting down"
```

State (leaderboards) lives in `/var/lib/ebike-server/leaderboards.json`.

## 3. Exported dedicated server (optional)

An export gives a self-contained binary + stripped `.pck` (no textures,
materials, audio or visual meshes; 0.6 MB today instead of the project tree).

### 3.1 Register the presets

`deploy/export_presets.server.cfg` holds two presets, "Linux Server arm64"
and "Linux Server x86_64" (`dedicated_server=true`,
`export_filter="customized"`: `net/`, `server/`, `data/` and `bin/` kept,
client-only directories removed, everything else stripped to placeholders).
Godot only reads `game/export_presets.cfg`:

* if that file does not exist: `cp deploy/export_presets.server.cfg game/export_presets.cfg`
* if it exists: append both presets and renumber `[preset.N]` /
  `[preset.N.options]` to the next free indices.

New top-level directories in `game/` default to "strip". Add client-only
ones to `customized_files` as `"remove"` and server-required data as `"keep"`.

### 3.2 Export templates (≈ 1 GB download; not installed on the dev machine)

```sh
# Version directory must match `godot --version` without the build suffix, e.g. 4.8.stable
V=4.8.stable
mkdir -p ~/.local/share/godot/export_templates/$V
# Download Godot_v4.8-stable_export_templates.tpz from the Godot 4.8 release
# page (godotengine.org → Download → Export templates). It is a zip:
unzip -j Godot_v4.8-stable_export_templates.tpz \
      'templates/linux_release.arm64' 'templates/linux_debug.arm64' \
      'templates/linux_release.x86_64' 'templates/linux_debug.x86_64' \
      -d ~/.local/share/godot/export_templates/$V
# or in the editor: Editor → Manage Export Templates → Download and Install

mkdir -p build/server
godot --headless --path game --export-release "Linux Server arm64" ../build/server/ebike-server.arm64
# → build/server/ebike-server.arm64 (engine) + ebike-server.pck (+ the arm64 .so if built, §4)
```

On the board:

```sh
./ebike-server.arm64 --headless res://server/server_main.tscn -- --name="Shed LAN"
# as a service:
sudo deploy/install-server.sh --godot=/path/to/ebike-server.arm64 --pck=/path/to/ebike-server.pck
```

The scene path is required: the project's main scene is the game, not the
server. (Untested alternative: a `dedicated_server` feature override of
`application/run/main_scene` in `project.godot` makes it implicit:
`run/main_scene.dedicated_server="res://server/server_main.tscn"`.)

### 3.3 Pack only, no templates (this is what was verified)

`--export-pack` needs no export templates. The resulting pack runs with any
stock Godot 4.8 binary of the target architecture:

```sh
godot --headless --path game --export-pack "Linux Server arm64" ../build/server/ebike-server.pck
# on the board:
godot --headless --main-pack ebike-server.pck res://server/server_main.tscn -- --name="Shed LAN"
```

Verified on x86_64 with a scratch copy of the project: the preset parses
without Godot rewriting any key, the pack contains 151 files (no `ui/`,
`vfx/`, `camera/`, `tests/`, `demo/`, `testbed/`), and the server boots from
it (`dedicated=true` in the `server_starting` log line).

## 4. Cross-compiling the GDExtension for aarch64

Needed only once server-side code uses the C++ physics/AI library. From the
x86_64 dev machine:

```sh
sudo pacman -S aarch64-linux-gnu-gcc          # Arch / CachyOS
# sudo apt install g++-aarch64-linux-gnu      # Debian / Ubuntu
deploy/build-aarch64.sh --check               # reports the toolchain
deploy/build-aarch64.sh                       # release + debug
# → game/bin/libebike.linux.template_{release,debug}.arm64.so
```

* `EBIKE_ARM_CPU=cortex-a76 deploy/build-aarch64.sh` tunes for Pi 5 / RK3588;
  the default is generic ARMv8-A so one binary runs everywhere.
* libstdc++ and libgcc are linked statically (the board's libstdc++ may be
  older than the cross compiler's); `-ffp-contract=off` keeps floating-point
  results aligned with the x86_64 clients.
* The feedback library's SDL3 backend and tools are switched off for this
  build (a server has no audio or haptics).
* With `qemu-user` installed, cross-built tests can run on the host
  (`CMAKE_CROSSCOMPILING_EMULATOR` is set by the toolchain file).

### 4.1 `.gdextension` entries

Add under `[libraries]` in `game/ebike.gdextension`:

```ini
linux.debug.arm64 = "res://bin/libebike.linux.template_debug.arm64.so"
linux.release.arm64 = "res://bin/libebike.linux.template_release.arm64.so"
```

### 4.2 How the build avoids clobbering the x86_64 libraries

`native/CMakeLists.txt` hard-codes `…x86_64` in the library name. The build
script therefore configures `deploy/aarch64/CMakeLists.txt`, which includes
`native/` and then overrides `OUTPUT_NAME` and the output directory on the
`ebike` target. `deploy/build-aarch64.sh --host-test` runs exactly this
plumbing with the host compiler into `build/aarch64-hosttest/` (verified:
produces `libebike.linux.template_release.hosttest.so`, leaves `game/bin`
untouched).

### 4.3 Optional patch to `native/CMakeLists.txt`

Makes a native build on the board (`scripts/build.sh` there) name the library
correctly without the wrapper:

```cmake
# before set_target_properties(ebike …):
if(NOT DEFINED EBIKE_ARCH)
    if(CMAKE_SYSTEM_PROCESSOR MATCHES "^(aarch64|arm64|ARM64)$")
        set(EBIKE_ARCH "arm64")
    else()
        set(EBIKE_ARCH "x86_64")
    endif()
endif()
# and in set_target_properties:
-        OUTPUT_NAME "ebike.linux.${GODOTCPP_TARGET}.x86_64"
+        OUTPUT_NAME "ebike.linux.${GODOTCPP_TARGET}.${EBIKE_ARCH}"
```

## 5. Firewall (LAN only)

The game's own address filter is a guard rail. The firewall is the boundary.

```sh
deploy/lan-detect.sh                          # e.g. "enP7s7 192.168.4.0/22 192.168.4.35 192.168.7.255"
deploy/firewall-apply.sh --dry-run            # print the exact ruleset, change nothing
sudo deploy/firewall-apply.sh --persist       # load it + write /etc/nftables.d/ebike.nft
sudo nft list table inet ebike                # counters: accepted / dropped packets
sudo deploy/firewall-apply.sh --uninstall     # delete table inet ebike and the persisted file
sudo deploy/firewall-apply.sh --iface=enP7s7 --subnet=192.168.4.0/22   # override detection
sudo deploy/firewall-apply.sh --backend=ufw   # same policy through ufw
```

The ruleset:

* lives in its **own table** `inet ebike` with its own input chain; it never
  flushes the ruleset and does not touch docker's, tailscale's or any other
  table. Loading it twice is harmless;
* accepts 42420–42421/udp only for packets that arrive on the LAN interface
  **and** have a source inside the LAN subnet (the real one, e.g. /22, not a
  guessed /24), with a per-source flood limit;
* drops new flows to those two ports from everything else: `tailscale0`,
  docker bridges, veth, public interfaces, IPv6;
* leaves replies to the host's own outgoing UDP flows alone (`ct state
  new`) and has no output chain, so other services on a busy host cannot be
  affected even if they happen to use 42420/42421 as an ephemeral port.

It refuses to scope the rule to a non-private subnet or to a VPN/container
interface.

**Across reboots.** `--persist` writes the ruleset to
`/etc/nftables.d/ebike.nft` and prints how to load exactly that file at
boot, with a unit of its own (`deploy/ebike-firewall.service`, also printed
by `deploy/firewall-apply.sh --print-unit` with this host's `nft` path):

```sh
deploy/firewall-apply.sh --print-unit | sudo tee /etc/systemd/system/ebike-firewall.service >/dev/null
sudo systemctl daemon-reload
sudo systemctl enable --now ebike-firewall.service
systemctl status ebike-firewall.service; sudo nft list table inet ebike
```

The unit is a oneshot that runs `nft -f /etc/nftables.d/ebike.nft` before
the network comes up and before `ebike-server.service`; stopping it deletes
table `inet ebike` and nothing else. **Do not enable `nftables.service` for
this**: it loads `/etc/nftables.conf`, which normally begins with
`flush ruleset` and would remove every other table on the host (docker,
VPN, game panel) at boot and on each reload. The script does not install or
enable the unit itself and never edits `/etc/nftables.conf`. ufw rules
persist by themselves.
`nftables-ebike.nft` is the static fallback (all RFC 1918 sources).

Ports: **42421/udp** game (ENet), **42420/udp** discovery. Clients (mini PCs)
need inbound 42420/udp from the LAN to see the beacon; with a client-side
firewall either open that or use the direct-connect field in the LAN browser.

Never forward either port on the router.

## 6. Running NPCs in a separate process

```ini
; /etc/ebike-server/server.cfg
npc_mode="agent"
spawn_agent=true        ; the server starts and stops the worker itself
```

or run the worker yourself (same machine; loopback only unless
`agent_allow_lan=true`):

```sh
godot --headless --path game res://server/agent_main.tscn -- --host=127.0.0.1 --port=42421
```

It puts NPC simulation on a second core. Stay with `inprocess` until NPC AI
actually costs enough to matter (§7).

## 7. Performance targets

Targets, not measurements, for a Raspberry Pi 5 (4 × Cortex-A76 @ 2.4 GHz):

| | Target |
|---|---|
| Players | 8 |
| Awake NPCs | 120–240 |
| Server tick | 60 Hz, average tick ≤ 5 ms, worst ≤ 12 ms |
| CPU | ≤ 50 % of one core for the server process |
| Memory | ≤ 200 MB |
| Bandwidth | ≤ 5 Mbit/s out with 8 players in one area |

Reference **measured on the x86_64 dev machine** (Ryzen 7 7735HS), 8 scripted
players + 120 demo NPCs: 1.37 ms average tick (6.7 ms worst), 8.4 % of one
core, 83 MB, 4.4 Mbit/s out. A Pi 5 is expected to be 2.5–3× slower per
core for this workload (**estimate**): 3–4 ms ticks. Check on the real board:

```sh
journalctl -u ebike-server | grep evt=stats | tail
#   tick_ms_avg=…  tick_ms_max=…  cpu_pct=…  tick_hz_actual=…
```

If `tick_hz_actual` drops below `tick_hz` or `tick_ms_max` approaches the tick
period: lower `npc_global_cap`, set `tick_hz=30 npc_hz=15`, or move NPCs to
an agent process (§6). Slower boards (Cortex-A72/A55): start at 30/15.

Reproduce the reference run anywhere: `game/tests/net_integration.sh bench`.

## 8. What has and has not been verified

Verified on the x86_64 dev machine:

* server boot from the project directory and from an exported pack;
* graceful stop through `ebike-server-run.sh` on SIGTERM (exit 0, clients notified);
* `nftables-ebike.nft`: loads, is re-loadable, lets LAN clients in and drops a
  public-source client before it reaches the server — in an unprivileged
  network namespace (`game/tests/net_netns_test.sh`), not on a real NIC;
* the unit's `SystemCallFilter`, `RestrictAddressFamilies`,
  `NoNewPrivileges`, `LockPersonality`, `RestrictRealtime`,
  `RestrictNamespaces` do not break the server (`systemd-run --user`);
  `systemd-analyze verify` accepts the unit;
* `install-server.sh --dry-run`, `ufw-ebike.sh --dry-run`, shellcheck on all scripts;
* export preset keys (via `--export-pack`);
* the cross-build plumbing with the host compiler (`--host-test`).

Also verified here: `deploy.sh` end to end against a local stand-in for the
remote home (`--transport=local:<dir>` test hook, x86_64): pack build,
staging, `server-ctl.sh start/stop`, a client joining through the LAN
address, the GDExtension loading from `bin/` next to the pack, and
`sudo-install.sh --dry-run`. `fetch-godot.sh arm64` downloaded and verified
the official binary (it is in `build/godot/`). `deploy.sh --dry-run
--arch=aarch64` prints the plan without any SSH.

**Not verified:**

* `deploy.sh` over real SSH and anything on the real server, including the
  fish login shell path, `--build-on-host` (the native build has only run
  through the same CMake wrapper with the x86_64 host compiler) and
  `server-ctl.sh start --user-unit`;
* whether the ARM64 engine loads `bin/libebike…arm64.so` next to the pack
  (works on x86_64) — and `game/ebike.gdextension` needs its arm64 lines first;
* `lan-detect.sh` / `lan_interface=auto` on the real host with ~25 bridges
  (tested against a synthetic routing table modelled on it);

* anything on ARM64 hardware (boot, performance, the Pi 5 estimate);
* the actual cross-compile: `aarch64-linux-gnu-gcc` is not installed on the
  dev machine, so `toolchain-aarch64-linux-gnu.cmake` has never driven a
  compiler;
* `--export-release` with real export templates (not installed), including
  whether Godot copies the arm64 `.so` next to the binary as expected;
* the systemd unit as a system service: the filesystem sandbox
  (`ProtectSystem=strict`, `StateDirectory`, `PrivateDevices` …) and
  `IPAddressDeny/Allow` need root and were not exercised; if the service
  fails to start, check `journalctl -u ebike-server` and relax those first;
* `install-server.sh` without `--dry-run`, `ufw-ebike.sh` without `--dry-run`;
* the download file names in §2.2 / §3.2 follow the naming of earlier Godot
  releases and were not checked against the 4.8 release page;
* a real multi-machine LAN (switch, Wi-Fi, broadcast across a real subnet).
