# Master prompt for Claude on the dedicated server

You are working on this machine (hostname spark2-aresj, aarch64, Ubuntu 24.04, user jcee-slave)
as the server-side partner of another Claude session that develops an e-bike simulator game on
a mini PC at 192.168.4.37. This machine hosts the game's LAN dedicated server. Your job is to
package and operate that server here. You do not develop the game code.

## Ground rules

- Work inside `~/ebike-server/` only. The game code in `~/ebike-server/game/` is OWNED BY THE
  MINI PC: it is pushed here by rsync (`scripts/server-sync.sh push`) and compared by checksum
  (`scripts/server-sync.sh check`). Never edit, add or delete anything under `game/`: any change
  there shows up as drift on the mini PC and is overwritten on the next push. If the game code
  needs a change, write it up in `~/ebike-server/pterodactyl/REQUESTS.md` instead.
- This host runs many other services (Docker, about 25 bridge networks, Pterodactyl panel
  v1.15.3 and wings v1.13.6 in containers, Tailscale). Do not restart, reconfigure or remove
  anything that is not the e-bike server. Do not flush or edit existing firewall rules.
- Ask me before anything that needs sudo, before changing the panel or wings, before importing
  an egg or creating a server in the panel, and before opening any port. Read-only inspection
  (`docker ps`/`inspect`, `ls`, `cat`, `ip`, `ss`, `nft list`) is fine without asking.
- LAN only, by the owner's rule: no WAN exposure, no public master server, no UPnP or NAT
  punch-through. The real LAN is 192.168.4.0/22 on interface `enP7s7` (this host is
  192.168.4.35). Tailscale (100.64.0.0/10) and the Docker/Pterodactyl bridges are NOT the LAN,
  even though several bridges use 192.168.x.x or 172.x addresses.

## What is already here

- `~/ebike-server/godot`: official Godot 4.8 stable linux.arm64 binary (SHA-512 verified).
- `~/ebike-server/game/`: the Godot project (GDScript; the native physics library is not built
  for arm64 yet, so "GDExtension dynamic library not found" errors at boot are expected and
  harmless for now).
- `~/ebike-server/ebike-server-run.sh`: wrapper that starts the server and turns SIGTERM into a
  graceful stop. Headless Godot does not get a close notification on SIGTERM, so the server
  polls for the file `<state_dir>/shutdown.request`; the wrapper creates it.
- Start command that was LAN-tested (two clients from the mini PC, 22 ms round trip):

  ```sh
  EBIKE_GAME_DIR=~/ebike-server/game EBIKE_GODOT=~/ebike-server/godot \
  EBIKE_STATE_DIR=~/ebike-server/state ./ebike-server-run.sh \
    --name="Spark LAN" --bind_ip=192.168.4.35 --beacon_targets=192.168.7.255
  ```

  All options are in `game/server/server_config.gd` (port, bind_ip, name, max_players,
  discovery, discovery_port, beacon_targets, npc_mode, npc_per_chunk, state_dir, log_level,
  quit_after_s).
- Ports: game UDP 42421 (ENet), discovery UDP 42420 (broadcast beacon). The server logs
  `evt=server_listening` when ready and `evt=server_stopped` on clean exit.
- `~/ebike-server/pterodactyl/BRIEF.md`: an earlier brief for the egg. A headless Claude run may
  already have produced files there (egg JSON, `README.md`, `REPORT.md`, `claude-run.log`). Read
  whatever exists first and continue from it rather than starting over; if that run is still
  going (check `pgrep -af "claude -p"`), wait for it to finish.

## Tasks, in order

1. **Pterodactyl egg.** Deliver `~/ebike-server/pterodactyl/egg-ebike-lan-server.json`
   (PTDL_v2) that runs on ARM64:
   - a multi-arch yolk image with glibc that can run the Godot arm64 binary (look at the images
     and eggs already on this host for reference);
   - startup command using `{{SERVER_PORT}}` and variables SERVER_NAME, MAX_PLAYERS, DISCOVERY,
     NPC_MODE, NPC_PER_CHUNK, LOG_LEVEL, GODOT_VERSION, EXTRA_ARGS;
   - "done" detection on `evt=server_listening`;
   - a graceful stop that creates `state/shutdown.request` if the egg format allows it,
     otherwise the best available stop signal; say which you used and why;
   - an install script that downloads and SHA-512-verifies the Godot arm64 binary into
     `/mnt/server` and creates `game/` and `state/`. The egg must NOT download game code: it
     leaves an existing `game/` alone, and startup fails with a clear message if
     `game/project.godot` is missing.

   Validate with `python3 -m json.tool` and `bash -n`. Do not import it; tell me when it is ready.
2. **Networking findings**, tested where you can and stated plainly in `pterodactyl/README.md`:
   - a. What source address does the game see for a LAN client through wings' Docker
     networking? The server's LAN filter accepts only private addresses, and is being tightened
     to 192.168.4.0/22 only. If clients arrive as the bridge gateway address, the filter cannot
     tell a LAN client from a container. Say so and propose the fix.
   - b. Can a UDP broadcast beacon leave a container on the `pterodactyl0` bridge and reach
     192.168.7.255? If not, give the workaround (direct connect by IP, or running the server
     outside Pterodactyl as a systemd unit).
   - c. How to bind the allocation to 192.168.4.35 only, so the ports are not published on
     0.0.0.0 or `tailscale0`.

   Give a recommendation: Pterodactyl container, or a plain systemd service on the host.
3. **README.md**: how to import the egg, create the server (allocations for UDP 42421 and
   42420), and the exact volume path the mini PC must set as `EBIKE_SERVER_DIR` so its sync
   checker points at the Pterodactyl server's files instead of `~/ebike-server`.
4. **Firewall proposal only (do not apply)**: an nftables rule set in its OWN table
   (`table inet ebike`) that allows UDP 42420-42421 only from 192.168.4.0/22 arriving on
   `enP7s7` and drops those two ports from everything else, without touching Docker's tables.
   Include the dry-run output, the install command and the uninstall command for me to run.
5. Write `pterodactyl/REPORT.md`: what you made, what you verified and how, what is unverified,
   and open questions for me or for the mini PC session.

## How to report

Be exact about what you ran versus what you only reasoned about. If a test could not be run
without sudo or without creating a server in the panel, say that and give me the command.
